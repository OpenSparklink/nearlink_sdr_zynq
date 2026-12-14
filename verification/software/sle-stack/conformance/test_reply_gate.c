/* SPDX-License-Identifier: AGPL-3.0-only
 * Independent reply gate API contract probes; no production field access.
 * GB/T 46803.1-2025 6.4.1.3, unicast b, printed pp. 23-24:
 * missing/control-CRC-failed reception bars this and later group events.
 * IDs below are synthetic API identities, not standard packet vectors.
 * API replay/once-only policy is the project contract, not a wire encoding.
 */
#include "sle_reply_gate.h"
#include "sle_link.h"
#include "sle_reply_timing.h"

#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>

static unsigned checks, failures;
static const char *active_case;

/* Evaluates expr once and remains active with -DNDEBUG. */
#define CHECK(expr)                                                                                \
    do {                                                                                           \
        ++checks;                                                                                  \
        if (!(expr)) {                                                                             \
            ++failures;                                                                            \
            fprintf(stderr, "FAIL %s %s:%d: %s\n", active_case, __FILE__, __LINE__, #expr);        \
        }                                                                                          \
    } while (0)

enum operation {
    BEGIN,
    RECEIVE,
    FAIL_GROUP,
    TAKE
};
struct step {
    enum operation op;
    int64_t group, event;
    int crc_ok, expected;
};
#define B(g, e, result) {BEGIN, (g), (e), 0, (result)}
#define R(g, e, crc, result) {RECEIVE, (g), (e), (crc), (result)}
#define F(g, e) {FAIL_GROUP, (g), (e), 0, 0}
#define T(g, e, result) {TAKE, (g), (e), 0, (result)}
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

static const struct step unbegun[] = {R(10, 100, 1, -1),
                                      T(10, 100, -1),
                                      B(10, 100, 0),
                                      T(10, 100, -1)};
static const struct step missing_rx[] =
    {B(10, 100, 0), T(10, 100, -1), F(10, 100), T(10, 100, -1), R(10, 100, 1, -1), T(10, 100, -1)};
/* Bad CRC is an accepted observation in an open matching context. */
static const struct step bad_crc[] = {B(10, 100, 0),
                                      R(10, 100, 0, 0),
                                      T(10, 100, -1),
                                      R(10, 100, 1, -1),
                                      T(10, 100, -1)};
static const struct step valid_fail_valid[] = {B(10, 100, 0),
                                               R(10, 100, 1, 0),
                                               F(10, 100),
                                               R(10, 100, 1, -1),
                                               T(10, 100, -1)};
static const struct step valid_bad_valid[] = {B(10, 100, 0),
                                              R(10, 100, 1, 0),
                                              R(10, 100, 0, 0),
                                              R(10, 100, 1, -1),
                                              T(10, 100, -1)};
static const struct step closed_next_event[] = {B(10, 100, 0),
                                                F(10, 100),
                                                B(10, 101, 0),
                                                R(10, 101, 1, -1),
                                                T(10, 101, -1),
                                                B(10, 102, 0),
                                                R(10, 102, 1, -1),
                                                T(10, 102, -1)};
static const struct step crc_closed_next_event[] = {B(10, 100, 0),
                                                    R(10, 100, 0, 0),
                                                    B(10, 101, 0),
                                                    R(10, 101, 1, -1),
                                                    T(10, 101, -1)};
static const struct step next_group_recovery[] = {B(10, 100, 0),
                                                  F(10, 100),
                                                  B(11, 101, 0),
                                                  T(11, 101, -1),
                                                  R(11, 101, 1, 0),
                                                  T(11, 101, 0),
                                                  T(11, 101, -1)};
static const struct step crc_next_group_recovery[] = {B(10, 100, 0),
                                                      R(10, 100, 0, 0),
                                                      B(11, 101, 0),
                                                      T(11, 101, -1),
                                                      R(11, 101, 1, 0),
                                                      T(11, 101, 0)};
static const struct step repeated_grant[] = {B(10, 100, 0),
                                             R(10, 100, 1, 0),
                                             T(10, 100, 0),
                                             T(10, 100, -1),
                                             R(10, 100, 1, 0),
                                             T(10, 100, -1)};
/* Failure to match must neither authorise nor consume a current grant. */
static const struct step wrong_context[] = {B(10, 100, 0),
                                            R(9, 100, 1, -1),
                                            R(10, 99, 1, -1),
                                            R(11, 100, 1, -1),
                                            R(10, 101, 1, -1),
                                            T(10, 100, -1),
                                            R(10, 100, 1, 0),
                                            T(9, 100, -1),
                                            T(10, 99, -1),
                                            T(11, 100, -1),
                                            T(10, 101, -1),
                                            R(9, 100, 0, -1),
                                            R(10, 99, 0, -1),
                                            R(11, 100, 0, -1),
                                            R(10, 101, 0, -1),
                                            T(10, 100, 0)};
static const struct step stale_receive_after_advance[] = {B(10, 100, 0),
                                                          R(10, 100, 1, 0),
                                                          B(11, 101, 0),
                                                          R(10, 100, 1, -1),
                                                          T(11, 101, -1),
                                                          R(11, 101, 1, 0),
                                                          R(10, 100, 0, -1),
                                                          T(11, 101, 0)};
static const struct step duplicate_begin_pending[] =
    {B(10, 100, 0), R(10, 100, 1, 0), B(10, 100, -1), B(10, 99, -1), B(9, 101, -1), T(10, 100, 0)};
static const struct step duplicate_begin_consumed[] = {B(10, 100, 0),
                                                       R(10, 100, 1, 0),
                                                       T(10, 100, 0),
                                                       B(10, 100, -1),
                                                       B(10, 99, -1),
                                                       B(9, 101, -1),
                                                       T(10, 100, -1),
                                                       R(10, 100, 1, 0),
                                                       T(10, 100, -1)};
static const struct step duplicate_begin_closed[] = {B(10, 100, 0),
                                                     R(10, 100, 1, 0),
                                                     F(10, 100),
                                                     B(10, 100, -1),
                                                     B(10, 99, -1),
                                                     B(9, 101, -1),
                                                     R(10, 100, 1, -1),
                                                     T(10, 100, -1)};
static const struct step next_event_needs_rx[] = {B(10, 100, 0),
                                                  R(10, 100, 1, 0),
                                                  B(10, 101, 0),
                                                  T(10, 101, -1),
                                                  R(10, 100, 1, -1),
                                                  R(10, 101, 1, 0),
                                                  T(10, 101, 0),
                                                  T(10, 101, -1)};
static const struct step next_event_after_grant[] = {B(10, 100, 0),
                                                     R(10, 100, 1, 0),
                                                     T(10, 100, 0),
                                                     B(10, 101, 0),
                                                     T(10, 101, -1),
                                                     R(10, 101, 1, 0),
                                                     T(10, 101, 0)};
static const struct step repeated_failure[] = {B(10, 100, 0),
                                               F(10, 100),
                                               F(10, 100),
                                               R(10, 100, 0, -1),
                                               R(10, 100, 1, -1),
                                               T(10, 100, -1),
                                               B(11, 101, 0),
                                               R(11, 101, 1, 0),
                                               T(11, 101, 0)};
/* Stay within int64_t; never increment INT64_MAX or assume ID wraparound. */
static const struct step wide_identity[] = {B(INT64_C(4294967306), INT64_C(4294967396), 0),
                                            R(10, 100, 1, -1),
                                            R(INT64_C(4294967306), INT64_C(4294967396), 1, 0),
                                            T(10, 100, -1),
                                            T(INT64_C(4294967306), INT64_C(4294967396), 0),
                                            B(INT64_MAX - 1, INT64_MAX - 1, 0),
                                            F(INT64_MAX - 1, INT64_MAX - 1),
                                            B(INT64_MAX, INT64_MAX, 0),
                                            R(INT64_MAX, INT64_MAX, 1, 0),
                                            B(INT64_MAX, INT64_MAX, -1),
                                            T(INT64_MAX, INT64_MAX, 0),
                                            T(INT64_MAX, INT64_MAX, -1)};

struct test_case {
    const char *name;
    const struct step *steps;
    size_t count;
};
#define CASE(name) {#name, name, COUNT(name)}
static const struct test_case cases[] = {CASE(unbegun),
                                         CASE(missing_rx),
                                         CASE(bad_crc),
                                         CASE(valid_fail_valid),
                                         CASE(valid_bad_valid),
                                         CASE(closed_next_event),
                                         CASE(crc_closed_next_event),
                                         CASE(next_group_recovery),
                                         CASE(crc_next_group_recovery),
                                         CASE(repeated_grant),
                                         CASE(wrong_context),
                                         CASE(stale_receive_after_advance),
                                         CASE(duplicate_begin_pending),
                                         CASE(duplicate_begin_consumed),
                                         CASE(duplicate_begin_closed),
                                         CASE(next_event_needs_rx),
                                         CASE(next_event_after_grant),
                                         CASE(repeated_failure),
                                         CASE(wide_identity)};

static void run_case(const struct test_case *tc) {
    sle_reply_gate gate;
    unsigned before = failures;
    active_case = tc->name;
    sle_reply_gate_init(&gate);
    for (size_t i = 0; i < tc->count; ++i) {
        const struct step *s = &tc->steps[i];
        int actual;
        switch (s->op) {
        case BEGIN:
            actual = sle_reply_gate_begin(&gate, s->group, s->event);
            break;
        case RECEIVE:
            actual = sle_reply_gate_receive(&gate, s->group, s->event, s->crc_ok);
            break;
        case FAIL_GROUP:
            sle_reply_gate_fail(&gate, s->group, s->event);
            continue;
        case TAKE:
            actual = sle_reply_gate_take(&gate, s->group, s->event);
            break;
        default:
            CHECK(0);
            return;
        }
        if (actual != s->expected)
            fprintf(stderr,
                    "%s step=%zu op=%d group=%" PRId64 " event=%" PRId64
                    " crc=%d expected=%d actual=%d\n",
                    tc->name,
                    i + 1,
                    (int)s->op,
                    s->group,
                    s->event,
                    s->crc_ok,
                    s->expected,
                    actual);
        CHECK(actual == s->expected);
    }
    printf("%s %s\n", failures == before ? "PASS" : "FAIL", tc->name);
}

/* Only this adversarial integration probe writes rx_hdr_ok. All event and RX
 * transitions go through production APIs; gate representation stays opaque.
 * Synthetic schedule: 12.5 ms periods, 125 us slots, 1 s supervision.
 * No captured or proprietary standard vectors are used.
 */
static void make_second(sle_link_t *link, sle_link_role_t role) {
    sle_tx_indication_t p = {.first_lid = 0x123456,
                             .second_lid = 0x123456,
                             .first_crc_init = 0x12345678,
                             .second_crc_init = 0x12345678,
                             .start_offset_us = 20000,
                             .first_pdu_max = 255,
                             .second_pdu_max = 255,
                             .first_pilot = 3,
                             .second_pilot = 3,
                             .first_feedback = 26,
                             .second_feedback = 7,
                             .event_count = 1,
                             .sched_slot = 4,
                             .group_period_slots = 100,
                             .event_period_slots = 100,
                             .timeout_10ms = 100,
                             .intra_event_gap_us = 125,
                             .inter_event_gap_us = 125,
                             .first_max_time_offset = 18,
                             .second_max_time_offset = 18,
                             .hop_map_len = 10,
                             .hop_map = {6}};
    p.first_second = role == SLE_LINK_ROLE_T;
    sle_conn_sched_t sched;
    CHECK(sle_conn_sched_init(&sched, 0, &p) == 0);
    sle_link_init(link,role,&sched,p.first_crc_init);
    CHECK(!sle_link_set_reply_profile_backend(link,&p,SLE_REPLY_BACKEND_PL));
}
static void make_t_link(sle_link_t *link) {
    make_second(link,SLE_LINK_ROLE_T);
}
static void offer(sle_link_t *link,sle_link_tx_t *tx) {
    sle_link_tx_t plan;
    CHECK(!sle_link_event_prepare(link,0,0,&plan));
    CHECK(!sle_link_lmac_second_prepare(link,tx));
}

static sle_link_rx_t empty_rx(sle_rx_kind_t kind) {
    sle_link_rx_t rx = {0};
    rx.kind = kind;
    rx.empty = 1;
    rx.lmac_valid = kind == SLE_RX_OK || kind == SLE_RX_BODYFAIL;
    rx.ptype = SLE_PTYPE_DATA;
    return rx;
}

static void g_second_current_rx(void) {
    sle_link_t l;
    sle_link_tx_t tx;
    sle_link_rx_out_t out = {0};
    make_second(&l,SLE_LINK_ROLE_G);
    offer(&l,&tx);
    CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1 && l.n_tx == 0);
    l.rx_hdr_ok = 1; /* a forged header flag cannot replace CURRENT_RX */
    CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1 && l.n_tx == 0);
    sle_link_rx_t bad = empty_rx(SLE_RX_HDRFAIL), good = empty_rx(SLE_RX_OK);
    int64_t last = l.last_valid_ns;
    sle_link_on_rx(&l, &bad, &out);
    sle_link_on_rx(&l, &good, &out);
    CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1 && l.n_tx == 0);
    CHECK(l.last_valid_ns == last);
    offer(&l,&tx);
    sle_link_on_rx(&l, &good, &out);
    CHECK(!sle_link_lmac_second_complete(&l,&tx,&out));
    CHECK(l.n_tx == 1);
    offer(&l,&tx);
    CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1 && l.n_tx == 1);
}

