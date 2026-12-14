/* SPDX-License-Identifier: AGPL-3.0-only */
/* UART-selectable, one-shot WS63 factory TX. The controller paces individual packets. */
#include <stdarg.h>
#include <stddef.h>
#include "app_mode.h"
#include "timing_suite.h"
#include "cmsis_os2.h"
#include "securec.h"
#include "sle_device_discovery.h"
#include "sle_factory_manager.h"
#include "tcxo.h"

enum {
    RUN = 1,
    STOP = 2,
    ENABLED = 4,
    STARTED = 8,
    ENDED = 16,
    DISABLED = 32
};
enum {
    QUIET,
    FT1_1M,
    FT1_2M,
    FT1_4M,
    FT2_2M
};

typedef struct {
    uint32_t present;
    int32_t profile, on_ms, gap_ms, interval;
} run_args_t;

static osEventFlagsId_t events;
static unsigned run_id;
static run_args_t request;
static unsigned packets, bursts;
static bool end_ok;
static const char *last_result = "none";
static volatile errcode_t enable_status, start_status, disable_status;
static volatile uint32_t start_us, end_us;
static volatile sle_rf_trx_end_cmp_evt_t end_event;

static uint32_t now_us(void) {
    return (uint32_t)uapi_tcxo_get_us();
}

static void report(const char *fmt, ...) {
    char line[256];
    va_list args;
    va_start(args, fmt);
    int len = vsnprintf_s(line, sizeof(line), sizeof(line) - 1, fmt, args);
    va_end(args);
    if (len > 0) {
        uapi_at_report_to_single_channel(AT_UART_PORT, line);
    }
}

static void on_enable(errcode_t status) {
    enable_status = status;
    osEventFlagsSet(events, ENABLED);
}

static void on_disable(errcode_t status) {
    disable_status = status;
    osEventFlagsSet(events, DISABLED);
}

static void on_start(errcode_t status) {
    start_us = now_us();
    start_status = status;
    osEventFlagsSet(events, STARTED);
}

static void on_end(sle_rf_trx_end_cmp_evt_t *event) {
    end_us = now_us();
    end_event = *event;
    osEventFlagsSet(events, ENDED);
}

static sle_announce_seek_callbacks_t stack_callbacks = {.sle_enable_cb = on_enable,
                                                        .sle_disable_cb = on_disable};
static sle_factory_callbacks_t factory_callbacks = {.rf_tx_start_cb = on_start,
                                                    .rf_trx_end_cb = on_end};

/* Keep flags latched so STOP cannot be consumed by the wrong phase of a shot. */
static uint32_t wait_flags(uint32_t mask, uint32_t deadline) {
    int32_t left = (int32_t)(deadline - now_us());
    uint32_t ticks =
        left > 0 ? ((uint64_t)(unsigned)left * osKernelGetTickFreq() + 999999) / 1000000 : 0;
    uint32_t value = osEventFlagsWait(events, mask, osFlagsWaitAny | osFlagsNoClear, ticks);
    return (value & osFlagsError) ? 0 : value & mask;
}

static bool stopped(void) {
    return (osEventFlagsGet(events) & STOP) != 0;
}

static sle_rf_tx_start_t parameters(void) {
    static const uint8_t phy[] = {0, SLE_RF_PHY_1M, SLE_RF_PHY_2M, SLE_RF_PHY_4M, SLE_RF_PHY_2M};
    bool polar = request.profile == FT2_2M;
    return (sle_rf_tx_start_t){
        .tx_freq = 39,
        .tx_power = SLE_RF_POWER_LEVEL_0,
        .test_data_len = 255,
        .pk_payload_type = SLE_RF_PATLOAD_TYPE_0,
        .tx_phy = phy[request.profile],
        /* SDK108's factory AT passes wire value 2 for the verified FT2 factory frame. */
        .tx_format = polar ? 2 : 0,
        .tx_rate = polar ? SLE_RF_TX_RATE_QPSK : SLE_RF_TX_RATE_GFSK,
        .tx_pilot_ratio = polar ? SLE_RF_PILOT_RATIO_16_1 : SLE_RF_PILOT_RATIO_NO,
        .tx_polar_r = polar ? SLE_RF_TX_POLAR_3_4 : SLE_RF_TX_POLAR_NO,
        .tx_interval = (uint16_t)request.interval,
    };
}

