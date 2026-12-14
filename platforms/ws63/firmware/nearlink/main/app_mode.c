/* SPDX-License-Identifier: AGPL-3.0-only */
#include <string.h>
#include "app_mode.h"
#include "cmsis_os2.h"
#include "discovery.h"
#include "native.h"
#include "securec.h"
#include "soc_osal.h"
#include "timing_suite.h"
#include "user_role.h"

enum {
    RUN = 1,
    STOP = 2
};

static osEventFlagsId_t events;
static app_role_t selected, owner;
static app_state_t state;
static uint32_t option;
static uint8_t peer[6];
static bool peer_set;
static const char *last_result = "none";

static void role_worker(void *argument) {
    (void)argument;
    for (;;) {
        (void)osEventFlagsWait(events, RUN, osFlagsWaitAny, osWaitForever);
        app_role_t role = owner;
        if (role == APP_ROLE_USER_T || role == APP_ROLE_USER_G) {
            app_user_run(role == APP_ROLE_USER_G);
        } else if (role == APP_ROLE_NATIVE) {
            app_native_run();
        } else {
            app_discovery_run(role);
        }
    }
}

static bool claim(app_role_t role) {
    unsigned flags = osal_irq_lock();
    bool available = state == APP_IDLE;
    if (available) {
        owner = role;
        state = APP_STARTING;
        last_result = "running";
    }
    osal_irq_restore(flags);
    return available;
}

bool app_timing_claim(void) {
    return claim(APP_ROLE_TIMING);
}

app_state_t app_state(void) {
    unsigned flags = osal_irq_lock();
    app_state_t value = state;
    osal_irq_restore(flags);
    return value;
}

void app_role_started(void) {
    unsigned flags = osal_irq_lock();
    if (state == APP_STARTING) {
        state = APP_RUNNING;
    }
    osal_irq_restore(flags);
}

void app_role_finished(const char *result, bool fault) {
    unsigned flags = osal_irq_lock();
    state = fault ? APP_FAULT : APP_IDLE;
    if (!fault) {
        owner = APP_ROLE_IDLE;
    }
    last_result = result;
    osal_irq_restore(flags);
}

bool app_stop_requested(void) {
    return app_state() == APP_STOPPING;
}

bool app_wait_stop(uint32_t timeout_ms) {
    uint32_t ticks =
        timeout_ms == UINT32_MAX
            ? osWaitForever
            : (uint32_t)(((uint64_t)timeout_ms * osKernelGetTickFreq() + 999U) / 1000U);
    uint32_t result = osEventFlagsWait(events, STOP, osFlagsWaitAny | osFlagsNoClear, ticks);
    return !(result & osFlagsError) && (result & STOP);
}

/* AT changes the selection only while idle. A worker owns its parameters through cleanup. */
uint32_t app_mode_option(void) {
    return option;
}

bool app_mode_peer(uint8_t address[6]) {
    if (peer_set) {
        memcpy(address, peer, sizeof(peer));
    }
    return peer_set;
}

bool app_native_owned(void) {
    unsigned flags = osal_irq_lock();
    bool native = owner == APP_ROLE_NATIVE;
    osal_irq_restore(flags);
    return native;
}

bool app_user_running(void) {
    unsigned flags = osal_irq_lock();
    bool running = state == APP_RUNNING && (owner == APP_ROLE_USER_T || owner == APP_ROLE_USER_G);
    osal_irq_restore(flags);
    return running;
}

at_ret_t app_mode_select(app_role_t role, uint32_t value, const uint8_t *address) {
    if (app_state() != APP_IDLE) {
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    }
    selected = role;
    option = value;
    peer_set = address != NULL;
    if (peer_set) {
        memcpy(peer, address, sizeof(peer));
    }
    return AT_RET_OK;
}

at_ret_t app_mode_status(void) {
    static const char *const roles[] = {"idle", "broadcast", "scan", "T", "G", "native", "timing"};
    static const char *const states[] = {"idle", "starting", "running", "stopping", "fault"};
    unsigned flags = osal_irq_lock();
    app_role_t active = owner;
    app_state_t activity = state;
    const char *result = last_result;
    osal_irq_restore(flags);
    char line[160];
    if (snprintf_s(line,
                   sizeof(line),
                   sizeof(line) - 1,
                   "+SLE STATUS selected=%s active=%s state=%s option=%u result=%s\r\n",
                   roles[selected],
                   roles[active],
                   states[activity],
                   option,
                   result)
        > 0) {
        uapi_at_report(line);
    }
    return AT_RET_OK;
}

at_ret_t app_mode_start(void) {
    if (selected == APP_ROLE_IDLE) {
        return AT_RET_CMD_PARA_ERROR;
    }
    if (!claim(selected)) {
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    }
    if (events == NULL) {
        events = osEventFlagsNew(NULL);
        const osThreadAttr_t attr = {.name = "SLERole",
                                     .stack_size = 8192,
                                     .priority = osPriorityNormal};
        if (events == NULL || osThreadNew(role_worker, NULL, &attr) == NULL) {
            app_role_finished("worker_error", true);
            return AT_RET_MALLOC_ERROR;
        }
    }
    osEventFlagsClear(events, STOP);
    osEventFlagsSet(events, RUN);
    return AT_RET_OK;
}

static void stop(bool timing_only) {
    unsigned flags = osal_irq_lock();
    app_role_t active = owner;
    bool busy = state == APP_STARTING || state == APP_RUNNING || state == APP_STOPPING;
    busy = busy && (!timing_only || active == APP_ROLE_TIMING);
    if (busy) {
        state = APP_STOPPING;
    }
    osal_irq_restore(flags);
    if (busy) {
        if (active == APP_ROLE_TIMING) {
            timing_request_stop();
        } else {
            osEventFlagsSet(events, STOP);
        }
    }
}

void app_timing_stop(void) {
    stop(true);
}

at_ret_t app_mode_stop(void) {
    stop(false);
    return app_mode_status();
}