static void link_fabricated_header(void) {
    sle_link_t link;
    sle_link_tx_t tx;
    sle_link_rx_out_t out = {0};
    make_t_link(&link);
    offer(&link,&tx);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    link.rx_hdr_ok = 1; /* Reproduce the old speculative-preview bypass. */
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    CHECK(link.n_tx == 0);
}

static void link_bad_crc_then_valid(void) {
    sle_link_t link;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_link_rx_t bad = empty_rx(SLE_RX_HDRFAIL);
    sle_link_rx_t good = empty_rx(SLE_RX_OK);
    make_t_link(&link);
    offer(&link,&tx);
    offer(&link,&tx);
    sle_time_ns_t before = link.last_valid_ns;
    CHECK(tx.ev.t_ns > before); /* Makes the supervision assertion sensitive. */
    sle_link_on_rx(&link, &bad, &out);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    sle_link_on_rx(&link, &good, &out);
    CHECK(!out.deliver);
    CHECK(link.last_valid_ns == before);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    CHECK(link.n_tx == 0);
}

static void link_next_group_recovery(void) {
    sle_link_t link;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_link_rx_t bad = empty_rx(SLE_RX_HDRFAIL);
    sle_link_rx_t good = empty_rx(SLE_RX_OK);
    make_t_link(&link);
    offer(&link,&tx);
    int64_t old_k = tx.k;
    sle_link_on_rx(&link, &bad, &out);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    offer(&link,&tx);
    CHECK(tx.k > old_k);
    sle_time_ns_t expected_valid = tx.ev.t_ns;
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    sle_link_on_rx(&link, &good, &out);
    CHECK(link.last_valid_ns == expected_valid);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == 0);
    CHECK(tx.k > old_k);
    CHECK(link.n_tx == 1);
}

