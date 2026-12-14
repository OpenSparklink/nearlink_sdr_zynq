/* SPDX-License-Identifier: AGPL-3.0-only */
#include "marker.h"
#include <stddef.h>
#include <stdarg.h>
#include <string.h>
#include "at.h"
#include "securec.h"
#include "sle_device_discovery.h"
#include "soc_osal.h"
#include "tcxo.h"
#include "user_role.h"

enum {
    MARKER_LENGTH = 20,
    MAX_COUNT = 200,
    INTERVAL_US = 100000,
    PHY_TIMEOUT_US = 5000000,
    RUN_TIMEOUT_US = 60000000,
};
static const uint8_t tag[] = "SLE-IQ-";
static const uint8_t phys[] = {SLE_PHY_2M, SLE_PHY_4M};
static const uint8_t mcs[] = {SLE_MCS_04, SLE_MCS_10};

enum stage {
    OFF,
    REQUEST_PHY,
    WAIT_PHY,
    TRANSMIT,
    RECEIVE
};
struct marker_stats {
    unsigned count, tried[2], accepted[2], unique[2], duplicate, bad;
};

/* AT arms or cancels the run. Only the role worker advances it. */
static struct {
    enum stage stage;
    bool cancel, initiator;
    uint16_t conn;
    unsigned profile;
    uint64_t next, deadline;
    bool phy_event;
    uint8_t actual_rate;
    errcode_t phy_status;
    struct marker_stats stats;
    uint8_t seen[2][(MAX_COUNT + 7) / 8];
    const char *result;
} run = {.result = "idle"};

static void report(const char *fmt, ...) {
    char line[180];
    va_list args;
    va_start(args, fmt);
    int n = vsnprintf_s(line, sizeof(line), sizeof(line) - 1, fmt, args);
    va_end(args);
    if (n > 0)
        uapi_at_report_to_single_channel(AT_UART_PORT, line);
}

static void snapshot(bool finish, const char *reason) {
    unsigned irq = osal_irq_lock();
    if (finish) {
        if (run.stage == OFF) {
            osal_irq_restore(irq);
            return;
        }
        run.stage = OFF;
        run.result = reason;
    }
    const char *result = run.result;
    struct marker_stats s = run.stats;
    bool receiver = run.initiator;
    osal_irq_restore(irq);
    report(
        "+SLEMARKER:%s,role=%c,count=%u,try2=%u,api2=%u,try4=%u,api4=%u,rx2=%u,rx4=%u,dup=%u,bad=%u\r\n",
        result,
        receiver ? 'G' : 'T',
        s.count,
        s.tried[0],
        s.accepted[0],
        s.tried[1],
        s.accepted[1],
        s.unique[0],
        s.unique[1],
        s.duplicate,
        s.bad);
}

static void fill(uint8_t *data, uint8_t rate, uint8_t seq) {
    memcpy(data, tag, sizeof(tag) - 1);
    data[7] = rate;
    data[8] = seq;
    for (unsigned i = 9; i < MARKER_LENGTH; ++i)
        data[i] = (uint8_t)(0x53u + 29u * i + seq);
}

void app_marker_phy(uint16_t conn, errcode_t status, const sle_set_phy_t *p) {
    unsigned irq = osal_irq_lock();
    if (run.stage != OFF && run.conn == conn) {
        bool valid = !status && p && p->rx_format == SLE_RADIO_FRAME_2
                     && p->tx_format == SLE_RADIO_FRAME_2 && p->tx_phy == p->rx_phy
                     && (p->rx_phy == SLE_PHY_2M || p->rx_phy == SLE_PHY_4M);
        run.actual_rate = valid ? 1u << p->rx_phy : 0;
        run.phy_status = status;
        run.phy_event = true;
    }
    osal_irq_restore(irq);
}

void app_marker_received(bool initiator, const uint8_t *value, uint16_t len) {
    if (!initiator || run.stage != RECEIVE || len < sizeof(tag) - 1
        || memcmp(value, tag, sizeof(tag) - 1))
        return;
    if (len != MARKER_LENGTH) {
        ++run.stats.bad;
        return;
    }
    uint8_t rate = value[7], seq = value[8], expected[MARKER_LENGTH];
    fill(expected, rate, seq);
    unsigned i = rate == 4;
    if ((rate != 2 && rate != 4) || seq >= run.stats.count || run.actual_rate != rate
        || memcmp(value, expected, sizeof(expected))) {
        ++run.stats.bad;
        return;
    }
    uint8_t *seen = &run.seen[i][seq / 8];
    uint8_t mask = 1u << (seq % 8);
    if (*seen & mask) {
        ++run.stats.duplicate;
        return;
    }
    *seen |= mask;
    ++run.stats.unique[i];
    if (run.stats.unique[i] == 1 || run.stats.unique[i] % 25 == 0)
        report("+SLEMARKER:RX,phy=%u,seq=%u,unique=%u\r\n", rate, seq, run.stats.unique[i]);
    if (run.stats.unique[0] == run.stats.count && run.stats.unique[1] == run.stats.count)
        snapshot(true, run.stats.bad ? "rx_bad" : "rx_complete");
}

