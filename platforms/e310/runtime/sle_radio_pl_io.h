/* SPDX-License-Identifier: AGPL-3.0-only */
/* PL_IO/TIMED_REPLY PL radio backend for the user-space LL: broadcast (A1) and connect (A2).
 * The PL modulates and demodulates; CPU0 passes frame bodies, never IQ.
 * Sample indices are the absolute prepack pair count (4 MSps), which stays
 * monotonic across STOP/START2; a frame's index is base + sync_sample and a
 * TX gate is index - base, both on the same RX pair timebase.
 * One RX link context at a time (START2): A1 broadcast or A2 for one LID.
 * Empty A2 is header-only per D-A2-CRC (inferred): 64 bits, no body CRC. */
#ifndef SLE_RADIO_PL_IO_H
#define SLE_RADIO_PL_IO_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "sle_io_backend.h"
#include "sle_demod.h"
#include "sle_radio_core.h"

enum {
    SLE_PL_IO_TX_IDLE = 0,
    SLE_PL_IO_TX_PENDING = 1,
    SLE_PL_IO_TX_DONE = 2,
    SLE_PL_IO_TX_LATE = 3,
    SLE_PL_IO_TX_FAILED = 4,
    SLE_PL_IO_TX_STOPPED = 5,
    SLE_PL_IO_TX_PREPARED = 6
};
/* Fixed storage. Polling can fill it in a long run: later samples are counted in
 * sample_overflow and left out of the percentiles, and the run continues. */
#define SLE_PL_IO_FETCH_SAMPLES 262144U
/* event_end past rx_close, 100 us at 4 MSps. At close + 1 the executor's drain
 * raced expiry and a frame crossing the close reported EVENT_EXPIRED. The frame
 * itself finishes independently, the formatter waits for its real drain. */
#define SLE_PL_IO_RETAINED_END_MARGIN 400
typedef struct {
    uint64_t ns[SLE_PL_IO_FETCH_SAMPLES];
    unsigned count;
} sle_pl_io_fetch_cost;
/* Ready poll: 1 ms bound for phase-boundary drains (not a service bound). */
#define SLE_PL_IO_RETAINED_IDLE_US 1000L
/* RETAINED self/peer mapping of one kind 3 observation (PHY observation profile). */
enum {
    SLE_PL_IO_RETAINED_MAP_NONE,
    SLE_PL_IO_RETAINED_MAP_PEER,
    SLE_PL_IO_RETAINED_MAP_SELF
};
/* Own-TX evidence: none, EVENT RESULT DAC take (bit 2), legacy WAIT first. */
enum {
    SLE_PL_IO_RETAINED_BASIS_NONE,
    SLE_PL_IO_RETAINED_BASIS_TAKE,
    SLE_PL_IO_RETAINED_BASIS_LEGACY
};
/* RESULT words of one record for post-run export; no payload bytes.
 * EVENT: s = accepted/prepared/first/last, ref = selected_tx_ref.id,
 * slack = prepare_slack_samples. RX: s = header/body anchor, ref =
 * rx_frame_ref.id, slack = mapping delta (INT64_MIN when not mapped). */