static void link_one_reply_only(void) {
    sle_link_t link;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_link_rx_t good = empty_rx(SLE_RX_OK);
    make_t_link(&link);
    offer(&link,&tx);
    sle_link_on_rx(&link, &good, &out);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == 0);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    sle_link_on_rx(&link, &good, &out);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    CHECK(link.n_tx == 1);
}

static void link_bodyfail_header_valid(void) {
    static const uint8_t payload[] = {0xa6, 0x39, 0xc1};
    sle_link_t link;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_link_rx_t rx = empty_rx(SLE_RX_BODYFAIL);
    rx.empty = 0;
    rx.data = payload;
    rx.len = sizeof(payload);
    make_t_link(&link);
    offer(&link,&tx);
    offer(&link,&tx);
    sle_time_ns_t expected_valid = tx.ev.t_ns;
    sle_link_on_rx(&link, &rx, &out);
    CHECK(out.badbody == 1);
    CHECK(out.deliver == 0);
    CHECK(out.data == NULL && out.len == 0);
    CHECK(link.n_deliver == 0 && link.n_badbody == 1);
    CHECK(link.last_valid_ns == expected_valid);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == 0);
    CHECK(tx.nesn == 0); /* Bad body must not acknowledge new payload. */
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    CHECK(link.n_tx == 1);
}

