/* SPDX-License-Identifier: AGPL-3.0-only */
/* Transitional layouts shared with the remaining PL G services. */
#ifndef SLE_PL_GATEWAY_BRIDGE_H
#define SLE_PL_GATEWAY_BRIDGE_H
#include "sle_app_core.h"
#include "sle_ll_g.h"
#include "sle_radio_core.h"
#include "sle_radio_pl_io.h"
#include "pl_node.h"
#include "sle_g_ssap.h"
#include "sle_access.h"
#include "sle_access_profile.h"
#include "sle_iio.h"
#include "sle_pl_io_long.h"
#include "../../platforms/e310/linux/uapi/pl_io_uapi.h"
#include <errno.h>
#include <ctype.h>
#include <inttypes.h>
#include <math.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define PROFILE_RESPONSE_DELAY_US 10000u
#define PL_WINDOW_US 100
#define LL_REQUEST_MAX 32
typedef struct {
    int retained_fetch_repeat;
    uint8_t local[6], server[6];
    uint32_t lid, crc, slot;
    int seconds, attempts, tx_lead_us, connect_seconds, hold_seconds, witness_diag,
        rx_gain_db, ssap_mtu;
    int order, g_to_t_max, t_to_g_max, ifs_us, inter_us;
    int event_period, group_period, start_us, timeout_10ms, event0_only, events,
        diag_events, compact_records, connection_bw, connection_format, ft2_pilot4, peer_slot_reply,
        fixed_16m, cpu, fifo_prio, anchor_transfer;
    int write_every, write_len, write_options, validate_only;
    sle_reply_backend_t backend;
    const char *hop_map;
    const char *tx_gain, *log, *ssap_write, *ll_request;
    uint16_t ll_opcodes[LL_REQUEST_MAX];
    unsigned ll_count;
    const char *param_update;
    int param_k, param_period, param_latency, param_timeout, param_negotiated;
    const char *hopmap_update, *hopmap_spec;
    int hopmap_k;
    uint8_t hopmap[10];
} pl_g_options;
extern pl_g_options pl_g_options_value;
/* ANCHOR_FOLLOW-N: allocated once, before radio setup; exactly N event slots. */
typedef struct {
    sle_radio_pl_io_reply_st status;
    uint64_t epoch, base, job;
    int status_valid, status_error, count, have_peer, kind, now_valid;
    int64_t now, end;
    const char *exit;
} pl_g_rx_trace;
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
    uint32_t tx_before, retx_before, miss_before, deliver_before, badbody_before;
    unsigned delta_tx, delta_retx, delta_miss, delta_deliver, delta_badbody, link_down;
    int64_t tx_tune_ns, reply_offset;
    int write_seq, reply_kind;
    unsigned tx_proc, ack_proc;
    uint32_t proc_rx_before, proc_ack_before;
    sle_ll_proc_record ctrl;
    uint8_t payload[255];
    unsigned delivered_len;
    int present, complete, payload_valid;
    unsigned reverse_valid, reverse_id, reverse_byte;
    const char *outcome;
    pl_g_rx_trace rx;
    sle_pl_io_retained_word retained_words[4];
    unsigned retained_count;
    int cal_rejected;
    int64_t cal_start, cal_end, cal_origin, cal_event_end, cal_now;
} pl_g_event;
typedef struct {
    int requested, queued, accepted, applied;
    int64_t k_requested, k_ref;
    uint32_t old_period, new_period;
    uint64_t generation_before, generation_after;
    sle_param_update_t selected;
} pl_g_param_record;

typedef struct {
    int queued, accepted, applied;
    int64_t k_requested, k_sent, k_acked, k_apply;
    uint32_t instant;
    uint8_t map[10];
    uint64_t generation_before, generation_after;
} pl_g_hopmap_record;

typedef struct {
    uint64_t job;
    int state;
    unsigned code, action;
    int64_t gate, first_dac, observed_ns;
} pl_g_tx_record;

typedef struct {
    sle_radio_pl_io r;
    sle_ll_g g;
    radio_cal cal;
    sle_peer_clock_t peer_clock;
    int peer_tracking, peer_pending;
    sle_link_t *peer_link;
    int64_t peer_bound; /* half event period minus the window half-width, samples */
    uint64_t cal_refreshes, cal_drifts;
    sle_pl_io_retained_word access_results[4];
    unsigned access_result_count;
    pl_g_tx_record access_tx;
    int access_tx_valid;
    int64_t cal_refresh_last, cal_self_min, cal_self_max;
    FILE *log;
    unsigned seq;
    int64_t rx_min, deadline_ns;
    int err;
    unsigned cal_heals;
    uint8_t marker[16];
    sle_g_ssap ssap;
    pl_g_event *n_events, *active;
    sle_pl_io_store store;
    pl_g_event decoded;
    sle_link_t *n_link;
    unsigned n_started, n_delivered, prepare_late, reverse_offered;
    uint8_t reverse_payload;
    unsigned no_reply, bodyfail, mismatch, duplicate, other;
    int quiet, deferred_errno;
    const char *deferred_error;
    struct slio_reject deferred_reject;
    uint64_t deferred_event, deferred_command;
    int64_t accepted_ns, recall_start_ns, recall_end_ns, connection_ns, period_ns;
    int recall_applied;
    sle_g_ssap_write_record *writes;
    uint32_t ll_tx, ll_retx, ll_ack, ll_dup, ll_miss, ll_deliver, ll_badbody;
    unsigned ll_tail, ll_queued, link_ups;
    uint32_t ll_ctrl_rx, ll_ctrl_queued, ll_ctrl_fresh, ll_ctrl_ack, ll_ctrl_failed;
    unsigned ll_ctrl_tail;
    sle_ll_request_record requests[LL_REQUEST_MAX];
    unsigned requests_issued;
    uint32_t requests_answered, requests_rejected, requests_unknown, requests_timeout;
    int64_t link_up_k, connection_end_ns, clock_mono_ns, clock_real_ns;
    int sustained_ok;
    uint64_t connection_generation;
    pl_g_param_record param;
    pl_g_hopmap_record hopmap;
} pl_g_app;

