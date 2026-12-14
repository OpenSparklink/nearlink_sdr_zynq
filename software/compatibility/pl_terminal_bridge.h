/* SPDX-License-Identifier: AGPL-3.0-only */
/* Transitional layouts shared with the remaining PL T engines. */
#ifndef SLE_PL_TERMINAL_BRIDGE_H
#define SLE_PL_TERMINAL_BRIDGE_H
#include "sle_app_core.h"
#include "sle_access.h"
#include "sle_clock.h"
#include "sle_cmtc.h"
#include "sle_iio.h"
#include "sle_pl_io_long.h"
#include "sle_link.h"
#include "sle_ll_init.h"
#include "sle_radio_core.h"
#include "sle_radio_pl_io.h"
#include "pl_node.h"
#include "sle_reply_admission.h"
#include "sle_result.h"
#include "sle_sdu.h"
#include "terminal_ssap_server.h"
#include "terminal_business.h"
#include "terminal_runtime.h"
#include <fcntl.h>
#include "../../platforms/e310/linux/uapi/pl_io_uapi.h"
#include <dirent.h>
#include <errno.h>
#include <inttypes.h>
#include <math.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#define US(x) ((int64_t)(x) * 4)
#define EVENT_LEAD_US 4500 /* STOP/START2, tune, LOAD, ARM before the G preamble */
#define PEER_WINDOW_US 100 /* G sync tolerance around the schedule */
#define RX_DRAIN_US 300 /* TODO(HIL): publication/service budget, not an RX timestamp tolerance */
#define PEER_FRESH_NS 100000000LL /* as sle_ll_g.h */
#define CAL_TTL (RADIO_FS / 4)    /* same 250 ms policy as sle_ll_g.h */
#define ADV_MISS_LIMIT 3
#define TX_SLOTS 4
/* Fixed storage; overflow retains the latest (including a failing) attempt.
 * Tracing adds no allocation/formatting/I/O in the measured path. Existing
 * record() and radio operations are deliberately retained and timed. */
#define ADV_TRACE_CAP 8192
enum {
    AT_BEGIN,
    AT_RECORD_BEGIN,
    AT_RECORD_END,
    AT_SETTLE_BEGIN,
    AT_SETTLE_END,
    AT_RX_BEGIN,
    AT_RX_END,
    AT_TX_BEGIN,
    AT_TX_END,
    AT_RESTART_BEGIN,
    AT_RESTART_END,
    AT_OBSERVE_BEGIN,
    AT_OBSERVE_END,
    AT_INDEX_END,
    AT_END,
    AT_COUNT
};
typedef struct {
    int64_t ns[AT_COUNT], cpu_ns[2], nvcsw[2], nivcsw[2];
    int64_t rx_sync, offset, head, first, required_lead;
    unsigned advertisement, miss_run;
    int usage_valid[2], witness, restarted, index_checked, index_result;
} pl_t_adv_trace;
/* Pre-connection attempts, including attempts rejected before submission.
 * Separate active/preparing and pending TX pointers: settling the previous TX
 * must never attach its terminal to the next attempt. Circular storage keeps
 * the latest failure on overflow; at most one job can be pending.
 * Usage sampling is two clock_gettime + two getrusage calls per measured
 * phase, not per poll. It perturbs timing; target cost is TODO(HIL). */
#define TX_TRACE_CAP 8192
enum {
    JT_ENSURE,
    JT_HEAL_RX,
    JT_RX_TUNE,
    JT_TX_TUNE,
    JT_ENSURE_SETTLE,
    JT_RESTART,
    JT_RECORD,
    JT_PRE_SETTLE,
    JT_SCHEDULE_HEAD,
    JT_HEAD,
    JT_INDEX,
    JT_SUBMIT_SETTLE,
    JT_SUBMIT,
    JT_POST_SETTLE,
    JT_COUNT
};
typedef struct {
    int64_t ns[2], cpu_ns[2], nvcsw[2], nivcsw[2];
    int usage_valid[2];
} pl_t_tx_phase;
typedef struct {
    pl_t_tx_phase phase[JT_COUNT];
    int64_t begin_ns, submit_end_ns, poll_ns[2], schedule_head, head, first, actual;
    uint64_t sequence, job;
    unsigned advertisement, polls;
    int code, index_checked, index_result, submit_result, poll_result;
    const char *class, *terminal;
} pl_t_tx_trace;
enum {
    ST_MAIN,
    ST_ARGS,
    ST_LOG,
    ST_RX_CHECK,
    ST_OPEN_BEGIN,
    ST_OPEN_END,
    ST_GAIN_BEGIN,
    ST_GAIN_END,
    ST_CAL,
    ST_COUNT
};
/* Access window offsets the WS63 sle_uart client answered on air (frozen
 * sle-rt T, 2026-10-28). With sle_ll_adv_t.c's 5/15 ms the client decoded the
 * advertisement but never sent a request (2026-11-01). Both are advertiser
 * choices in the standard; this is the interoperable pair. */