/* No UART writes during transmission. All paths after accepted START issue local END. */
static const char *send_burst(sle_rf_tx_start_t *params, unsigned burst, uint32_t limit) {
    osEventFlagsClear(events, STARTED | ENDED);
    uint32_t submitted = now_us();
    uint32_t deadline = submitted + request.on_ms * 1000U;
    if ((int32_t)(limit - deadline) < 0) {
        return "deadline";
    }
    if (sle_rf_tx_start(params) != ERRCODE_SUCC) {
        return "start_error";
    }
    end_ok = false;
    uint32_t started = wait_flags(STARTED | STOP, deadline);
    if ((started & STARTED) && start_status == ERRCODE_SUCC && !(started & STOP)) {
        (void)wait_flags(STOP, deadline);
    }
    uint32_t ending = now_us();
    errcode_t end_rc = sle_rf_trx_end();
    bool confirmed = end_rc == ERRCODE_SUCC && wait_flags(ENDED, ending + 120000U);
    end_ok = confirmed && end_event.status == 0;
    unsigned count = end_ok ? end_event.num_packets : 0;
    if (end_ok) {
        packets += count;
        ++bursts;
    }
    report(
        "+TMR END id=%u burst=%u status=%d packets=%u submit_us=%u start_us=%u end_req_us=%u end_cb_us=%u\r\n",
        run_id,
        burst,
        confirmed ? (int)end_event.status : -1,
        count,
        submitted,
        (started & STARTED) ? start_us : 0,
        ending,
        confirmed ? end_us : 0);
    if (!end_ok) {
        return "end_error";
    }
    if (stopped()) {
        return "stopped";
    }
    if (!(started & STARTED) || start_status != ERRCODE_SUCC || !count) {
        return "start_error";
    }
    return NULL;
}

static const char *run_shot(bool *fault) {
    if (request.profile == QUIET) {
        (void)wait_flags(STOP, now_us() + request.on_ms * 1000U);
        return stopped() ? "stopped" : "ok";
    }
    if (sle_announce_seek_register_callbacks(&stack_callbacks) != ERRCODE_SUCC
        || sle_factory_register_callbacks(&factory_callbacks) != ERRCODE_SUCC) {
        return "register_error";
    }
    if (stopped()) {
        return "stopped";
    }
    if (enable_sle() != ERRCODE_SUCC) {
        return "enable_error";
    }
    const char *result = "enable_error";
    if (wait_flags(ENABLED, now_us() + 2000000U) && enable_status == ERRCODE_SUCC) {
        sle_rf_tx_start_t params = parameters();
        report(
            "+TMR RF id=%u channel=39 power=0 len=255 prbs=9 phy=%u format=%u rate=%u pilots=%u polar=%u interval=%u\r\n",
            run_id,
            params.tx_phy,
            params.tx_format,
            params.tx_rate,
            params.tx_pilot_ratio,
            params.tx_polar_r,
            params.tx_interval);
        /* Reserve 150 ms at the end of the three-second window for END confirmation. */
        uint32_t limit = now_us() + 2850000U;
        result = stopped() ? "stopped" : send_burst(&params, 1, limit);
        if (result == NULL && request.gap_ms) {
            (void)wait_flags(STOP, end_us + request.gap_ms * 1000U);
            result = stopped() ? "stopped" : send_burst(&params, 2, limit);
        }
    }
    /* A missing END latches FAULT even if disable subsequently succeeds. */
    *fault = !end_ok;
    errcode_t off = disable_sle();
    if (off != ERRCODE_SUCC || !wait_flags(DISABLED, now_us() + 1500000U)
        || disable_status != ERRCODE_SUCC) {
        *fault = true;
        return "disable_error";
    }
    return result ? result : "ok";
}

