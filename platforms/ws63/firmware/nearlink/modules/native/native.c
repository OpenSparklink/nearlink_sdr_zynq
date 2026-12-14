/* SPDX-License-Identifier: AGPL-3.0-only */
/* Native diagnostics retain the SDK's AT table, parser, handlers and UART callbacks. */
#include <string.h>
#include "app_mode.h"
#include "cmsis_os2.h"
#include "native.h"
#include "sle_device_discovery.h"
#include "sle_factory_manager.h"
#include "soc_osal.h"

enum {
    ENABLED = 1,
    DISABLED = 2,
    ENDED = 4,
    BAD = 8
};
typedef enum {
    RF_IDLE,
    RF_ACTIVE,
    RF_ENDING,
    RF_FAILED
} rf_state_t;
static volatile rf_state_t factory;
static osEventFlagsId_t callbacks;
static sle_rf_trx_end_callback sdk_end;
static at_set_func_t sdk_start_cmd;
static at_cmd_func_t sdk_end_cmd;

static void enabled(errcode_t status) {
    osEventFlagsSet(callbacks, status == ERRCODE_SUCC ? ENABLED : BAD);
}
static void disabled(errcode_t status) {
    osEventFlagsSet(callbacks, status == ERRCODE_SUCC ? DISABLED : BAD);
}
static void ended(sle_rf_trx_end_cmp_evt_t *event) {
    if (sdk_end != NULL) {
        sdk_end(event);
    }
    factory = event->status == 0 ? RF_IDLE : RF_FAILED;
    osEventFlagsSet(callbacks, ENDED);
}
static sle_announce_seek_callbacks_t stack_cb = {.sle_enable_cb = enabled,
                                                 .sle_disable_cb = disabled};

/* SLEFACCALLBACK can replace the native callback table at any time before a shot. */
errcode_t __real_sle_factory_register_callbacks(sle_factory_callbacks_t *table);
errcode_t __wrap_sle_factory_register_callbacks(sle_factory_callbacks_t *table);
errcode_t __wrap_sle_factory_register_callbacks(sle_factory_callbacks_t *table) {
    if (!app_native_owned() || table == NULL) {
        return __real_sle_factory_register_callbacks(table);
    }
    static sle_factory_callbacks_t forwarding;
    forwarding = *table;
    sdk_end = table->rf_trx_end_cb;
    forwarding.rf_trx_end_cb = ended;
    return __real_sle_factory_register_callbacks(&forwarding);
}

static bool wait_callback(uint32_t bit) {
    return osEventFlagsWait(callbacks, bit | BAD, osFlagsWaitAny, 2U * osKernelGetTickFreq())
           == bit;
}

static bool finish_factory(void) {
    if (factory == RF_ACTIVE) {
        factory = RF_ENDING;
        if (sle_rf_trx_end() != ERRCODE_SUCC) {
            return false;
        }
    }
    if (factory == RF_ENDING) {
        (void)wait_callback(ENDED);
    }
    return factory == RF_IDLE;
}

void app_native_run(void) {
    if (callbacks == NULL) {
        callbacks = osEventFlagsNew(NULL);
    }
    static sle_factory_callbacks_t factory_cb;
    if (callbacks == NULL || sle_announce_seek_register_callbacks(&stack_cb) != ERRCODE_SUCC
        || sle_factory_register_callbacks(&factory_cb) != ERRCODE_SUCC) {
        app_role_finished("register_error", false);
        return;
    }
    osEventFlagsClear(callbacks, ENABLED | DISABLED | ENDED | BAD);
    factory = RF_IDLE;
    if (app_stop_requested()) {
        app_role_finished("stopped", false);
        return;
    }
    if (enable_sle() != ERRCODE_SUCC) {
        app_role_finished("enable_error", false);
        return;
    }
    const char *result = "enable_error";
    if (wait_callback(ENABLED)) {
        app_role_started();
        (void)app_wait_stop(UINT32_MAX);
        result = "stopped";
    }
    bool rf_off = finish_factory();
    /* A native SLEATCOMMONREGCBK can replace the stack callback table. */
    bool registered = sle_announce_seek_register_callbacks(&stack_cb) == ERRCODE_SUCC;
    bool off = disable_sle() == ERRCODE_SUCC && registered && wait_callback(DISABLED);
    app_role_finished(!off ? "disable_error" : !rf_off ? "end_error" : result, !off || !rf_off);
}

static at_ret_t already_enabled(void) {
    return AT_RET_OK;
}

static at_ret_t native_start(const void *args) {
    if (factory != RF_IDLE) {
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    }
    osEventFlagsClear(callbacks, ENDED);
    at_ret_t ret = sdk_start_cmd(args);
    if (ret == AT_RET_OK) {
        factory = RF_ACTIVE;
    }
    return ret;
}

static at_ret_t native_end(void) {
    rf_state_t previous = factory;
    if (previous == RF_ENDING) {
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    }
    osEventFlagsClear(callbacks, ENDED);
    factory = RF_ENDING;
    at_ret_t ret = sdk_end_cmd();
    if (ret != AT_RET_OK && factory == RF_ENDING) {
        factory = previous;
    }
    return ret;
}

const at_cmd_entry_t *__real_at_cmd_find_entry(char *str, uint16_t *offset);
const at_cmd_entry_t *__wrap_at_cmd_find_entry(char *str, uint16_t *offset);
const at_cmd_entry_t *__wrap_at_cmd_find_entry(char *str, uint16_t *offset) {
    const at_cmd_entry_t *entry = __real_at_cmd_find_entry(str, offset);
    if (entry == NULL || (entry->cmd_id >= 0x7000 && entry->cmd_id < 0x7100)) {
        return entry;
    }
    const char *name = entry->name;
    if (strncmp(name, "SLE", 3) != 0 && strncmp(name, "SSAP", 4) != 0) {
        return entry;
    }
    if (!app_native_owned() || app_state() != APP_RUNNING) {
        uapi_at_report("+SLE native diagnostics require running mode 5\r\n");
        return NULL;
    }
    /* SDK 1.10.108 has two SLEENABLE entries. Both are execute-only. Keep
     * vendor TX/RX parsing and handlers; the AT worker dispatches serially. */
    static const at_cmd_entry_t enable = {.name = "SLEENABLE", .cmd = already_enabled};
    static const at_cmd_entry_t disable = {.name = "SLEDISABLE", .cmd = app_mode_stop};
    static at_cmd_entry_t tx = {.name = "SLETX", .set = native_start};
    static at_cmd_entry_t rx = {.name = "SLERX", .set = native_start};
    static const at_cmd_entry_t end = {.name = "SLETRXEND", .cmd = native_end};
    if (strcmp(name, "SLEENABLE") == 0) {
        return &enable;
    }
    if (strcmp(name, "SLEDISABLE") == 0) {
        return &disable;
    }
    if (strcmp(name, "SLETX") == 0 || strcmp(name, "SLERX") == 0) {
        at_cmd_entry_t *start = name[3] == 'T' ? &tx : &rx;
        start->syntax = entry->syntax;
        sdk_start_cmd = entry->set;
        return start;
    }
    if (strcmp(name, "SLETRXEND") == 0) {
        sdk_end_cmd = entry->cmd;
        return &end;
    }
    return entry;
}