#define T_REQ_US 2500
#define T_RSP_US 12500

typedef struct {
    int plain_terminal, secure_terminal, dual_peer, dual_events, binary_stdin, aggregate_sdu;
    uint16_t ft2_tx_wire, ft2_tx_after_slots;
    uint8_t ft2_rx_wire;
    uint8_t stream_until_stop;
    uint8_t discard_log;
    uint8_t ft2_period_refresh;
    int observe_event, live_phy, fixed_16m, phy_instant, rolling_fastlock, preload_frame;
    uint8_t local[6];
    int seconds, connect_seconds, hold_seconds, tx_lead_us, rx_gain_db, access_response_us;
    int event0_19b, events, diag_events, compact_records, connection_bw, connection_format,
        validate_only, cpu, fifo_prio;
    /* TODO(HIL): measured bounds are pending; these are configuration, not WCET. */
    int prepare_us, fire_us, guard_us, recover_us;
    const char *tx_gain, *log;
} pl_t_options;
extern pl_t_options pl_t_options_value;

/* ANCHOR_FOLLOW-N: allocated once, before radio setup; exactly N event slots. */
typedef struct {
    uint64_t epoch, base, sample;
    int64_t boundary;
    uint32_t gap, overflow, unsupported, cfg_rejected, crc12, crc24, duplicates;
    int valid, error;
} pl_t_counter;
typedef struct {
    int64_t k, sync, gate, anchor, first_dac, peer_rx_tag;
    int64_t peer_sync, peer_offset, peer_offset_next, peer_error;
    int peer_tracking, peer_error_valid, peer_slew_limited;
    int64_t selected_ns, prepare_ns, tune_start_ns, tune_end_ns;
    int64_t rx_start_ns, rx_end_ns, done_ns, submit_slack;
    unsigned event_class;
    unsigned phys, mhz, seed, tx_sn, tx_nesn, rx_sn, rx_nesn, tx_empty, rx_empty;
    unsigned len, retx, played, peer, acked, delivered, duplicates, rx_restarted;
    uint32_t identity, ack_before, dup_before;
    uint8_t payload[19];
    int present, complete, payload_valid;
    unsigned reverse_valid, reverse_id, reverse_byte;
    const char *outcome;
    /* Independent of the pre-access circular trace; allocated/touched before setup. */
    pl_t_tx_trace tx;
    sle_pl_io_retained_word retained_words[4];
    unsigned retained_count;
    int cal_rejected;
    int64_t cal_start, cal_end, cal_origin, cal_event_end, cal_now;
} pl_t_event;
typedef struct {
    pl_t_event event;
    pl_t_counter counters[2];
} pl_t_saved;

typedef struct {
    uint8_t data[4096];
    size_t start, end;
} pl_t_binary_input;

/* Last access request and first connection receipts. No frame data. */
typedef struct {
    int64_t k;
    uint64_t id;
    int mhz;
    uint32_t status, reason;
} pl_t_access_receipt;

typedef struct {
    unsigned seen, offset_us;
    uint16_t offered_tx_offset;
    const char *stage;
    int admission, reject_reason, budget_us;
    int64_t response_slack, event_slack; /* 4 MHz ticks */
    pl_t_access_receipt replies[16];
} pl_t_access_diag;

/* Extended FT2 only. Count scheduling losses separately from PL receipts. */
typedef struct {
    unsigned planned, missed_arm, missed_ready, missed_lead, submit_late, submit_busy;
    unsigned prepare_late, no_credit, silent, empty, calibration_due, data, retries, control;
    unsigned aggregate_pdus, aggregate_sdus;
    int64_t after_calibration, after_no_rx;
    unsigned missed_after_calibration, missed_full_guard, no_rx, consecutive_no_rx;
    unsigned late_primary, late_alternate, late_unsealed;
    unsigned no_rx_run, max_no_rx_run, retry_after_no_rx, max_cal_age_us;
    unsigned late_before_submit, late_at_submit;
} pl_t_ft2_stats;