extern sle_g_aux_probe pl_g_probe;
extern volatile sig_atomic_t pl_g_interrupted;
void pl_g_record(pl_g_app *, const char *, const char *, ...);
int pl_g_retained_startup(pl_g_app *);
void pl_g_retained_access_flush(pl_g_app *);
void pl_g_peer_summary(pl_g_app *);
void pl_g_bounded_records(pl_g_app *, int, const char *);
void pl_g_sustained_records(pl_g_app *, int);



void pl_g_ssap_log(void *, const char *, const char *, ...);


int pl_g_svc_live(void *);
void pl_g_fail(pl_g_app *, const char *, int);
int pl_g_tx_settle(pl_g_app *);
int pl_g_hopmap_select(const sle_link_t *, uint8_t[10], uint32_t *);
void pl_g_install_services(pl_g_app *);
int64_t pl_g_port_now(void *);
int64_t pl_g_port_tx_head(void *);
int pl_g_port_mute(void *);
void pl_g_port_set_mute(void *, int);
int pl_g_port_depth(void *);
uint32_t pl_g_port_caps(void *);
int pl_g_svc_interrupted(void *);
void pl_g_svc_pause(void *);
int64_t pl_g_svc_mono(void *);
int pl_g_ensure_rx(pl_g_app *, int, int, int, uint32_t, uint32_t);
int pl_g_send_frame(pl_g_app *, int64_t, int, unsigned, unsigned, const uint8_t *, size_t);
int pl_g_svc_issue(void *, sle_ll_g_command *, int64_t);
int pl_g_svc_tune(void *, int, int);
int pl_g_poll_tx(pl_g_app *);
int pl_g_svc_read(void *, unsigned, sle_radio_rx *, int);
void pl_g_log_frame(pl_g_app *, const char *, const sle_found_frame_t *);
void pl_g_svc_frame_record(void *, unsigned, const sle_radio_rx *, int64_t);
int pl_g_svc_observe_cal(void *, int64_t, int64_t);
int pl_g_retained_access_observation(const pl_g_app *);
void pl_g_tx_terminal_log(pl_g_app *, const pl_g_tx_record *, int);





int pl_g_svc_calibrate(void *);
int pl_g_svc_cal_fresh(void *, int64_t, int64_t);
void pl_g_peer_observe(pl_g_app *, int64_t, int64_t);
int pl_g_cal_refresh(pl_g_app *, int64_t, int64_t);
int64_t pl_g_svc_access_lead(void *);
int64_t pl_g_svc_response_lead(void *, int);
int pl_g_svc_tx_index(void *, int64_t, int64_t, int64_t *);
void pl_g_svc_access_slack(void *,
                           const sle_access_plan_t *,
                           const char *,
                           int64_t,
                           int64_t,
                           int64_t);
void pl_g_svc_access_flush(void *);
int pl_g_svc_stop(void *);
pl_g_event *pl_g_event_begin(pl_g_app *, const sle_link_tx_t *);
int pl_g_param_generation(pl_g_app *, const sle_link_t *, const sle_link_tx_t *);
int pl_g_retained_cal_guard(pl_g_app *, int64_t, int64_t, int64_t);
int pl_g_svc_pl_event(void *,
                      const sle_link_t *,
                      const sle_link_tx_t *,
                      sle_ll_g_event_result *);
const pl_g_event *pl_g_event_at(const pl_g_app *, unsigned);
void pl_g_request_snapshot(pl_g_app *, const sle_link_t *);
void pl_g_param_snapshot(pl_g_app *, const sle_link_t *);
void pl_g_hopmap_snapshot(pl_g_app *, const sle_link_t *);
void pl_g_before_trace(pl_g_app *, const char *);
void pl_g_bind_services(pl_g_app *, const sle_ll_upper_ops *);
void pl_g_retained_record(pl_g_app *, const char *, const sle_pl_io_retained_word *);
const char *pl_g_retained_result_name(unsigned);
void pl_g_retained_cal_record(pl_g_app *, const pl_g_event *);
int sle_pl_gateway_main(int argc, char **argv, int lmac_available, const sle_ll_g_calls *calls);
#endif