static void link_missing_then_valid(void) {
    sle_link_t link;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_link_rx_t missing = empty_rx(SLE_RX_NONE);
    sle_link_rx_t good = empty_rx(SLE_RX_OK);
    make_t_link(&link);
    offer(&link,&tx);
    sle_link_on_rx(&link, &missing, &out);
    sle_link_on_rx(&link, &good, &out);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    CHECK(link.n_tx == 0);
}

static void link_valid_fail_valid(void) {
    sle_link_t link;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_link_rx_t good = empty_rx(SLE_RX_OK);
    sle_link_rx_t bad = empty_rx(SLE_RX_HDRFAIL);
    make_t_link(&link);
    offer(&link,&tx);
    sle_link_on_rx(&link, &good, &out);
    sle_link_on_rx(&link, &bad, &out);
    sle_link_on_rx(&link, &good, &out);
    CHECK(sle_link_lmac_second_complete(&link,&tx,&out) == -1);
    CHECK(link.n_tx == 0);
}

struct link_case {
    const char *name;
    void (*run)(void);
};
#define LINK_CASE(name) {#name, name}
static const struct link_case link_cases[] = {LINK_CASE(g_second_current_rx),
                                              LINK_CASE(link_fabricated_header),
                                              LINK_CASE(link_bad_crc_then_valid),
                                              LINK_CASE(link_next_group_recovery),
                                              LINK_CASE(link_one_reply_only),
                                              LINK_CASE(link_bodyfail_header_valid),
                                              LINK_CASE(link_missing_then_valid),
                                              LINK_CASE(link_valid_fail_valid)};