static void request_phy(uint64_t now) {
    uint8_t phy = phys[run.profile];
    sle_set_phy_t p = {.tx_format = SLE_RADIO_FRAME_2,
                       .rx_format = SLE_RADIO_FRAME_2,
                       .tx_phy = phy,
                       .rx_phy = phy,
                       .tx_pilot_density = SLE_PHY_PILOT_DENSITY_16_TO_1,
                       .rx_pilot_density = SLE_PHY_PILOT_DENSITY_16_TO_1};
    unsigned irq = osal_irq_lock();
    run.phy_event = false;
    run.actual_rate = 0;
    run.stage = WAIT_PHY;
    osal_irq_restore(irq);
    run.next = now + PHY_TIMEOUT_US;
    errcode_t rc = sle_set_phy_param(run.conn, &p);
    if (rc) {
        report("+SLEMARKER:PHY_REQUEST_ERROR,rc=%08x\r\n", (unsigned)rc);
        snapshot(true, "phy_request_failed");
    }
}

void app_marker_poll(void) {
    if (run.stage == OFF)
        return;
    if (run.cancel) {
        snapshot(true, "stopped");
        return;
    }
    uint64_t now = uapi_tcxo_get_us();
    if (now >= run.deadline) {
        snapshot(true, "timeout");
        return;
    }
    if (run.stage == REQUEST_PHY) {
        request_phy(now);
        return;
    }
    unsigned irq = osal_irq_lock();
    bool updated = run.phy_event;
    uint8_t actual = run.actual_rate;
    errcode_t status = run.phy_status;
    run.phy_event = false;
    osal_irq_restore(irq);
    if (updated)
        report("+SLEMARKER:PHY,ft2_rate=%u,rc=%08x\r\n", actual, (unsigned)status);
    if (run.stage == RECEIVE)
        return;
    unsigned i = run.profile;
    uint8_t rate = 1u << phys[i];
    if (run.stage == WAIT_PHY) {
        if (!updated) {
            if (now >= run.next)
                snapshot(true, "phy_timeout");
            return;
        }
        if (actual != rate) {
            snapshot(true, "phy_mismatch");
            return;
        }
        errcode_t rc = sle_set_mcs(run.conn, mcs[i]);
        report("+SLEMARKER:MCS_SET,rate=%u,mcs=%u,rc=%08x\r\n", rate, mcs[i], (unsigned)rc);
        if (rc) {
            snapshot(true, "mcs_failed");
            return;
        }
        run.stage = TRANSMIT;
        run.next = now;
    }
    if (actual != rate) {
        snapshot(true, "phy_changed");
        return;
    }
    if (now < run.next)
        return;
    if (run.stats.tried[i] == run.stats.count) {
        if (i == 0) {
            run.profile = 1;
            run.stage = REQUEST_PHY;
        } else {
            bool complete = run.stats.accepted[0] == run.stats.count
                            && run.stats.accepted[1] == run.stats.count;
            snapshot(true, complete ? "tx_submitted" : "tx_partial");
        }
        return;
    }
    uint8_t data[MARKER_LENGTH];
    fill(data, rate, (uint8_t)run.stats.tried[i]);
    ++run.stats.tried[i];
    if (app_user_notify_marker(data, sizeof(data)) == 0)
        ++run.stats.accepted[i];
    run.next = now + INTERVAL_US;
}

void app_marker_end(void) {
    snapshot(true, "role_ended");
}

typedef struct {
    uint32_t present;
    int32_t count;
} marker_args_t;

static at_ret_t set_marker(const void *raw) {
    const marker_args_t *args = raw;
    uint64_t now = uapi_tcxo_get_us();
    unsigned irq = osal_irq_lock();
    if (args->count == 0) {
        run.cancel = true;
        osal_irq_restore(irq);
        return AT_RET_OK;
    }
    bool initiator;
    uint16_t conn;
    if (run.stage != OFF || !app_user_link(&conn, &initiator)) {
        osal_irq_restore(irq);
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    }
    memset(&run, 0, sizeof(run));
    run.initiator = initiator;
    run.conn = conn;
    run.stats.count = (unsigned)args->count;
    run.deadline = now + RUN_TIMEOUT_US;
    run.result = "running";
    run.stage = initiator ? RECEIVE : REQUEST_PHY;
    osal_irq_restore(irq);
    return AT_RET_OK;
}

static at_ret_t query_marker(void) {
    snapshot(false, NULL);
    return AT_RET_OK;
}

errcode_t app_marker_register(void) {
    static const at_para_parse_syntax_t syntax[] = {
        {.type = AT_SYNTAX_TYPE_INT,
         .last = true,
         .attribute = AT_SYNTAX_ATTR_AT_MIN_VALUE | AT_SYNTAX_ATTR_AT_MAX_VALUE,
         .offset = offsetof(marker_args_t, count),
         .entry.int_range = {0, MAX_COUNT}},
    };
    static const at_cmd_entry_t cmds[] = {{.name = "SLEMARKER",
                                           .cmd_id = 0x7020,
                                           .set = set_marker,
                                           .read = query_marker,
                                           .syntax = syntax}};
    return uapi_at_cmd_table_register(cmds, 1, sizeof(marker_args_t));
}