typedef struct {
    sle_radio_pl_io *r;
    radio_cal cal;
    sle_peer_clock_t peer_clock;
    int peer_tracking;
    int64_t peer_bound; /* half event period minus the window half-width, samples */
    uint64_t cal_refreshes, cal_drifts;
    int64_t cal_refresh_last, cal_self_min, cal_self_max;
    FILE *log;
    int err;
    const char *reason;
    int64_t deadline_ns, rx_min;
    uint8_t marker[16];
    /* access */
    uint8_t peer[6];
    sle_tx_indication_t txi;
    int64_t request_sample;
    unsigned adv_miss_run, adverts, requests;
    pl_t_access_diag access_diag;
    pl_t_adv_trace *adv_traces, *adv_active;
    unsigned adv_trace_count, adv_trace_dropped;
    pl_t_tx_trace *tx_traces, *tx_active, *tx_pending;
    uint64_t tx_trace_total;
    int64_t startup_ns[ST_COUNT];
    /* connection */
    sle_link_t *link;
    sle_pl_io_retained_word phy_event_receipt, phy_peer_receipt;
    int phy_anchor_frozen;
    sle_sdu_rx sdu;
    terminal_ssap_server ssap;
    terminal_runtime pairing;
    pairing_tx_store pair_tx;
    pairing_rx pair_rx;
    unsigned pair_state;
    terminal_sdu_queue terminal_tx;
    terminal_input terminal_input;
    pl_t_binary_input binary_input;
    int terminal_ready;
    unsigned context_slot;
    uint64_t connection_id, write_confirms;
    uint8_t tx[TX_SLOTS][SLIO_FT2_TX_MAX_PLAIN];
    int tx_used[TX_SLOTS];
    int last_sent; /* our reply of the previous event reached the DAC */
    int cmtc_peer_rsp;
    unsigned events, played, flipped, silent_mismatch, expired, valid, self_witness, self_missing;
    int64_t first_peer_ns, last_peer_ns;
    pl_t_counter counters[4], *n_counters;
    pl_t_event *n_events, *active;
    sle_pl_io_store store;
    pl_t_saved decoded;
    unsigned n_started, n_delivered, n_fresh;
    unsigned no_reply, bodyfail, mismatch, duplicate, prepare_late, skipped;
    pl_t_ft2_stats ft2;
    int quiet, deferred_errno;
    const char *deferred_error;
    int64_t accepted_ns, recall_start_ns, recall_end_ns, connection_ns, period_ns;
    int recall_applied;
} pl_t_app;

extern volatile sig_atomic_t pl_t_interrupted;
void pl_t_record(pl_t_app *a, const char *kind, const char *fmt, ...);
int pl_t_calibrate(pl_t_app *a);
int pl_t_advertise(pl_t_app *a);
pl_t_event *pl_t_event_begin(pl_t_app *, const sle_link_tx_t *);
int pl_t_retained_startup(pl_t_app *a);
void pl_t_peer_summary(pl_t_app *a);
void pl_t_tx_trace_records(pl_t_app *a, int stopped);
void pl_t_adv_trace_records(pl_t_app *a, int stopped);
void pl_t_bounded_records(pl_t_app *a, int stopped, const char *reason);
void pl_t_counter_records(pl_t_app *a);
pl_t_tx_trace *pl_t_tx_trace_begin(pl_t_app *, const char *, unsigned);
void pl_t_adv_trace_end(pl_t_app *);
int pl_t_send_a1(pl_t_app *, int64_t, int, unsigned, unsigned, const uint8_t *, size_t, int64_t *);
int pl_t_wait_sample(pl_t_app *, int64_t);
void pl_t_fail(pl_t_app *, const char *, int);
int pl_t_live(pl_t_app *);
void pl_t_pause_us(pl_t_app *, long);
int64_t pl_t_now(pl_t_app *);
int pl_t_poll_tx(pl_t_app *);
int pl_t_tx_settle(pl_t_app *);
int pl_t_traced_settle(pl_t_app *, unsigned);
int pl_t_traced_tx(pl_t_app *, int64_t, unsigned, unsigned, unsigned, const uint8_t *, size_t);
int pl_t_tune(pl_t_app *, int, int);
int pl_t_ensure(pl_t_app *, int, int, int, uint32_t, uint32_t);
int pl_t_read_frame(pl_t_app *, sle_found_frame_t *);
void pl_t_peer_observe(pl_t_app *, int64_t, int64_t);
int pl_t_cal_refresh(pl_t_app *, int64_t, int64_t);
unsigned pl_t_a2_info(const sle_link_tx_t *);
int pl_t_first_event(pl_t_app *, sle_link_t *, sle_link_tx_t *, sle_frame_t *, sle_link_rx_out_t *);
void pl_t_event_payload(uint8_t[19], unsigned);
int pl_t_retained_cal_guard(pl_t_app *, int64_t, int64_t, int64_t);
pl_t_adv_trace *pl_t_adv_trace_begin(pl_t_app *, int64_t, int);
void pl_t_counter_poll(pl_t_app *, unsigned, int64_t);
void pl_t_tx_phase_edge(pl_t_tx_trace *, unsigned, unsigned);
int pl_t_secure_pre_event(pl_t_app *, sle_link_t *);
int pl_t_queue_pdu(pl_t_app *, const uint8_t *, size_t);
void pl_t_terminal_poll(pl_t_app *);
void pl_t_on_sdu(void *, const uint8_t *, size_t, unsigned);
int sle_pl_terminal_main(int argc, char **argv, int lmac_available);
#endif
