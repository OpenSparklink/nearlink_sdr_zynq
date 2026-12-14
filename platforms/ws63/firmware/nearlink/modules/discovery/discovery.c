/* SPDX-License-Identifier: AGPL-3.0-only */
#include <string.h>
#include "cmsis_os2.h"
#include "discovery.h"
#include "scan_records.h"

enum {
    READY = 1,
    STARTED = 2,
    STOPPED = 4,
    DISABLED = 8,
    ERROR_SHIFT = 4
};
enum {
    ADV_HANDLE = 1,
    ADV_INTERVAL = 800,
    ADV_CHANNEL_77 = 2,
    SCAN_INTERVAL = 160
};
static osEventFlagsId_t callbacks;

static void callback(uint32_t bit, errcode_t status) {
    osEventFlagsSet(callbacks, status == ERRCODE_SUCC ? bit : bit << ERROR_SHIFT);
}

static void enabled(errcode_t status) {
    callback(READY, status);
}
static void disabled(errcode_t status) {
    callback(DISABLED, status);
}
static void started(errcode_t status) {
    callback(STARTED, status);
}
static void stopped(errcode_t status) {
    callback(STOPPED, status);
}
static void announce_started(uint32_t handle, errcode_t status) {
    if (handle == ADV_HANDLE) {
        started(status);
    }
}
static void announce_stopped(uint32_t handle, errcode_t status) {
    if (handle == ADV_HANDLE) {
        stopped(status);
    }
}
static sle_announce_seek_callbacks_t announce_callbacks = {.sle_enable_cb = enabled,
                                                           .sle_disable_cb = disabled,
                                                           .announce_enable_cb = announce_started,
                                                           .announce_disable_cb = announce_stopped};
static sle_announce_seek_callbacks_t scan_callbacks = {.sle_enable_cb = enabled,
                                                       .sle_disable_cb = disabled,
                                                       .seek_enable_cb = started,
                                                       .seek_disable_cb = stopped,
                                                       .seek_result_cb = scan_on_result};

static bool confirmed(uint32_t bit) {
    uint32_t mask = bit | (bit << ERROR_SHIFT);
    return osEventFlagsWait(callbacks, mask, osFlagsWaitAny, 5U * osKernelGetTickFreq()) == bit;
}

static errcode_t configure_broadcast(uint32_t variant) {
    static uint8_t bytes[] = "\x10\x0b"
                             "SLE-TX-00000000";
    static sle_announce_data_t data = {.announce_data = bytes,
                                       .announce_data_len = sizeof(bytes) - 1};
    static sle_announce_param_t param = {
        .announce_handle = ADV_HANDLE,
        .announce_mode = SLE_ANNOUNCE_MODE_NONCONN_NONSCAN,
        .announce_gt_role = SLE_ANNOUNCE_ROLE_T_NO_NEGO,
        .announce_level = SLE_ANNOUNCE_LEVEL_NORMAL,
        .announce_interval_min = ADV_INTERVAL,
        .announce_interval_max = ADV_INTERVAL,
        .announce_channel_map = ADV_CHANNEL_77,
        .announce_tx_power = 0,
        .own_addr = {.type = SLE_ADDRESS_TYPE_RANDOM,
                     .addr = {0xc2, 0x53, 0x4c, 0x45, 0x00, 0x01}}};
    bytes[sizeof(bytes) - 2] = variant == 1 ? '1' : variant == 3 ? '2' : '0';
    param.own_addr.addr[5] = variant == 2 ? 0x03 : 0x01;
    errcode_t ret = sle_set_announce_param(ADV_HANDLE, &param);
    return ret == ERRCODE_SUCC ? sle_set_announce_data(ADV_HANDLE, &data) : ret;
}

static errcode_t configure_scan(void) {
    sle_seek_param_t param = {.seek_filter_policy = SLE_SEEK_FILTER_ALLOW_ALL,
                              .seek_phys = SLE_SEEK_PHY_1M,
                              .seek_type = {SLE_SEEK_PASSIVE},
                              .seek_interval = {SCAN_INTERVAL},
                              .seek_window = {SCAN_INTERVAL}};
    return sle_set_seek_param(&param);
}

void app_discovery_run(app_role_t role) {
    bool broadcast = role == APP_ROLE_BROADCAST;
    if (callbacks == NULL) {
        callbacks = osEventFlagsNew(NULL);
    }
    if (callbacks == NULL
        || sle_announce_seek_register_callbacks(broadcast ? &announce_callbacks : &scan_callbacks)
               != ERRCODE_SUCC) {
        app_role_finished("register_error", false);
        return;
    }
    osEventFlagsClear(callbacks, 0xffU);
    if (app_stop_requested()) {
        app_role_finished("stopped", false);
        return;
    }
    if (enable_sle() != ERRCODE_SUCC) {
        app_role_finished("enable_error", false);
        return;
    }
    const char *result = "stopped";
    uint32_t option = app_mode_option();
    if (!confirmed(READY)) {
        result = "enable_error";
    } else if (!app_stop_requested()) {
        uint32_t cursor = broadcast ? 0 : scan_begin(option);
        if ((broadcast ? configure_broadcast(option) : configure_scan()) != ERRCODE_SUCC) {
            result = "config_error";
        } else if (!app_stop_requested()) {
            errcode_t start = broadcast ? sle_start_announce(ADV_HANDLE) : sle_start_seek();
            if (start != ERRCODE_SUCC || !confirmed(STARTED)) {
                result = "start_error";
            } else {
                app_role_started();
                if (broadcast) {
                    (void)app_wait_stop(UINT32_MAX);
                } else {
                    scan_monitor(cursor);
                }
                errcode_t stop = broadcast ? sle_stop_announce(ADV_HANDLE) : sle_stop_seek();
                if (stop != ERRCODE_SUCC || !confirmed(STOPPED)) {
                    result = "stop_error";
                }
            }
        }
    }
    bool off = disable_sle() == ERRCODE_SUCC && confirmed(DISABLED);
    app_role_finished(off ? result : "disable_error", !off);
}