/* Expected values are literals worked out separately from production code.
 * Example: air+gap=200, slot=100 => two slots; 1000+200=1200;
 * calibration +80 and waveform sync +20 => start 1100; head 1000 => 100.
 */
struct timing_case {
    const char *name;
    sle_reply_timing_in in;
    int rc;
    sle_reply_timing_out expected;
};
static const struct timing_case timing_cases[] = {
    {"timing_exact_positive_offset",
     {1000, 150, 50, 100, 80, 20, 1000},
     SLE_REPLY_TIMING_OK,
     {1200, 1100, 100}},
    {"timing_nonexact", {1000, 151, 50, 100, 80, 20, 1000}, SLE_REPLY_TIMING_OK, {1300, 1200, 200}},
    {"timing_just_below_boundary",
     {1000, 149, 50, 100, 80, 20, 1000},
     SLE_REPLY_TIMING_OK,
     {1200, 1100, 100}},
    {"timing_negative_offset",
     {1000, 150, 50, 100, -80, 20, 1000},
     SLE_REPLY_TIMING_OK,
     {1200, 1260, 260}},
    {"timing_relative_slot_origin",
     {1037, 150, 50, 100, 0, 20, 1000},
     SLE_REPLY_TIMING_OK,
     {1237, 1217, 217}},
    {"timing_one_sample_margin",
     {1000, 150, 50, 100, 80, 20, 1099},
     SLE_REPLY_TIMING_OK,
     {1200, 1100, 1}},
    {"timing_zero_margin_late",
     {1000, 150, 50, 100, 80, 20, 1100},
     SLE_REPLY_TIMING_LATE,
     {1200, 1100, 0}},
    /* A later slot could fit; the API must retain the first slot and be late. */
    {"timing_no_later_slot_escape",
     {1000, 150, 50, 100, 80, 20, 1101},
     SLE_REPLY_TIMING_LATE,
     {1200, 1100, -1}},
    {"timing_negative_tx_start", {0, 1, 0, 1, 3, 0, 0}, SLE_REPLY_TIMING_LATE, {1, -2, -2}},
    {"timing_max_representable",
     {0, INT64_MAX, 0, 1, 0, 0, INT64_MAX - 1},
     SLE_REPLY_TIMING_OK,
     {INT64_MAX, INT64_MAX, 1}},
    {"timing_invalid_slot_zero",
     {1000, 150, 50, 0, 80, 20, 1000},
     SLE_REPLY_TIMING_RANGE,
     {0, 0, 0}},
    {"timing_invalid_slot_negative",
     {1000, 150, 50, -1, 80, 20, 1000},
     SLE_REPLY_TIMING_RANGE,
     {0, 0, 0}},
    {"timing_invalid_air", {1000, 0, 50, 100, 80, 20, 1000}, SLE_REPLY_TIMING_RANGE, {0, 0, 0}},
    {"timing_invalid_gap", {1000, 150, -1, 100, 80, 20, 1000}, SLE_REPLY_TIMING_RANGE, {0, 0, 0}},
    {"timing_invalid_rx_sync", {-1, 150, 50, 100, 80, 20, 1000}, SLE_REPLY_TIMING_RANGE, {0, 0, 0}},
    {"timing_invalid_wave_sync",
     {1000, 150, 50, 100, 80, -1, 1000},
     SLE_REPLY_TIMING_RANGE,
     {0, 0, 0}},
    {"timing_invalid_tx_head", {1000, 150, 50, 100, 80, 20, -1}, SLE_REPLY_TIMING_RANGE, {0, 0, 0}},
    {"timing_overflow_air_gap", {0, INT64_MAX, 1, 1, 0, 0, 0}, SLE_REPLY_TIMING_RANGE, {0, 0, 0}},
    {"timing_overflow_rounding", {0, INT64_MAX, 0, 2, 0, 0, 0}, SLE_REPLY_TIMING_RANGE, {0, 0, 0}},
    {"timing_overflow_rx_target", {INT64_MAX, 1, 0, 1, 0, 0, 0}, SLE_REPLY_TIMING_RANGE, {0, 0, 0}},
    {"timing_overflow_calibration",
     {0, 1, 0, 1, -INT64_MAX, 0, 0},
     SLE_REPLY_TIMING_RANGE,
     {0, 0, 0}},
    {"timing_overflow_min_calibration",
     {0, 1, 0, 1, INT64_MIN, 0, 0},
     SLE_REPLY_TIMING_RANGE,
     {0, 0, 0}},
    {"timing_underflow_wave_sync",
     {0, 1, 0, 1, INT64_MAX, INT64_MAX, 0},
     SLE_REPLY_TIMING_RANGE,
     {0, 0, 0}},
    {"timing_underflow_margin",
     {0, 1, 0, 1, INT64_MAX, 0, INT64_MAX},
     SLE_REPLY_TIMING_RANGE,
     {0, 0, 0}}};