typedef struct {
    uint64_t session, epoch, event_id, result_id, ref, s[4];
    uint64_t link_sequence, acked_id, tx_counter, rx_counter;
    uint8_t link_bits, peer_ack, mic;
    uint32_t profile_gen, ref_gen;
    int64_t slack;
    uint32_t valid, reason, length, producer;
    uint16_t status, kind;
    uint8_t present, crc, map, basis;
} sle_pl_io_retained_word;
typedef struct {
    sle_pl_io_retained_word event, rx[2], fault;
} sle_pl_io_retained_words;
/* Start-up recovery of a retained RETAINED binding (recovery-only reopen). */
typedef struct {
    int retained, end;
    uint64_t session, epoch, command;
    uint32_t profile_gen;
    unsigned results, frames, events, rx, commands, faults, unknown;
    const char *reason;
} sle_pl_io_retained_recovery;
typedef struct {
    uint64_t empty, fetch_error, ack_identity, release_identity, reclaim_error;
    uint64_t unexpected_self, rx_failed, filtered, stop_discarded, observations;
    uint64_t sample_overflow, submit_late, scan_failed, event_expired, fetch_busy;
    uint64_t scan_count, scan_gap_min, scan_gap_max, scan_last_close;
    uint64_t scan_current_open, scan_current_close;
    /* One-delivery and fail-closed accounting (lifecycle). */
    uint64_t fetch_calls, fetch_repeats, deliveries, driver_unknown, undelivered;
    uint64_t self_take, self_legacy, poll_ready, poll_error, trace_overflow;
    /* Explicit finite HIL audit of the first connected peer observation. */
    unsigned audit_requested, audit_done;
    sle_pl_io_retained_word audit_observation;
    sle_pl_io_fetch_cost empty_cost, frame_cost;
    const char *fatal, *closing;
    int closing_error, idle_ready, recovering;
    uint64_t empty_since, done_session, done_epoch, done_ids[8];
    uint32_t done_profile;
    unsigned done_next;
    int stage, event_acked, queued, head, reported, event_valid, no_delivery;
    struct slio_result event; /* acknowledged EVENT terminal of the current event */
    sle_pl_io_retained_words words;
    const radio_cal *cal; /* the node's calibration, for the export mapping */
    uint64_t started_ns;
    struct slio_result result;
    struct {
        struct slio_frame f;
        uint8_t payload[2048];
    } object;
    sle_found_frame_t frames[2];
    /* A1 window override: callers know the access schedule. Zero selects a
     * short post-sync marker window. Scan bounds are reset on START2. */
    int64_t a1_open, a1_close, scan_open, scan_close;
    int scan_repeat;
} sle_pl_io_retained;
typedef struct {
    struct sle_io_backend io_backend; /* selected=0: unchanged legacy LOAD */
    sle_pl_io_retained retained;
    void (*trace_result)(void *, const char *, const sle_pl_io_retained_word *);
    void (*trace_stop)(void *, const struct slio_stop *);
    void *retained_trace_ctx;
    int fd, rx_lo_fd, tx_lo_fd, running;
    unsigned seed, link;         /* link: 0 = broadcast, else PL_IO_PHY_LINK_* */
    uint32_t phy_seed, phy_link; /* configured RX controls, including ACCESS_16M */
    uint32_t lid, crc_init;
    uint64_t epoch, base;
    int64_t logical_bias; /* ADC sample epoch minus continuous scheduler epoch, in 4 MHz ticks */
    uint8_t connection_bw, connection_format, ft2_pilot4, rate_cal_pending;
    uint8_t fixed_16m;
    char access_rx_bw[96], access_tx_bw[96];
    bool restore_pincontrol[2]; /* G access temporarily overrides enabled RX/TX selectors */
    /* The first high-rate EVENT with a hardware DAC take and the first
     * hardware RX sync are reported after STOP, with their own event IDs. */
    struct {
        uint64_t submitted_event, rx_open, rx_close, event_id, tx_target, dac, last_dac;
        uint64_t sync_event, header_anchor, body_anchor;
        uint32_t event_valid, sync_valid;
    } rate_trace;
    int rx_mhz, tx_mhz;
    int recall_fd, tx_recall_fd, slot_mhz[8], nslots, restore_lo;
    /* AD9361 save/load text for each calibrated AUX synthesizer profile. */
    struct {
        uint8_t text[66], len;
    } fast_profiles[2][76];
    int dynamic_aux, replace_slot, tx_slot_mhz[8];
    long long initial_rx_hz, initial_tx_hz;
    unsigned requests_fired, markers_fired;
    uint8_t ordinary_regs[24];
    /* Recall restore only, CLOCK_MONOTONIC ns: entry; RX/TX away; RX/TX home;
     * recall attr; RX/TX frequency; TX recall attr; ordinary_regs; end.
     * Early returns leave a partial count; ordinary restore preserves it. */
    uint64_t recall_ns[11];
    unsigned recall_count;
    /* Last TX job. first is the requested gate (absolute); actual is the
     * first DAC sample reported by a terminal status. */
    uint64_t job;
    uint64_t tx_event, tx_generation, tx_epoch; /* software binding, not UAPI */
    uint64_t event_end, event_deadline_ns;
    unsigned event_tail;
    int event_tail_valid;
    int64_t submit_slack; /* software: submit_by - NOW immediately before SUBMIT */
    int tx_state;
    int64_t tx_first, tx_actual;
    uint32_t tx_code;
    unsigned stale, foreign, reads;
    int64_t control_first_sample, control_last_sample;
    uint32_t control_first, control_last; /* successful observation sequence bounds */
    uint64_t rp_job;                      /* loaded conditional reply, 0 = none */
} sle_radio_pl_io;

