/* SPDX-License-Identifier: AGPL-3.0-only */
/* Link-layer control responders: one {opcode, role, length, handler} table;
 * no generic FSM. map/param/disc remain in sle_link, encryption and pairing
 * remain in their existing adapters, before sle_link_on_rx().
 *
 * GB/T 46803.2 6.3.2: opcode u16 LE, body length u8, then body.
 * Controller identity is initialized in one place by sle_ll_proc_init():
 * spec version 1, company 0xFFFF (no assigned company identifier), subversion
 * 1. The bitmap is built from implemented capability flags in init: bit 0
 * requires the engine's crypto runtime; bit 1 is data length, bit 33 minimum
 * usable channels, bit 36 power control (query/no accepted change), bit 56
 * asynchronous unicast parameter update (Table 32). The live PL terminal adds
 * its supported frame types, bandwidths, pilot densities and receive MCS.
 * Requests use sle_link_ll_request(), never inference from sle_link_push().
 *
 * Unknown/unimplemented, role-disallowed and wrong-length controls receive
 * 0x000C. 0x000B/0x000F/0x001A/0x001B/0x000C/0x0003 are consumed and recorded.
 * Legacy map/param/disc admission remains in sle_link. Malformed 0x0013
 * lengths receive 0x000C here; valid-length maps still return NOT_MINE.
 * 0x001E/0x003A always return NOT_MINE, preserving their malformed policy.
 * PAIRING/TERMINAL authenticate and consume security PDUs before this dispatcher and
 * project their existing startup state into crypto_window. Procedure PDUs stay
 * queued during that window (including 0x000C), so they cannot overtake a
 * security-start ACK. This adds no pairing FSM or MIC-failure policy; those
 * remain owned by the adapters. PL_IO has no crypto window (flag stays zero).
 *
 * 0x0020/0x0021 are length/role checked here, then delegated to the link
 * for schedule admission. 0x003A retains the link's instant/apply owner.
 * With the live PHY backend, a valid 0x0018 is delegated to link admission.
 * Other supported-direction PHY requests/indications get 0x0003/0x0E.
 * 0x0014 delegates to link admission, like 0x0020. Tables 51/52 and Part 1
 * Table 16 forbid min outside 2..76, bandwidth 3, frame codes 14/15 (0x0F).
 * Inferred: busy map/param transaction -> Table 22 controller busy (0x19);
 * reuse the six-group parameter lead; retain current map (profileless links
 * reconstruct its data bits from s.used), adding missing data channels in
 * physical index 0..75 order until min is met. The one
 * shared map is used for every valid requested PHY tuple; no PHY switch.
 * Tables 61-66: power response {level=0, delta=0, power=127, reduction=0}:
 * no measured dBm/min/max knowledge, no accepted change/reduction. Local
 * request uses the TX profile tuple; profileless type1/1MHz/no-pilot uses
 * 0/0/3 from Part 1 Table 16 and Part 2 Table 62, packed as 0xC0 (inferred
 * binding to the existing GFSK PHY, not a new PHY enumeration).
 * 0x0013 review: profile maps apply at the inclusive group start, >=2 data
 * channels; profile snapshot follows apply. T refuses invalid content via
 * 0x0003/0x0F (6.3.2.1, Tables 21/22, 49/50); pending map/param collisions
 * use 0x19 (controller busy, inferred as for 0x0014). Link and pending state
 * are preserved, including on CQ exhaustion (queue_error).
 * Open semantics retained: the profileless legacy model accepts off-grid instants.
 * Expired valid instants retain the existing INSTANT_PASSED stop policy.
 * Record WS63 reactions to a nonstandard G 0x0021, silent 0x15 disconnect
 *   when the instant has passed, and host auto-accepting 0x0020 as profile
 *   parameters/test expectations, not as standard semantics.
 */
#ifndef SLE_LL_PROC_H
#define SLE_LL_PROC_H
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint16_t rx_bytes, rx_time_us, tx_bytes, tx_time_us;
} sle_ll_length;

typedef struct {
    uint16_t opcode;    /* distinguishes request/response/indication field layouts */
    uint8_t phy, level; /* phy absent in 0x001A; level absent in 0x0019 */
    int8_t delta, tx_power;
    uint8_t reduction; /* present only in 0x001A; absent fields stored as zero */
} sle_ll_power;

/* Shared 27-byte body, GB/T 46803.2 part-G-ch6.3a.md Tables 77-80.
 * Defined here so the existing request record can snapshot peer values;
 * its wire codecs and schedule chooser are declared in sle_link.h. */
typedef struct {
    uint16_t period_min, period_max, latency_groups, timeout_10ms;
    uint8_t preferred_unit;
    uint32_t ref_slot;
    uint16_t offsets[6];
    uint8_t slice_length, slice_count;
} sle_param_req_t;