static void timing_worker(void *arg) {
    (void)arg;
    for (;;) {
        osEventFlagsWait(events, RUN, osFlagsWaitAny, osWaitForever);
        bool fault = false;
        const char *result = run_shot(&fault);
        last_result = result;
        unsigned id = run_id, n = packets, b = bursts, ok = end_ok;
        app_role_finished(result, fault);
        report("+TMR DONE id=%u result=%s bursts=%u packets=%u end_ok=%u\r\n",
               id,
               result,
               b,
               n,
               ok);
    }
}

static at_ret_t timing_help(void) {
    uapi_at_report(
        "+TMR HELP AT+TMRRUN=profile,on_ms,gap_ms,interval; AT+TMRSTATUS; AT+TMRSTOP\r\n"
        "+TMR PROFILES 0=quiet 1=ft1-1m 2=ft1-2m 3=ft1-4m 4=ft2-2m on_ms=100..1000 gap_ms=0|100..800 interval=50..255x125us\r\n");
    return AT_RET_OK;
}

static at_ret_t timing_status(void) {
    static const char *const names[] = {"idle", "busy", "busy", "busy", "fault"};
    report("+TMR STATUS state=%s id=%u result=%s bursts=%u packets=%u end_ok=%u\r\n",
           names[app_state()],
           run_id,
           last_result,
           bursts,
           packets,
           end_ok);
    return AT_RET_OK;
}

void timing_request_stop(void) {
    osEventFlagsSet(events, STOP);
}

static at_ret_t timing_stop(void) {
    app_timing_stop();
    return timing_status();
}

static at_ret_t timing_run(const void *raw) {
    const run_args_t *cmd = raw;
    if ((cmd->gap_ms && cmd->gap_ms < 100) || (cmd->profile == QUIET && cmd->gap_ms)) {
        return AT_RET_CMD_PARA_ERROR;
    }
    if (!app_timing_claim()) {
        timing_status();
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    }
    if (events == NULL) {
        events = osEventFlagsNew(NULL);
        const osThreadAttr_t attr = {.name = "SLETiming",
                                     .stack_size = 4096,
                                     .priority = osPriorityAboveNormal};
        if (events == NULL || osThreadNew(timing_worker, NULL, &attr) == NULL) {
            app_role_finished("worker_error", true);
            return AT_RET_MALLOC_ERROR;
        }
    }
    osEventFlagsClear(events, STOP | ENABLED | DISABLED);
    request = *cmd;
    ++run_id;
    packets = bursts = 0;
    end_ok = true;
    last_result = "running";
    app_role_started();
    report("+TMR BEGIN id=%u profile=%d on_ms=%d gap_ms=%d interval=%d\r\n",
           run_id,
           cmd->profile,
           cmd->on_ms,
           cmd->gap_ms,
           cmd->interval);
    osEventFlagsSet(events, RUN);
    return AT_RET_OK;
}

#define INTEGER(field, minimum, maximum, final)                                                    \
    {                                                                                              \
        .type = AT_SYNTAX_TYPE_INT, .last = final,                                                 \
        .attribute = AT_SYNTAX_ATTR_AT_MIN_VALUE | AT_SYNTAX_ATTR_AT_MAX_VALUE,                    \
        .offset = offsetof(run_args_t, field),                                                     \
        .entry.int_range = {.min_val = minimum, .max_val = maximum}                                \
    }

static const at_para_parse_syntax_t run_syntax[] = {INTEGER(profile, QUIET, FT2_2M, false),
                                                    INTEGER(on_ms, 100, 1000, false),
                                                    INTEGER(gap_ms, 0, 800, false),
                                                    INTEGER(interval, 50, 255, true)};

errcode_t timing_register_commands(void) {
    static const at_cmd_entry_t commands[] = {
        {.name = "TMRHELP", .cmd_id = 0x7000, .cmd = timing_help},
        {.name = "TMRRUN", .cmd_id = 0x7001, .set = timing_run, .syntax = run_syntax},
        {.name = "TMRSTATUS", .cmd_id = 0x7002, .cmd = timing_status},
        {.name = "TMRSTOP", .cmd_id = 0x7003, .cmd = timing_stop},
    };
    return uapi_at_cmd_table_register(commands,
                                      sizeof(commands) / sizeof(*commands),
                                      sizeof(request));
}