/* Projection helpers shared by the collector and the RTL record verifier. */
void sle_pl_retained_word(sle_pl_io_retained_word *w, const struct slio_result *result);
int sle_pl_retained_frame(const sle_radio_pl_io *r, sle_found_frame_t *out);
int sle_pl_lmac_header(const sle_radio_pl_io *r, sle_found_frame_t *out);
typedef void (*sle_pl_lmac_mirror)(unsigned long long,
                                   bool,
                                   bool,
                                   bool,
                                   bool,
                                   unsigned long long,
                                   unsigned char,
                                   signed char *,
                                   bool *,
                                   bool *,
                                   unsigned long long *,
                                   bool *);
int sle_pl_lmac_result(sle_radio_pl_io *r, sle_pl_lmac_mirror mirror);

/* In-connection self observation: requires valid calibration, accepts error
 * <= RADIO_OFFSET_TOL (8 samples / 2 us), and updates only last_sample.
 * Offset is never adapted in-connection; drift returns RADIO_OFFSET_JUMP,
 * invalid calibration RADIO_NO_CAL, invalid arguments RADIO_RANGE. All failures
 * leave c untouched. */
int radio_cal_refresh(radio_cal *c, int64_t tx_sync, int64_t rx_sync);
int sle_radio_pl_io_open(sle_radio_pl_io *r);
/* STOP, then START2 in broadcast context on seed (lid 0xffffff, CRC 0x555555). */
int sle_radio_pl_io_start(sle_radio_pl_io *r, unsigned seed);
/* STOP, then START2 in connect context: lid, negotiated crc_init, CRC24/32. */
int sle_radio_pl_io_start_a2(sle_radio_pl_io *r,
                             unsigned seed,
                             uint32_t lid,
                             uint32_t crc_init,
                             int crc32);
int sle_radio_pl_io_now(sle_radio_pl_io *r, int64_t *sample);
int sle_radio_pl_io_tune(sle_radio_pl_io *r, int tx, int mhz);
/* Exclusive disposable boot, both LOs in ordinary mode. Slot 0 = primary.
 * Always finish after STOP, including a partially failed preparation. */
int sle_radio_pl_io_preload(sle_radio_pl_io *r, const int *aux_mhz, unsigned n);
int sle_radio_pl_io_restore_lo(sle_radio_pl_io *r);
int sle_radio_pl_io_end_recall(sle_radio_pl_io *r);
int sle_radio_pl_io_check_slot(int tx, int slot);
unsigned sle_radio_pl_io_reg(unsigned addr); /* read-only; >0xff on failure */
/* One gated A1 frame at absolute sample first. FIRE is issued exactly once;
 * any return after FIRE leaves tx_state PENDING (may have run). */
int sle_radio_pl_io_tx(sle_radio_pl_io *r,
                       int64_t first,
                       unsigned seed,
                       unsigned btype,
                       unsigned ptype,
                       const uint8_t *payload,
                       size_t n);
/* One gated A2 frame in the current connect context. info holds A2 control
 * bits 0..6 (type, empty, SN, NESN, flow, mgmt); empty must equal n==0. */
/* Explicit load/fire: LOAD and FIRE are separate, using existing ioctls. The
 * caller rechecks its live event authorization and remaining budget between
 * stages. STOP invalidates the binding. No complete DAC-edge authorization.
 * first is absolute DAC time; direction LID/CRC are explicit. */

/* EVENT takes the complete current-event schedule in one call. LOAD installs
 * the FRAME; SUBMIT carries all timing and one-shot PS witnesses. */
#define SLE_PL_IO_EVENT_GUARD 6000U
/* A1: G answers 2.5 ms after the advertisement, so the 1.5 ms event guard leaves
 * no room. Same 500 us final guard as legacy FIRE. */
#define SLE_PL_IO_EVENT_A1_GUARD 2000U
int sle_radio_pl_io_event_submit(sle_radio_pl_io *r,
                                 const struct slio_event *event,
                                 const struct slio_event_metadata *metadata,
                                 uint32_t lid,
                                 uint32_t crc,
                                 unsigned seed,
                                 unsigned info,
                                 const uint8_t *payload,
                                 size_t n);