static void run_timing_case(const struct timing_case *tc) {
    sle_reply_timing_out out = {0};
    unsigned before = failures;
    active_case = tc->name;
    int rc = sle_reply_first_slot(&tc->in, &out);
    CHECK(rc == tc->rc);
    /* RANGE promises no usable result, not any particular partial output. */
    if (tc->rc != SLE_REPLY_TIMING_RANGE) {
        CHECK(out.rx_target == tc->expected.rx_target);
        CHECK(out.tx_start == tc->expected.tx_start);
        CHECK(out.queue_margin == tc->expected.queue_margin);
    }
    if (before != failures)
        fprintf(stderr,
                "%s rc=%d expected_rc=%d target=%" PRId64 " start=%" PRId64 " margin=%" PRId64 "\n",
                tc->name,
                rc,
                tc->rc,
                out.rx_target,
                out.tx_start,
                out.queue_margin);
    printf("%s %s\n", failures == before ? "PASS" : "FAIL", tc->name);
}

static void pl_current_rx_authorization(void) {
    static sle_link_t l, other;
    sle_link_tx_t tx, bad;
    sle_link_rx_out_t out;
    make_t_link(&l);
    l.reply_backend = SLE_REPLY_BACKEND_PL;
    other.reply_backend = SLE_REPLY_BACKEND_PL;
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 1);
    CHECK(!sle_link_lmac_second_prepare(&l,&tx));
    CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1);
    sle_link_rx_t rx = empty_rx(SLE_RX_OK);
    sle_link_on_rx(&l, &rx, &out);
    CHECK(tx.empty && tx.source == SLE_TX_CURRENT_RX);
    CHECK(l.n_tx == 0);
    int64_t target = tx.ev.t_ns + 240000;
    CHECK(sle_link_tx_authorize(&other, &tx, 0, target, target + 76000) == -1);
    bad = tx;
    bad.source = SLE_TX_EVENT_TIMER;
    CHECK(sle_link_tx_authorize(&l, &bad, 0, target, target + 76000) == -1);
    bad = tx;
    bad.k++;
    CHECK(sle_link_tx_authorize(&l, &bad, 0, target, target + 76000) == -1);
    CHECK(sle_link_tx_authorize(&l, &tx, target + 1, target, target + 76000) == -1);
    CHECK(sle_link_tx_authorize(&l, &tx, 0, target, target + 75000) == -1);
    CHECK(sle_link_tx_authorize(&l, &tx, 0, target, target + 76000) == 0);
    CHECK(sle_link_tx_complete(&l, &tx) == 0 && l.n_tx == 1 && !l.cur_sent);
    CHECK(sle_link_tx_complete(&l, &tx) == -1);
    offer(&l,&tx);
    sle_link_on_rx(&l, &rx, &out);
    sle_link_event_cancel(&l);
    CHECK(sle_link_tx_authorize(&l, &tx, 0, tx.ev.t_ns + 240000, tx.ev.t_ns + 316000) == -1);
}

int main(void) {
    pl_current_rx_authorization();
    for (size_t i = 0; i < COUNT(cases); ++i)
        run_case(&cases[i]);
    for (size_t i = 0; i < COUNT(link_cases); ++i) {
        unsigned before = failures;
        active_case = link_cases[i].name;
        link_cases[i].run();
        printf("%s %s\n", failures == before ? "PASS" : "FAIL", active_case);
    }
    for (size_t i = 0; i < COUNT(timing_cases); ++i)
        run_timing_case(&timing_cases[i]);
    printf("reply_gate: %zu gate cases, %zu link cases, %zu timing cases, "
           "%u checks, %u failures\n",
           COUNT(cases),
           COUNT(link_cases),
           COUNT(timing_cases),
           checks,
           failures);
    return failures ? 1 : 0;
}