typedef struct {
    uint8_t spec_version;
    uint16_t company_id, sub_version;
    uint8_t features[10];
    sle_ll_length length;
    sle_ll_power power;
    sle_param_req_t param;
} sle_ll_proc_values;

enum sle_ll_proc_rx {
    SLE_LL_PROC_CONSUMED,
    SLE_LL_PROC_REPLY_QUEUED,
    SLE_LL_PROC_UNKNOWN_QUEUED,
    SLE_LL_PROC_NOT_MINE,
    SLE_LL_PROC_LINK_PARAM, /* internal dispatch, resolved before RX publication */
    SLE_LL_PROC_LINK_MIN_CHANNELS,
    SLE_LL_PROC_LINK_PHY
};

enum sle_ll_request_phase {
    SLE_LL_REQ_NONE,
    SLE_LL_REQ_QUEUED,
    SLE_LL_REQ_SENT,
    SLE_LL_REQ_CLOSED
};
enum sle_ll_request_outcome {
    SLE_LL_REQ_PENDING,
    SLE_LL_REQ_ANSWERED,
    SLE_LL_REQ_REJECTED,
    SLE_LL_REQ_UNKNOWN,
    SLE_LL_REQ_TIMEOUT
};
typedef struct {
    uint32_t id;
    uint16_t opcode, response_opcode;
    enum sle_ll_request_phase phase;
    enum sle_ll_request_outcome outcome;
    int64_t k_sent, k_answered, k_closed; /* -1 until the corresponding event */
    uint8_t reject_reason;
    uint8_t ft2_rx_wire;     /* optional local RX limit in the same exchange */
    uint16_t ft2_tx_wire;    /* local extended LENGTH offer, zero for ordinary procedures */
    sle_ll_proc_values peer; /* snapshot on answer, not a later exchange */
} sle_ll_request_record;

typedef struct {
    int64_t k;
    uint16_t opcode, len; /* len is received body bytes, excluding 3 B header */
    uint8_t present, declared_len;
    enum sle_ll_proc_rx action;
    sle_ll_proc_values peer;
    sle_ll_request_record request; /* present (phase != NONE) on local close */
    uint16_t rejected_opcode;      /* locally generated or received 0x0003 */
    uint8_t reject_reason;
    int queue_error; /* nonzero: no response queued; local resource failure */
} sle_ll_proc_record;

typedef struct sle_ll_proc {
    sle_ll_proc_values local, peer;
    uint8_t crypto_window; /* adapter-owned; defer procedure TX during startup */
    uint8_t request_pending;
    int64_t request_timeout_ns, request_sent_ns;
    sle_ll_request_record request; /* latest queued/sent/closed lifecycle snapshot */
    uint32_t n_requests, n_answered, n_rejected, n_req_unknown, n_timeout;
    uint8_t have_length, have_power;
    uint16_t effective_tx_bytes, effective_rx_bytes;
    uint8_t have_version, have_features, have_unknown, have_reject;
    uint16_t unknown_type, rejected_type;
    uint8_t reject_reason;
    sle_ll_proc_record last;
    uint32_t n_rx, n_queued, n_unknown, n_consumed, n_queue_failed;
    uint32_t n_fresh, n_ack; /* actual ARQ-owned requests AND responses */
} sle_ll_proc;

typedef struct {
    uint8_t data[30];
    uint8_t len;
} sle_ll_proc_reply;

void sle_ll_proc_init(sle_ll_proc *p, int crypto_enabled);
/* Pure dispatch/recording; caller copies reply to cq and records enqueue
 * success before publishing the action. role: 0 G, 1 T (sle_link_role_t). */
enum sle_ll_proc_rx sle_ll_proc_on_rx(sle_ll_proc *p,
                                      unsigned role,
                                      const uint8_t *pdu,
                                      size_t n,
                                      int64_t k,
                                      sle_ll_proc_reply *reply);
/* Pure codecs/state transitions; the link owns queueing and actual TX time. */
int sle_ll_proc_build(const sle_ll_proc *p, uint16_t opcode, sle_ll_proc_reply *r);
void sle_ll_proc_request_start(sle_ll_proc *p, uint16_t opcode);
int sle_ll_proc_request_sent(sle_ll_proc *p, uint32_t id, int64_t k, int64_t ns);
int sle_ll_proc_request_tick(sle_ll_proc *p, int64_t k, int64_t ns);
/* Schedule-dependent answers close only after link admission. */
void sle_ll_proc_request_finish(sle_ll_proc *p,
                                enum sle_ll_request_outcome outcome,
                                int64_t k,
                                uint8_t reason);
void sle_ll_proc_effective(sle_ll_proc *p);
const char *sle_ll_request_outcome_name(enum sle_ll_request_outcome outcome);
const char *sle_ll_proc_action_name(enum sle_ll_proc_rx action);
#endif