/* 0 pending, 1 terminal (cached, consumed once), negative fatal. RX must be
 * drained between calls. event_end + 300 us bounds normal terminal waiting. */
int sle_radio_pl_io_event_poll(sle_radio_pl_io *r);
/* RETAINED only: configure RX_ONLY scanning. close=INT64_MAX repeats short windows;
 * finite bounds describe the expected auxiliary sync, not a TX permission. */
int sle_radio_pl_io_retained_finish(sle_radio_pl_io *r);
int sle_radio_pl_io_retained_scan(sle_radio_pl_io *r, int64_t open, int64_t close);
/* Connected EVENT interval, with the unchanged node TTL and freshness rule.
 * Reject overflow before forming metadata or issuing CONTEXT/LOAD. */
int sle_pl_io_retained_cal_interval(const radio_cal *cal,
                                    int64_t now,
                                    int64_t origin,
                                    int64_t end,
                                    int64_t ttl);
/* Self observation of the current event by own-TX evidence: the EVENT
 * RESULT's DAC take first sample when valid, else the legacy WAIT first
 * sample (basis reported in the export), with the unchanged RADIO arithmetic. */
int sle_radio_pl_io_retained_self(const sle_radio_pl_io *r, const radio_cal *cal, int64_t stamp);
void sle_radio_pl_io_retained_report(sle_radio_pl_io *r);
/* RETAINED: wait at most timeout_us for the fd while an EVENT or recovery is
 * active. Deliverable frames or an in-progress RESULT return immediately.
 * Otherwise sleep for timeout_us. POLLERR/POLLHUP start fail-closed disposal.
 * Returns revents, 0 on timeout or interruption, negative on a poll failure. */
int sle_radio_pl_io_retained_idle(sle_radio_pl_io *r, long timeout_us);
/* Call right after open with io_backend set. A retained binding (nonzero
 * CAPS.profile_id) is disposed of on the recovery-only fd, ended and the
 * node reopened ordinary; nothing is delivered, submitted or transmitted.
 * 0: ordinary fd (rec->retained says whether recovery ran). */
int sle_radio_pl_io_retained_recover(sle_radio_pl_io *r, sle_pl_io_retained_recovery *rec);

/* Conditional reply executor (PL), current connect context. LOAD takes the
 * same A2 control bits as tx_a2; its NESN must equal the armed E bit, the PL
 * sends E^1 only after a new, body-OK first-sender frame (D-REPLY-EMPTY). */
/* Explicit TX direction, still restricted to the current equal-LID/CRC profile. */
/* Mode S only: the reply's RX-timeline sync lands on the first slot grid
 * point after the locked peer frame + ifs; comp maps it to the DAC gate.
 * Window bounds are absolute sample indices of the peer sync. peer_nesn is
 * the required peer NESN; a mismatching peer leaves the reply silent. */
typedef struct {
    int terminal, flipped;
    unsigned phase, result, exec, peer_info, tail;
    int64_t anchor, first; /* absolute; -1 when not reported */
    /* Absolute sample of the record the PL published for the tracked peer
     * frame (TIMED_REPLY.3 identity); -1 when not reported. anchor stays the timing
     * reference; associate received records only by body_anchor. */
    int64_t body_anchor;
    uint32_t counts[8];
    int admitted_record; /* capability: publisher selects this job's admitted lanes */
} sle_radio_pl_io_reply_st;
int sle_radio_pl_io_reply_status(sle_radio_pl_io *r, sle_radio_pl_io_reply_st *s);
#define SLE_PL_IO_REPLY_PLAYED 0U
#define SLE_PL_IO_REPLY_LATE 9U
#define SLE_PL_IO_REPLY_SILENT 32U /* + executor result (3 mismatch, 4 expired, ...) */
/* Non-blocking: updates tx_state. LATE means the PL refused a past gate and
 * sent nothing. Returns <0 on ioctl error or a quarantined/foreign result. */
int sle_radio_pl_io_tx_poll(sle_radio_pl_io *r);
int sle_radio_pl_io_stop(sle_radio_pl_io *r);
void sle_radio_pl_io_close(sle_radio_pl_io *r);
/* PL A1 frame length in DAC samples (matches the RTL frame source). */
int64_t sle_radio_pl_io_tx_samples(size_t n);
/* Empty A2 is 64 bits (312 samples). */
int64_t sle_radio_pl_io_tx_samples_a2(size_t n, int crc32);
#endif
