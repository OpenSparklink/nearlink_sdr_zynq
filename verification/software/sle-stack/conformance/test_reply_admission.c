/* SPDX-License-Identifier: AGPL-3.0-only
 * Finite software-profile regression, NOT a complete SLE conformance proof.
 * Contract: corrected 2026-10-04 profile: role 1, pilot 3, feedback 26/7.
 * Fixed synthetic duration vectors and literal update PDUs are independent
 * expectations: never call a production timing/codec helper as an oracle.
 * A2 empty-frame CRC remains outside this decision; A3 refusal codecs and
 * mappings are checked offline, not a proof of timed over-air transmission.
 */
#include "sle_reply_admission.h"
#include "sle_link.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

static unsigned checks, failures, cases;
static const char *active_case;

/* Evaluate once, including side effects, with or without NDEBUG. */
#define CHECK(expr)                                                                                \
    do {                                                                                           \
        ++checks;                                                                                  \
        if (!(expr)) {                                                                             \
            ++failures;                                                                            \
            fprintf(stderr, "FAIL %s %s:%d: %s\n", active_case, __FILE__, __LINE__, #expr);        \
        }                                                                                          \
    } while (0)
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

static void begin_case(const char *name) {
    active_case = name;
    ++cases;
}

static sle_tx_indication_t valid_profile(void) {
    sle_tx_indication_t p;
    memset(&p, 0, sizeof(p));
    p.start_offset_us = 1000;
    p.group_period_slots = 400;
    p.event_period_slots = 400;
    p.intra_event_gap_us = 500;
    p.event_count = 1;
    p.first_second = 1;
    p.first_pilot = p.second_pilot = 3;
    p.first_feedback = 26;
    p.second_feedback = 7;
    p.sched_slot = 4;
    p.first_lid = p.second_lid = 0x123456;
    p.first_pdu_max = p.second_pdu_max = 64;
    p.first_max_time_offset = p.second_max_time_offset = 64;
    p.first_crc_init = p.second_crc_init = 0x0055aa33;
    p.timeout_10ms = 100;
    /* RF channels 1 and 2: two usable non-broadcast channels. */
    p.hop_map[0] = 0x06;
    p.hop_map_len = 10;
    return p;
}

/* Compare named fields, not struct padding. Also catches accidental updates
 * to fields not carried by a parameter-update PDU. */
static void check_profile(const sle_tx_indication_t *a, const sle_tx_indication_t *b) {
#define FIELD(f) CHECK(a->f == b->f)
    FIELD(base_slot);
    FIELD(start_offset_us);
    FIELD(group_period_slots);
    FIELD(event_period_slots);
    FIELD(intra_event_gap_us);
    FIELD(inter_event_gap_us);
    FIELD(event_count);
    FIELD(peer_id_type);
    FIELD(sleep_clock_accuracy);
    FIELD(first_second);
    FIELD(rsv0);
    FIELD(first_frame_type);
    FIELD(second_frame_type);
    FIELD(first_crc_type);
    FIELD(second_crc_type);
    FIELD(first_feedback);
    FIELD(second_feedback);
    FIELD(sched_slot);
    FIELD(rsv1);
    FIELD(first_lid);
    FIELD(second_lid);
    FIELD(first_bw);
    FIELD(second_bw);
    FIELD(first_pilot);
    FIELD(second_pilot);
    FIELD(first_pdu_max);
    FIELD(second_pdu_max);
    FIELD(first_max_time_offset);
    FIELD(second_max_time_offset);
    FIELD(first_crc_init);
    FIELD(second_crc_init);
    FIELD(latency_groups);
    FIELD(timeout_10ms);
    FIELD(hop_map_len);
#undef FIELD
    CHECK(memcmp(a->peer_id, b->peer_id, sizeof(a->peer_id)) == 0);
    CHECK(memcmp(a->hop_map, b->hop_map, sizeof(a->hop_map)) == 0);
}

static void expect_profile(const sle_tx_indication_t *p, int expected) {
    unsigned char before[sizeof(*p)];
    int64_t offset = INT64_MAX, end = INT64_MIN;
    memcpy(before, p, sizeof(*p));
    CHECK(sle_reply_admit_backend(p, SLE_REPLY_BACKEND_PL) == expected);
    /* Even a tiny/empty actual frame must not bypass profile admission. */
    CHECK(sle_reply_frame_budget_backend(p, SLE_REPLY_BACKEND_PL, 0, 1, 0, 1, &offset, &end)
          == expected);
    if (expected != SLE_REPLY_ADMIT_OK) {
        CHECK(offset == 0);
        CHECK(end == 0);
    }
    CHECK(memcmp(before, p, sizeof(*p)) == 0);
}

static void test_profile_fields(void) {
    sle_tx_indication_t p = valid_profile();
    begin_case("baseline");
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
#define REJECT(f, v, result)                                                                       \
    do {                                                                                           \
        begin_case(#f "=" #v);                                                                     \
        p = valid_profile();                                                                       \
        p.f = (v);                                                                                 \
        expect_profile(&p, (result));                                                              \
    } while (0)
    REJECT(first_second, 255, SLE_REPLY_ADMIT_RANGE);
#define PHY(f) REJECT(f, 1, SLE_REPLY_ADMIT_PHY)
    PHY(first_frame_type);
    PHY(second_frame_type);
    PHY(first_crc_type);
    PHY(second_crc_type);
    PHY(first_bw);
    PHY(second_bw);
    REJECT(first_pilot, 1, SLE_REPLY_ADMIT_UNSUPPORTED_PILOT);
    REJECT(second_pilot, 1, SLE_REPLY_ADMIT_UNSUPPORTED_PILOT);
    REJECT(first_feedback, 1, SLE_REPLY_ADMIT_UNSUPPORTED_FEEDBACK);
    REJECT(second_feedback, 1, SLE_REPLY_ADMIT_UNSUPPORTED_FEEDBACK);
    REJECT(first_pilot, 0, SLE_REPLY_ADMIT_UNSUPPORTED_PILOT);
    REJECT(second_pilot, 0, SLE_REPLY_ADMIT_UNSUPPORTED_PILOT);
    REJECT(first_pilot, 2, SLE_REPLY_ADMIT_UNSUPPORTED_PILOT);
    REJECT(second_pilot, 2, SLE_REPLY_ADMIT_UNSUPPORTED_PILOT);
    REJECT(first_feedback, 0, SLE_REPLY_ADMIT_UNSUPPORTED_FEEDBACK);
    REJECT(second_feedback, 6, SLE_REPLY_ADMIT_UNSUPPORTED_FEEDBACK);
#undef PHY
    REJECT(event_count, 0, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(event_count, 2, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(sched_slot, 0, SLE_REPLY_ADMIT_CONFLICT);
    REJECT(sched_slot, 1, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(sched_slot, 2, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(sched_slot, 3, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(sched_slot, 5, SLE_REPLY_ADMIT_RANGE);
    REJECT(sched_slot, 7, SLE_REPLY_ADMIT_RANGE);
    REJECT(group_period_slots, 0, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(event_period_slots, 0, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(hop_map_len, 0, SLE_REPLY_ADMIT_RANGE);
    REJECT(hop_map_len, 9, SLE_REPLY_ADMIT_RANGE);
    REJECT(hop_map_len, 25, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(hop_map[0], 0, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(hop_map[0], 2, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(first_lid, 0, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(second_lid, 0, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(first_lid, 0xffffff, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(first_lid, 0x1000000, SLE_REPLY_ADMIT_RANGE);
    REJECT(first_lid, 0x123455, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(second_lid, 0x123455, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(first_crc_init, 0x0055aa32, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(second_crc_init, 0x0055aa32, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(base_slot, 0x40000000, SLE_REPLY_ADMIT_RANGE);
    REJECT(latency_groups, 1, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(timeout_10ms, 0, SLE_REPLY_ADMIT_SCHEDULE);
    REJECT(first_pdu_max, 0, SLE_REPLY_ADMIT_PDU);
    REJECT(second_pdu_max, 0, SLE_REPLY_ADMIT_PDU);
    REJECT(first_pdu_max, UINT16_MAX, SLE_REPLY_ADMIT_RANGE);
    REJECT(second_pdu_max, UINT16_MAX, SLE_REPLY_ADMIT_RANGE);
    REJECT(first_max_time_offset, 512, SLE_REPLY_ADMIT_RANGE);
    REJECT(second_max_time_offset, 512, SLE_REPLY_ADMIT_RANGE);
    REJECT(inter_event_gap_us, 7516, SLE_REPLY_ADMIT_BUDGET);
#undef REJECT
    /* Isolate reserved/equal LID rejection from the unequal-LID rule. */
    begin_case("equal-reserved-lid");
    p = valid_profile();
    p.first_lid = p.second_lid = 0xffffff;
    expect_profile(&p, SLE_REPLY_ADMIT_SCHEDULE);
    begin_case("equal-zero-lid");
    p.first_lid = p.second_lid = 0;
    expect_profile(&p, SLE_REPLY_ADMIT_SCHEDULE);
    begin_case("base-slot-upper-bound");
    p = valid_profile();
    p.base_slot = 0x3fffffff;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("lid-upper-supported-bound");
    p = valid_profile();
    p.first_lid = p.second_lid = 0xfffffe;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("both-pdu-115");
    p = valid_profile();
    p.first_pdu_max = p.second_pdu_max = 115;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("both-pdu-1");
    p = valid_profile();
    p.first_pdu_max = p.second_pdu_max = 1;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("inter-gap-exact-offset-bound");
    p = valid_profile();
    p.inter_event_gap_us = 7515;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("offsets-511");
    p = valid_profile();
    p.first_max_time_offset = p.second_max_time_offset = 511;
    p.group_period_slots = p.event_period_slots = 1024;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("sum-offsets-equals-period");
    p = valid_profile();
    p.group_period_slots = p.event_period_slots = 130;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("event-smaller-than-group");
    p.event_period_slots = 130;
    p.group_period_slots = 400;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("group-smaller-than-event");
    p.event_period_slots = 400;
    p.group_period_slots = 130;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("event-alone-too-short");
    p.event_period_slots = 129;
    p.group_period_slots = 400;
    expect_profile(&p, SLE_REPLY_ADMIT_CONFLICT);
    begin_case("group-alone-too-short");
    p.event_period_slots = 400;
    p.group_period_slots = 129;
    expect_profile(&p, SLE_REPLY_ADMIT_BUDGET);
    begin_case("second-raw-zero-is-125us");
    p = valid_profile();
    p.second_pdu_max = 1;
    p.second_max_time_offset = 0;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("first-raw-zero-insufficient-for-pipeline-not-invalid-encoding");
    p = valid_profile();
    p.first_max_time_offset = 0;
    expect_profile(&p, SLE_REPLY_ADMIT_BUDGET);
    begin_case("sum-offsets-one-slot-over-period");
    p = valid_profile();
    p.group_period_slots = p.event_period_slots = 129;
    expect_profile(&p, SLE_REPLY_ADMIT_CONFLICT);
}

struct duration_case {
    const char *name;
    uint32_t rn, tn;
    int re, te;
    int64_t offset, end;
};

static void test_frame_budget(void) {
    /* Literal ns expectations, see the design note's duration ledger.
     * Empty = 74 us, nonempty-zero = 98 us, 64 B = 610 us.
     * These tests never derive expected values with sle_frame_air_ns(),
     * sle_second_sender_offset_ns(), or an imitation of their formulas. */
    static const struct duration_case vectors[] = {
        {"64/64", 64, 64, 0, 0, 1125000, 1737000},
        {"empty/empty", 0, 0, 1, 1, 625000, 701000},
        {"64/empty", 64, 0, 0, 1, 1125000, 1201000},
        {"empty/64", 0, 64, 1, 0, 625000, 1237000},
        {"one/one", 1, 1, 0, 0, 625000, 733000},
        {"60-plaintext-plus-4-MIC", 60, 64, 0, 0, 1125000, 1737000},
        {"first-frame-on-slot-boundary", 19, 0, 0, 1, 750000, 826000},
        {"first-frame-after-slot-boundary", 20, 0, 0, 1, 875000, 951000}};
    sle_tx_indication_t p = valid_profile();
    for (size_t i = 0; i < COUNT(vectors); ++i) {
        const struct duration_case *v = &vectors[i];
        int64_t offset = -1, end = -1;
        begin_case(v->name);
        CHECK(sle_reply_frame_budget_backend(&p,
                                             SLE_REPLY_BACKEND_PL,
                                             v->rn,
                                             v->re,
                                             v->tn,
                                             v->te,
                                             &offset,
                                             &end)
              == SLE_REPLY_ADMIT_OK);
        CHECK(offset == v->offset);
        CHECK(end == v->end);
    }
    struct bad_frame {
        const char *name;
        uint32_t rn, tn;
        int re, te;
    };
    static const struct bad_frame bad[] = {{"rx-65-over-negotiated", 65, 0, 0, 1},
                                           {"tx-65-over-negotiated", 0, 65, 1, 0},
                                           {"rx-64-plaintext-plus-4-MIC", 68, 0, 0, 1},
                                           {"tx-64-plaintext-plus-4-MIC", 0, 68, 1, 0},
                                           {"rx-length-overflow", UINT32_MAX, 0, 0, 1},
                                           {"tx-length-overflow", 0, UINT32_MAX, 1, 0},
                                           {"rx-empty-with-body", 1, 0, 1, 1},
                                           {"tx-empty-with-body", 0, 1, 1, 1},
                                           {"rx-empty-flag-negative", 0, 0, -1, 1},
                                           {"tx-empty-flag-negative", 0, 0, 1, -1},
                                           {"rx-empty-flag-two", 0, 0, 2, 1},
                                           {"tx-empty-flag-two", 0, 0, 1, 2}};
    for (size_t i = 0; i < COUNT(bad); ++i) {
        int64_t offset = INT64_MAX, end = INT64_MIN;
        begin_case(bad[i].name);
        CHECK(sle_reply_frame_budget_backend(&p,
                                             SLE_REPLY_BACKEND_PL,
                                             bad[i].rn,
                                             bad[i].re,
                                             bad[i].tn,
                                             bad[i].te,
                                             &offset,
                                             &end)
              == SLE_REPLY_ADMIT_PDU);
        CHECK(offset == 0);
        CHECK(end == 0);
    }
    begin_case("wire-115-and-116");
    p.first_pdu_max = p.second_pdu_max = 115;
    int64_t offset = -1, end = -1;
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 115, 0, 115, 0, &offset, &end)
          == 0);
    CHECK(offset == 1625000);
    CHECK(end == 2645000);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 116, 0, 115, 0, &offset, &end)
          == SLE_REPLY_ADMIT_PDU);
    CHECK(offset == 0);
    CHECK(end == 0);
    offset = end = -1;
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 115, 0, 116, 0, &offset, &end)
          == SLE_REPLY_ADMIT_PDU);
    CHECK(offset == 0);
    CHECK(end == 0);

    begin_case("null-profile-and-optional-outputs");
    CHECK(sle_reply_admit_backend(NULL, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_RANGE);
    offset = end = -1;
    CHECK(sle_reply_frame_budget_backend(NULL, SLE_REPLY_BACKEND_PL, 0, 1, 0, 1, &offset, &end)
          == SLE_REPLY_ADMIT_RANGE);
    CHECK(offset == 0);
    CHECK(end == 0);
    p = valid_profile();
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 64, 0, 64, 0, NULL, NULL) == 0);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 64, 0, 64, 0, &offset, NULL)
          == 0);
    CHECK(offset == 1125000);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 64, 0, 64, 0, NULL, &end) == 0);
    CHECK(end == 1737000);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 65, 0, 64, 0, &offset, NULL)
          == SLE_REPLY_ADMIT_PDU);
    CHECK(offset == 0);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 64, 0, 65, 0, NULL, &end)
          == SLE_REPLY_ADMIT_PDU);
    CHECK(end == 0);
}

static void test_budget_edges(void) {
    sle_tx_indication_t p = valid_profile();
    int64_t offset = -1, end = -1;
    begin_case("tight-64-byte-event");
    p.first_max_time_offset = 8;
    p.second_max_time_offset = 4;
    p.group_period_slots = p.event_period_slots = 14;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 64, 0, 64, 0, &offset, &end)
          == 0);
    CHECK(offset == 1125000);
    CHECK(end == 1737000);
    begin_case("first-offset-one-slot-short");
    p.first_max_time_offset = 7;
    expect_profile(&p, SLE_REPLY_ADMIT_BUDGET);
    begin_case("second-offset-one-slot-short");
    p.first_max_time_offset = 8;
    p.second_max_time_offset = 3;
    expect_profile(&p, SLE_REPLY_ADMIT_BUDGET);
    begin_case("ramp-tail-exact-event-end");
    p.second_pdu_max = 50;
    p.group_period_slots = p.event_period_slots = 13;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 64, 0, 50, 0, &offset, &end)
          == 0);
    CHECK(offset == 1125000);
    CHECK(end == 1625000);
    begin_case("group-gap-plus-ramp-exact-end");
    p.group_period_slots = 14;
    p.inter_event_gap_us = 125;
    p.second_max_time_offset = 4;
    p.event_period_slots = 14;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    begin_case("group-gap-plus-ramp-one-us-over");
    p.inter_event_gap_us = 126;
    expect_profile(&p, SLE_REPLY_ADMIT_BUDGET);
    begin_case("ramp-tail-one-us-past-event");
    p.inter_event_gap_us = 0;
    p.second_pdu_max = 97;
    p.second_max_time_offset = 6;
    p.group_period_slots = p.event_period_slots = 16;
    /* Protocol tail 1999 us fits 2000 us; complete digital tail 2001
     * does not. Both offset grants separately fit before the ramp. */
    expect_profile(&p, SLE_REPLY_ADMIT_BUDGET);
    begin_case("ramp-tail-with-one-more-slot");
    p.second_max_time_offset = 7;
    p.group_period_slots = p.event_period_slots = 17;
    expect_profile(&p, SLE_REPLY_ADMIT_OK);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 64, 0, 97, 0, &offset, &end)
          == 0);
    CHECK(offset == 1125000);
    CHECK(end == 2001000);
}

static int init_t(sle_link_t *l, const sle_tx_indication_t *p) {
    sle_conn_sched_t s;
    int rc = sle_conn_sched_init(&s, 0, p);
    CHECK(rc == 0);
    if (rc)
        return 0;
    sle_link_init(l, SLE_LINK_ROLE_T, &s, p->first_crc_init);
    rc = sle_link_t_set_reply_profile_backend(l, p, SLE_REPLY_BACKEND_PL);
    CHECK(rc == SLE_REPLY_ADMIT_OK);
    CHECK(l->reply_profile_enabled == 1);
    return rc == SLE_REPLY_ADMIT_OK;
}

static void test_profile_install(void) {
    sle_link_t l;
    sle_tx_indication_t p = valid_profile(), saved = p;
    sle_link_tx_t tx;
    begin_case("install-copy-and-failure-transaction");
    if (!init_t(&l, &p))
        return;
    p.intra_event_gap_us = 1000;
    check_profile(&l.reply_profile, &saved);
    CHECK(sle_link_t_set_reply_profile_backend(&l, NULL, SLE_REPLY_BACKEND_PL)
          == SLE_REPLY_ADMIT_RANGE);
    check_profile(&l.reply_profile, &saved);
    CHECK(sle_link_t_set_reply_profile_backend(NULL, &saved, SLE_REPLY_BACKEND_PL)
          == SLE_REPLY_ADMIT_ROLE);
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(sle_link_t_set_reply_profile_backend(&l, &saved, SLE_REPLY_BACKEND_PL)
          == SLE_REPLY_ADMIT_ROLE);
    check_profile(&l.reply_profile, &saved);

    begin_case("install-reject-G-role");
    if (!init_t(&l, &saved))
        return;
    l.role = SLE_LINK_ROLE_G;
    CHECK(sle_link_t_set_reply_profile_backend(&l, &saved, SLE_REPLY_BACKEND_PL)
          == SLE_REPLY_ADMIT_ROLE);
    check_profile(&l.reply_profile, &saved);
#define MISMATCH(field, value)                                                                     \
    do {                                                                                           \
        begin_case("install-mismatch-" #field);                                                    \
        if (!init_t(&l, &saved))                                                                   \
            return;                                                                                \
        l.field = (value);                                                                         \
        CHECK(sle_link_t_set_reply_profile_backend(&l, &saved, SLE_REPLY_BACKEND_PL)               \
              == SLE_REPLY_ADMIT_SCHEDULE);                                                        \
        check_profile(&l.reply_profile, &saved);                                                   \
    } while (0)
    MISMATCH(s.base_slot, 1);
    MISMATCH(s.timeout_ms, 1);
    MISMATCH(s.sync32, 0);
    MISMATCH(s.n_used, 1);
    MISMATCH(s.used[0], 75);
    MISMATCH(s.period_slots, 399);
    MISMATCH(s.slot_ns, 100000);
    MISMATCH(s.intra_gap_ns, 4999000);
    MISMATCH(s.lid, 0x123455);
    MISMATCH(crc_init, 0x0055aa32);
#undef MISMATCH
    begin_case("initial-rejection-does-not-enable");
    sle_conn_sched_t s;
    CHECK(sle_conn_sched_init(&s, 0, &saved) == 0);
    sle_link_init(&l, SLE_LINK_ROLE_T, &s, saved.first_crc_init);
    p = saved;
    p.second_pdu_max = 256;
    CHECK(sle_link_t_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL)
          == SLE_REPLY_ADMIT_PDU);
    CHECK(l.reply_profile_enabled == 0);
}

/* Literal 0x003A synthetic PDU: ref=800 (old event 2), offset=400,
 * period=480, intra=1000, inter=125, latency=0, timeout=120, slot=4,
 * role=1. The reference group still uses old parameters. No build/parse
 * round trip is used to construct the receiver's input or its expectation. */
static const uint8_t valid_update[20] = {0x3a, 0x00, 0x11, 0x20, 0x03, 0x00, 0x00,
                                         0x90, 0x01, 0xe0, 0x01, 0xe8, 0x03, 0x7d,
                                         0x00, 0x00, 0x00, 0x78, 0x00, 0x0c};

static void receive_control(sle_link_t *l,
                            const uint8_t *data,
                            uint16_t len,
                            uint8_t sn,
                            sle_link_rx_out_t *out) {
    sle_link_rx_t rx;
    memset(&rx, 0, sizeof(rx));
    rx.kind = SLE_RX_OK;
    rx.ptype = SLE_PTYPE_CTRL;
    rx.data = data;
    rx.len = len;
    rx.sn = sn;
    rx.lmac_valid = 1;
    rx.lmac_bits = l->arq.tx_sn | ((sn ^ 1) << 1) | (l->arq.rx_nesn == sn ? 4 : 8);
    sle_link_on_rx(l, &rx, out);
}

static void receive_empty(sle_link_t *l) {
    sle_link_rx_t rx;
    sle_link_rx_out_t out;
    memset(&rx, 0, sizeof(rx));
    rx.kind = SLE_RX_OK;
    rx.empty = 1;
    rx.lmac_valid = 1;
    rx.lmac_bits = l->arq.tx_sn | (l->arq.rx_nesn << 1);
    sle_link_on_rx(l, &rx, &out);
    CHECK(out.went_down == 0);
}

static void test_valid_update(void) {
    sle_link_t l;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_tx_indication_t old = valid_profile(), next = old;
    begin_case("valid-update-instant-transaction");
    if (!init_t(&l, &old))
        return;
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(tx.k == 0);
    CHECK(tx.ev.slot == 0);
    CHECK(tx.ev.t_ns == 1000000);
    CHECK(!sle_link_lmac_second_prepare(&l,&tx));
    receive_control(&l, valid_update, sizeof(valid_update), 0, &out);
    CHECK(out.deliver == 1);
    CHECK(out.went_down == 0);
    CHECK(l.down == 0);
    CHECK(l.pend_param.active == 1);
    check_profile(&l.reply_profile, &old);
    CHECK(!sle_link_lmac_second_complete(&l,&tx,&out));
    CHECK(tx.empty == 1);
    CHECK(tx.len == 0);
    static const struct {
        int64_t k, t;
        uint32_t slot;
    } before[] = {{1, 51000000, 400}, {2, 101000000, 800}};
    for (size_t i = 0; i < COUNT(before); ++i) {
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        CHECK(tx.k == before[i].k);
        CHECK(tx.ev.slot == before[i].slot);
        CHECK(tx.ev.t_ns == before[i].t);
        CHECK(tx.n_apply == 0);
        CHECK(l.s.period_slots == 400);
        CHECK(l.s.intra_gap_ns == 500000);
        CHECK(l.s.timeout_ms == 1000);
        CHECK(l.pend_param.active == 1);
        check_profile(&l.reply_profile, &old);
        receive_empty(&l);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
    }
    next.base_slot = 1200;
    next.group_period_slots = 480; /* event_period is NOT carried by 0x003A. */
    next.intra_event_gap_us = 1000;
    next.inter_event_gap_us = 125;
    next.timeout_10ms = 120;
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(tx.k == 3);
    CHECK(tx.ev.slot == 1200);
    CHECK(tx.ev.t_ns == 151000000);
    CHECK(tx.n_apply == 1);
    CHECK(tx.apply[0].what == 1);
    CHECK(tx.apply[0].k == 3);
    CHECK(l.pend_param.active == 0);
    CHECK(l.k_first == 3);
    CHECK(l.s.base_slot == 1200);
    CHECK(l.s.t0_ns == 151000000);
    CHECK(l.s.period_slots == 480);
    CHECK(l.s.slot_ns == 125000);
    CHECK(l.s.intra_gap_ns == 1000000);
    CHECK(l.s.timeout_ms == 1200);
    check_profile(&l.reply_profile, &next);
    int64_t offset = -1, end = -1;
    CHECK(sle_reply_frame_budget_backend(&l.reply_profile,
                                         SLE_REPLY_BACKEND_PL,
                                         64,
                                         0,
                                         64,
                                         0,
                                         &offset,
                                         &end)
          == 0);
    CHECK(offset == 1625000);
    CHECK(end == 2237000);
    /* Applying an update is not a receive grant. */
    CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == -1);
    receive_empty(&l);
    CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
    CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == -1);
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(tx.k == 4);
    CHECK(tx.ev.slot == 1680);
    CHECK(tx.ev.t_ns == 211000000);
    CHECK(tx.n_apply == 0);
    check_profile(&l.reply_profile, &next);
}

/* Stages B/D: invalid content or pending conflicts keep the link and its
 * admitted configuration, transmitting the exact 0x0003 through ARQ. */
/* A control queued by this RX is available to PL SECOND from the next
 * event. Account it only when the prepared offer has completed. */
static void next_control_reply(sle_link_t *l, sle_link_tx_t *tx) {
    CHECK(!sle_link_t_listen(l, 0, 0, tx));
    CHECK(!sle_link_lmac_second_prepare(l,tx));
    receive_empty(l);
    CHECK(!sle_link_lmac_second_complete(l,tx,&(sle_link_rx_out_t){0}));
}
static void check_refused(sle_link_t *l, uint8_t opcode, uint8_t reason) {
    const uint8_t want[] = {3, 0, 3, opcode, 0, reason};
    sle_link_tx_t tx;
    uint32_t count = l->n_tx;
    CHECK(!l->down && !l->reply_once && l->cq_len == 1);
    CHECK(l->proc.last.action == SLE_LL_PROC_REPLY_QUEUED && !l->proc.last.queue_error);
    next_control_reply(l, &tx);
    CHECK(tx.ptype == SLE_PTYPE_CTRL && tx.len == sizeof want
          && !memcmp(tx.data, want, sizeof want));
    CHECK(!tx.empty && !tx.retx && l->cur.is_proc && l->proc.n_fresh == 1);
    CHECK(l->n_tx == count + 1 && !l->cq_len);
    CHECK(sle_link_lmac_second_complete(l,&tx,&(sle_link_rx_out_t){0}) == -1 && l->n_tx == count + 1);
}
static void check_param_refused(sle_link_t *l) {
    check_refused(l, 0x3a, 0x0f);
}

static void test_invalid_updates(void) {
    struct invalid_update {
        const char *name;
        unsigned byte;
        uint8_t lo, hi;
        int two;
    };
    static const struct invalid_update vectors[] = {
        {"update-role", 19, 0x04, 0, 0},
        {"update-slot-0", 19, 0x08, 0, 0},
        {"update-slot-3", 19, 0x0b, 0, 0},
        {"update-slot-5", 19, 0x0d, 0, 0},
        {"update-gap-4097", 11, 0x01, 0x10, 1},
        {"update-gap-over-budget", 11, 0x40, 0x1f, 1},
        {"update-inter-gap-over-budget", 13, 0x40, 0x1f, 1},
        {"update-period-zero", 9, 0x00, 0x00, 1},
        {"update-period-129", 9, 0x81, 0x00, 1},
        {"update-latency", 15, 0x01, 0x00, 1},
        {"update-timeout-zero", 17, 0x00, 0x00, 1},
        {"update-offset-zero", 7, 0x00, 0x00, 1},
        {"update-offset-in-old-group-129", 7, 0x81, 0x00, 1},
        {"update-ref-off-grid", 3, 0x21, 0x03, 1},
        {"update-ref-current-group", 3, 0x00, 0x00, 1}};
    for (size_t i = 0; i < COUNT(vectors); ++i) {
        sle_link_t l;
        sle_link_tx_t tx;
        sle_link_rx_out_t out;
        sle_tx_indication_t old = valid_profile();
        uint8_t pdu[sizeof(valid_update)];
        static const uint8_t queued[] = {0x5a};
        begin_case(vectors[i].name);
        if (!init_t(&l, &old))
            return;
        CHECK(sle_link_push(&l, SLE_PTYPE_DATA, queued, sizeof(queued)) == 0);
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        memcpy(pdu, valid_update, sizeof(pdu));
        pdu[vectors[i].byte] = vectors[i].lo;
        if (vectors[i].two)
            pdu[vectors[i].byte + 1] = vectors[i].hi;
        receive_control(&l, pdu, sizeof(pdu), 0, &out);
        CHECK(l.pend_param.active == 0);
        CHECK(l.reply_once == 0);
        check_profile(&l.reply_profile, &old);
        CHECK(l.s.period_slots == 400);
        CHECK(l.s.intra_gap_ns == 500000);
        if (strcmp(vectors[i].name, "update-ref-current-group")) {
            CHECK(out.went_down == 0);
            check_param_refused(&l);
            CHECK(l.q_len == 1);
            CHECK(!sle_link_t_listen(&l, 0, 0, &tx) && !tx.n_apply);
            check_profile(&l.reply_profile, &old);
            continue;
        }
        CHECK(out.went_down == 1 && l.down == 1);
        CHECK(l.down_reason == SLE_LINK_REASON_INSTANT_PASSED);
        uint32_t n_tx = l.n_tx;
        CHECK(sle_link_t_listen(&l,0,0,&tx) == 1);
        CHECK(tx.down == 1);
        CHECK(tx.data == NULL);
        CHECK(tx.len == 0);
        CHECK(l.n_tx == n_tx);
        CHECK(l.q_len == 1);
        CHECK(sle_link_t_listen(&l,0,0,&tx) == 1);
        CHECK(l.n_tx == n_tx);
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 1);
        CHECK(tx.down == 1);
    }
}

/* Map RF3/4, instant 800. Synthetic single control, no codec oracle. */
static const uint8_t map_update[17] =
    {0x13, 0x00, 0x0e, 0x18, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x20, 0x03, 0, 0};

static void check_stopped_reason(sle_link_t *l, uint8_t reason) {
    sle_link_tx_t tx;
    uint32_t count = l->n_tx;
    CHECK(l->down == 1);
    CHECK(l->down_reason == reason);
    CHECK(l->reply_once == 0);
    memset(&tx, 0xa5, sizeof(tx));
    CHECK(sle_link_t_listen(l,0,0,&tx) == 1);
    CHECK(tx.down == 1);
    CHECK(tx.len == 0);
    CHECK(tx.data == NULL);
    CHECK(l->n_tx == count);
    CHECK(sle_link_t_listen(l,0,0,&tx) == 1);
    CHECK(l->n_tx == count);
    CHECK(sle_link_t_listen(l, 0, 0, &tx) == 1);
    CHECK(tx.down == 1);
}
static void check_stopped(sle_link_t *l) {
    check_stopped_reason(l, SLE_LINK_REASON_BAD_UPDATE);
}

static void reject_control(const char *name, const uint8_t *data, uint16_t len) {
    sle_link_t l;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_tx_indication_t old = valid_profile();
    begin_case(name);
    if (!init_t(&l, &old))
        return;
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    receive_control(&l, data, len, 0, &out);
    CHECK(l.pend_param.active == 0);
    CHECK(l.pend_map.active == 0);
    check_profile(&l.reply_profile, &old);
    CHECK(l.s.period_slots == 400);
    CHECK(l.s.intra_gap_ns == 500000);
    if (len == 20 && data[0] == 0x3a && !data[1] && data[2] == 17) {
        CHECK(out.went_down == 0);
        check_param_refused(&l);
    } else if (len == 17 && data[0] == 0x13 && !data[1] && data[2] == 14 && !data[13] && !data[14]
               && !data[15] && !data[16]) {
        CHECK(out.went_down == 1);
        check_stopped_reason(&l, SLE_LINK_REASON_INSTANT_PASSED);
    } else if (len == 17 && data[0] == 0x13 && !data[1] && data[2] == 14) {
        CHECK(out.went_down == 0);
        check_refused(&l, 0x13, 0x0f);
    } else {
        CHECK(out.went_down == 1);
        check_stopped(&l);
    }
}

/* Generic unsupported/bad-length controls, including 0x0013, produce
 * unknown feedback. Legacy 0x003A malformed-length stops stay separate. */
static void unknown_control(const char *name, const uint8_t *data, uint16_t len) {
    sle_link_t l;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_tx_indication_t old = valid_profile();
    const uint8_t want[] = {0x0c, 0, 2, data[0], data[1]};
    begin_case(name);
    if (!init_t(&l, &old))
        return;
    CHECK(!sle_link_t_listen(&l, 0, 0, &tx));
    receive_control(&l, data, len, 0, &out);
    CHECK(out.deliver && !out.went_down && !l.down);
    CHECK(out.ctrl.action == SLE_LL_PROC_UNKNOWN_QUEUED && !out.ctrl.queue_error);
    CHECK(!l.pend_param.active && !l.pend_map.active);
    check_profile(&l.reply_profile, &old);
    CHECK(l.s.period_slots == 400 && l.s.intra_gap_ns == 500000);
    CHECK(l.cq_len == 1 && l.proc.n_queued == 1 && !l.q_len);
    next_control_reply(&l, &tx);
    CHECK(tx.ptype == SLE_PTYPE_CTRL && tx.len == sizeof want
          && !memcmp(tx.data, want, sizeof want));
    CHECK(!tx.retx && l.n_tx == 1 && l.proc.n_fresh == 1 && !l.cq_len);
    CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1 && l.n_tx == 1);
    CHECK(!sle_link_t_listen(&l, 0, 0, &tx));
    sle_link_rx_t ack = {.kind = SLE_RX_OK, .empty = 1, .nesn = 1, .lmac_valid=1, .lmac_acked=1, .lmac_bits=3};
    sle_link_on_rx(&l, &ack, &out);
    CHECK(out.acked && l.n_ack == 1 && l.proc.n_ack == 1 && sle_link_idle(&l));
    CHECK(!l.down);
}

static void test_control_whitelist(void) {
    /* The 0x0018 payload is deliberately opaque: this tests the unsupported
     * opcode policy, not a claim about the complete PHY indication schema. */
    static const uint8_t unsupported_phy[] = {0x18, 0x00, 0x00};
    uint8_t joined[sizeof(valid_update) + sizeof(unsupported_phy)];
    uint8_t bad_param[sizeof(valid_update)];
    uint8_t bad_map[sizeof(map_update)];
    unknown_control("unsupported-PHY-0018", unsupported_phy, sizeof(unsupported_phy));
    memcpy(joined, valid_update, sizeof(valid_update));
    memcpy(joined + sizeof(valid_update), unsupported_phy, sizeof(unsupported_phy));
    reject_control("valid-param-plus-PHY-concatenation", joined, sizeof(joined));
    memcpy(bad_param, valid_update, sizeof(bad_param));
    bad_param[2] = 16;
    reject_control("param-declared-length-mismatch", bad_param, sizeof(bad_param));
    reject_control("param-self-consistent-wrong-size", bad_param, sizeof(bad_param) - 1);
    memcpy(bad_param, valid_update, sizeof(bad_param));
    bad_param[19] = 0x1c;
    reject_control("param-reserved-bits", bad_param, sizeof(bad_param));
    reject_control("param-truncated-header", valid_update, 2);
    reject_control("control-zero-length", valid_update, 0);
    memcpy(bad_map, map_update, sizeof(bad_map));
    bad_map[2] = 13;
    unknown_control("hopmap-declared-length-mismatch", bad_map, sizeof(bad_map));
    unknown_control("hopmap-self-consistent-wrong-size", bad_map, sizeof(bad_map) - 1);
    unknown_control("hopmap-truncated-header", map_update, 2);
    memcpy(bad_map, map_update, sizeof(bad_map));
    bad_map[3] = 0;
    reject_control("hopmap-no-data-channel", bad_map, sizeof(bad_map));
    bad_map[3] = 0x08;
    reject_control("hopmap-one-data-channel", bad_map, sizeof(bad_map));

    memcpy(bad_map, map_update, sizeof(bad_map));
    bad_map[13] = 0;
    bad_map[14] = 0;
    reject_control("hopmap-current-group-instant", bad_map, sizeof(bad_map));
    bad_map[13] = 0x91;
    bad_map[14] = 0x01;
    reject_control("hopmap-future-401-off-grid", bad_map, sizeof(bad_map));
    bad_map[13] = 0x1f;
    bad_map[14] = 0x03;
    reject_control("hopmap-future-799-off-grid", bad_map, sizeof(bad_map));

    /* Positive controls prevent a blanket reject-all implementation passing. */
    static const struct {
        const char *name;
        uint8_t opcode, payload;
    } allowed[] = {{"feature-request", 0x0a, 10},
                   {"feature-response", 0x0b, 10},
                   {"version", 0x0d, 5}};
    for (size_t i = 0; i < COUNT(allowed); ++i) {
        sle_link_t l;
        sle_link_tx_t tx;
        sle_link_rx_out_t out;
        sle_tx_indication_t old = valid_profile();
        uint8_t pdu[13] = {0};
        pdu[0] = allowed[i].opcode;
        pdu[2] = allowed[i].payload;
        begin_case(allowed[i].name);
        if (!init_t(&l, &old))
            return;
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        receive_control(&l, pdu, (uint16_t)(allowed[i].payload + 3), 0, &out);
        CHECK(out.went_down == 0);
        CHECK(l.down == 0);
        CHECK(out.deliver == 1);
        CHECK(l.pend_param.active == 0);
        CHECK(l.pend_map.active == 0);
        check_profile(&l.reply_profile, &old);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == -1);
        pdu[2]--;
        unknown_control("allowlisted-opcode-wrong-payload-length", pdu, (uint16_t)(pdu[2] + 3));
    }
}

static void test_pending_conflicts(void) {
    static const struct {
        const char *name;
        const uint8_t *first, *second;
        uint16_t first_len, second_len;
        int first_map;
    } vectors[] = {{"pending-param-then-param", valid_update, valid_update, 20, 20, 0},
                   {"pending-param-then-map", valid_update, map_update, 20, 17, 0},
                   {"pending-map-then-param", map_update, valid_update, 17, 20, 1},
                   {"pending-map-then-map", map_update, map_update, 17, 17, 1}};
    for (size_t i = 0; i < COUNT(vectors); ++i) {
        sle_link_t l;
        sle_link_tx_t tx;
        sle_link_rx_out_t out;
        sle_tx_indication_t old = valid_profile();
        begin_case(vectors[i].name);
        if (!init_t(&l, &old))
            return;
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        receive_control(&l, vectors[i].first, vectors[i].first_len, 0, &out);
        CHECK(out.went_down == 0);
        CHECK(out.deliver == 1);
        CHECK(l.pend_map.active == vectors[i].first_map);
        CHECK(l.pend_param.active == !vectors[i].first_map);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        CHECK(tx.k == 1);
        /* New SN is essential: otherwise ARQ drops a retransmission before
         * control dispatch, and the conflict test is a false negative. */
        receive_control(&l, vectors[i].second, vectors[i].second_len, 1, &out);
        check_profile(&l.reply_profile, &old);
        CHECK(l.s.period_slots == 400);
        CHECK(l.s.n_used == 2);
        if (vectors[i].first_map) {
            CHECK(l.pend_map.instant == 800);
            CHECK(l.pend_map.map[0] == 0x18);
        } else {
            CHECK(l.pend_param.k_ref == 2);
            CHECK(l.pend_param.p.period_slots == 480);
        }
        CHECK(out.went_down == 0);
        CHECK(l.pend_map.active == vectors[i].first_map
              && l.pend_param.active == !vectors[i].first_map);
        if (vectors[i].second[0] == 0x3a)
            check_param_refused(&l);
        else
            check_refused(&l, 0x13, 0x19);
    }
}

static void advance_old_reference(sle_link_t *l) {
    sle_link_tx_t tx;
    for (int64_t k = 1; k <= 2; ++k) {
        CHECK(sle_link_t_listen(l, 0, 0, &tx) == 0);
        CHECK(tx.k == k);
        CHECK(tx.n_apply == 0);
        receive_empty(l);
        CHECK(sle_reply_gate_take(&l->reply_gate,l->last_k,l->last_k) == 0);
    }
}

static void test_update_offset_exact(void) {
    sle_link_t l;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    sle_tx_indication_t old = valid_profile(), next = old;
    uint8_t pdu[sizeof(valid_update)];
    begin_case("update-offset-exact-old-F-plus-S-130");
    if (!init_t(&l, &old))
        return;
    memcpy(pdu, valid_update, sizeof(pdu));
    pdu[7] = 0x82;
    pdu[8] = 0;
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    receive_control(&l, pdu, sizeof(pdu), 0, &out);
    CHECK(out.went_down == 0);
    CHECK(l.pend_param.active == 1);
    CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
    advance_old_reference(&l);
    check_profile(&l.reply_profile, &old);
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(tx.k == 3);
    CHECK(tx.ev.slot == 930);
    CHECK(tx.ev.t_ns == 117250000);
    CHECK(tx.n_apply == 1);
    CHECK(tx.apply[0].what == 1);
    next.base_slot = 930;
    next.group_period_slots = 480;
    next.intra_event_gap_us = 1000;
    next.inter_event_gap_us = 125;
    next.timeout_10ms = 120;
    check_profile(&l.reply_profile, &next);
    CHECK(l.s.period_slots == 480);
    CHECK(l.s.intra_gap_ns == 1000000);
}

static void test_apply_revalidation(void) {
    static const char *names[] = {"apply-recheck-invalid-candidate",
                                  "apply-recheck-offset-in-old-group"};
    for (size_t i = 0; i < COUNT(names); ++i) {
        sle_link_t l;
        sle_link_tx_t tx;
        sle_link_rx_out_t out;
        sle_tx_indication_t old = valid_profile();
        begin_case(names[i]);
        if (!init_t(&l, &old))
            return;
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        receive_control(&l, valid_update, sizeof(valid_update), 0, &out);
        CHECK(out.went_down == 0);
        CHECK(l.pend_param.active == 1);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
        advance_old_reference(&l);
        /* Explicit fault injection into staged state. This is not claimed
         * to be reachable through an admitted control PDU. It proves the
         * second validation is performed before commit at the instant. */
        if (i == 0)
            l.pend_param.p.intra_gap_us = 4097;
        else
            l.pend_param.p.offset_slots = 129;
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 1);
        CHECK(tx.down == 1);
        CHECK(tx.n_apply == 0);
        CHECK(l.pend_param.active == 0);
        check_profile(&l.reply_profile, &old);
        CHECK(l.s.base_slot == 0);
        CHECK(l.s.t0_ns == 1000000);
        CHECK(l.s.period_slots == 400);
        CHECK(l.s.intra_gap_ns == 500000);
        CHECK(l.k_first == 0);
        check_stopped(&l);
    }
}

/* Regression for a profile with a saturated transmit tail.
 * This old profile is admitted, but its negotiated F+S is only 1375 us;
 * its complete worst-case TX tail is 1231 us, followed by 146 us old gap.
 * Thus offset 11 (1375 us) is short by 2 us; offset 12 (1500 us) fits.
 * All expected times below are fixed literals, not a copied budget oracle. */
static sle_tx_indication_t tail_gap_profile(void) {
    sle_tx_indication_t p = valid_profile();
    p.start_offset_us = 10000;
    p.group_period_slots = p.event_period_slots = 48;
    p.intra_event_gap_us = 521;
    p.inter_event_gap_us = 146;
    p.first_pdu_max = p.second_pdu_max = 32;
    p.first_max_time_offset = 6;
    p.second_max_time_offset = 3;
    return p;
}

/* Literal ref=48 (next old group), offset=12, group=48, I=521, J=146.
 * The offset12 baseline isolates reserved-bit rejection from the separate
 * offset11 tail/gap bug. Production builders would reject/sanitize high
 * bits, so the counterexamples must enter through literal wire bytes. */
static const uint8_t tail_gap_update[20] = {0x3a, 0x00, 0x11, 0x30, 0x00, 0x00, 0x00,
                                            0x0c, 0x00, 0x30, 0x00, 0x09, 0x02, 0x92,
                                            0x00, 0x00, 0x00, 0x64, 0x00, 0x0c};

static void test_old_tail_gap_update(void) {
    for (unsigned scenario = 0; scenario < 3; ++scenario) {
        static const char *names[] = {"old-tail-plus-gap-offset11-rejected",
                                      "old-tail-plus-gap-offset12-accepted",
                                      "old-tail-plus-gap-apply-offset11-rejected"};
        sle_tx_indication_t old = tail_gap_profile(), next = old;
        sle_link_t l;
        sle_link_tx_t tx;
        sle_link_rx_out_t out;
        uint8_t pdu[sizeof(tail_gap_update)];
        int64_t offset = -1, end = -1;
        begin_case(names[scenario]);
        expect_profile(&old, SLE_REPLY_ADMIT_OK);
        CHECK(
            sle_reply_frame_budget_backend(&old, SLE_REPLY_BACKEND_PL, 32, 0, 32, 0, &offset, &end)
            == 0);
        CHECK(offset == 875000);
        CHECK(end == 1231000);
        if (!init_t(&l, &old))
            return;
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        CHECK(tx.k == 0);
        CHECK(tx.ev.slot == 0);
        CHECK(tx.ev.t_ns == 10000000);
        memcpy(pdu, tail_gap_update, sizeof(pdu));
        if (scenario == 0)
            pdu[7] = 0x0b;
        receive_control(&l, pdu, sizeof(pdu), 0, &out);
        check_profile(&l.reply_profile, &old);
        if (scenario == 0) {
            CHECK(out.went_down == 0);
            CHECK(l.pend_param.active == 0);
            CHECK(l.pend_map.active == 0);
            CHECK(l.s.base_slot == 0);
            CHECK(l.s.t0_ns == 10000000);
            check_param_refused(&l);
            continue;
        }
        CHECK(out.went_down == 0);
        CHECK(out.deliver == 1);
        CHECK(l.down == 0);
        CHECK(l.pend_param.active == 1);
        CHECK(l.pend_param.k_ref == 1);
        CHECK(l.pend_param.p.ref_slot == 48);
        CHECK(l.pend_param.p.offset_slots == 12);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        CHECK(tx.k == 1);
        CHECK(tx.ev.slot == 48);
        CHECK(tx.ev.t_ns == 16000000);
        CHECK(tx.n_apply == 0);
        CHECK(l.pend_param.active == 1);
        check_profile(&l.reply_profile, &old);
        receive_empty(&l);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
        if (scenario == 2) {
            /* White-box fault injection after reception, before apply. */
            l.pend_param.p.offset_slots = 11;
            CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 1);
            CHECK(tx.down == 1);
            CHECK(tx.n_apply == 0);
            CHECK(l.pend_param.active == 0);
            CHECK(l.k_first == 0);
            CHECK(l.s.base_slot == 0);
            CHECK(l.s.t0_ns == 10000000);
            check_profile(&l.reply_profile, &old);
            check_stopped(&l);
            continue;
        }
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        CHECK(tx.k == 2);
        CHECK(tx.ev.slot == 60);
        CHECK(tx.ev.t_ns == 17500000);
        CHECK(tx.n_apply == 1);
        CHECK(tx.apply[0].what == 1);
        CHECK(tx.apply[0].k == 2);
        CHECK(l.pend_param.active == 0);
        CHECK(l.k_first == 2);
        CHECK(l.s.base_slot == 60);
        CHECK(l.s.t0_ns == 17500000);
        CHECK(l.s.period_slots == 48);
        CHECK(l.s.intra_gap_ns == 521000);
        next.base_slot = 60;
        check_profile(&l.reply_profile, &next);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == -1);
        receive_empty(&l);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == -1);
    }
}

static void test_raw_instant_high_bits(void) {
    static const struct {
        const char *name;
        uint8_t pdu[20];
        uint16_t len;
        int is_map;
    } bad[] = {{"param-ref-bit30-alias48",
                {0x3a, 0,    17,   0x30, 0, 0, 0x40, 0x0c, 0, 0x30,
                 0,    0x09, 0x02, 0x92, 0, 0, 0,    0x64, 0, 0x0c},
                20,
                0},
               {"param-ref-bit31-alias48",
                {0x3a, 0,    17,   0x30, 0, 0, 0x80, 0x0c, 0, 0x30,
                 0,    0x09, 0x02, 0x92, 0, 0, 0,    0x64, 0, 0x0c},
                20,
                0},
               {"map-instant-bit30-alias48",
                {0x13, 0, 14, 0x18, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x30, 0, 0, 0x40},
                17,
                1},
               {"map-instant-bit31-alias48",
                {0x13, 0, 14, 0x18, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x30, 0, 0, 0x80},
                17,
                1}};
    for (size_t i = 0; i < COUNT(bad); ++i) {
        sle_link_t l;
        sle_link_tx_t tx;
        sle_link_rx_out_t out;
        sle_tx_indication_t old = tail_gap_profile();
        uint8_t normalized[sizeof(bad[i].pdu)];
        begin_case(bad[i].name);
        if (!init_t(&l, &old))
            return;
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        receive_control(&l, bad[i].pdu, bad[i].len, 0, &out);
        CHECK(out.went_down == 0);
        CHECK(l.pend_param.active == 0);
        CHECK(l.pend_map.active == 0);
        check_profile(&l.reply_profile, &old);
        CHECK(l.s.base_slot == 0);
        CHECK(l.s.t0_ns == 10000000);
        if (bad[i].is_map)
            check_refused(&l, 0x13, 0x0f);
        else
            check_param_refused(&l);

        /* Same PDU with only its high byte cleared must be admitted.
         * Paired positive controls rule out rejection for a different
         * length, budget, role, current-group or alignment defect. */
        begin_case(bad[i].is_map ? "valid-future-map48-after-clear-high-bits"
                                 : "valid-future-param48-after-clear-high-bits");
        memcpy(normalized, bad[i].pdu, sizeof(normalized));
        normalized[bad[i].is_map ? 16 : 6] = 0;
        if (!init_t(&l, &old))
            return;
        CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
        receive_control(&l, normalized, bad[i].len, 0, &out);
        CHECK(out.went_down == 0);
        CHECK(out.deliver == 1);
        CHECK(l.down == 0);
        CHECK(l.pend_map.active == bad[i].is_map);
        CHECK(l.pend_param.active == !bad[i].is_map);
        check_profile(&l.reply_profile, &old);
        CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
        if (bad[i].is_map) {
            CHECK(l.pend_map.instant == 48);
            CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
            CHECK(tx.k == 1);
            CHECK(tx.ev.slot == 48);
            CHECK(tx.ev.t_ns == 16000000);
            CHECK(tx.n_apply == 1);
            CHECK(tx.apply[0].what == 2);
            CHECK(tx.apply[0].k == 1);
            CHECK(l.pend_map.active == 0);
            CHECK(l.down == 0);
            CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == -1);
            receive_empty(&l);
            CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
            CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == -1);
        } else {
            CHECK(l.pend_param.p.ref_slot == 48);
            CHECK(l.pend_param.k_ref == 1);
            /* Full offset12 apply transaction is checked above. */
        }
    }
}

/* Independent single-refusal bytes: SLE 7.1.4.6 table34, p98-99/PDF106-107.
 * TLV04 length8, count1, ID type0, repeat0 (no capabilities). Parser input
 * is the literal, never builder output. IDs are synthetic. */
static void check_rejection_wire(int admission, uint8_t expected_reason) {
    const uint8_t local[6] = {6, 5, 4, 3, 2, 1}, peer[6] = {1, 2, 3, 4, 5, 6};
    uint8_t expected[] = {0x11, 0, 6, 5, 4, 3, 2, 1, 4, 8, 1, 1, 2, 3, 4, 5, 6, 2};
    expected[17] = expected_reason;
    int reason = sle_reply_admission_reason(admission);
    CHECK(reason == expected_reason);
    sle_access_rsp_info_t rsp = {.count = 1};
    memcpy(rsp.unit[0].peer_id, peer, 6);
    rsp.unit[0].rsp_type = (uint8_t)reason;
    uint8_t out[64];
    memset(out, 0xa5, sizeof out);
    CHECK(sle_access_response_build(local, &rsp, out, sizeof out) == sizeof expected);
    CHECK(!memcmp(out, expected, sizeof expected));
    CHECK(out[sizeof expected] == 0xa5);
    CHECK(sle_access_response_build(local, &rsp, out, sizeof expected - 1) == 0);
    sle_bcast_pdu_t b;
    CHECK(sle_bcast_pdu_parse(expected, sizeof expected, &b) == SLE_ACC_OK);
    CHECK(b.present == 0x11 && !b.rsv0 && !b.rsv1 && !b.local_id_type);
    CHECK(!memcmp(b.local_id, local, 6) && b.n_tlv == 1);
    size_t n = 0;
    const uint8_t *v = sle_bcast_pdu_find_tlv(&b, 4, &n);
    CHECK(v && n == 8);
    if (!v || n != 8)
        return;
    CHECK(sle_access_rsp_info_parse(v, n, &rsp) == SLE_ACC_OK);
    CHECK(rsp.count == 1 && rsp.rsv == 0);
    CHECK(!memcmp(rsp.unit[0].peer_id, peer, 6));
    CHECK(rsp.unit[0].rsp_type == expected_reason && rsp.unit[0].peer_id_type == 0);
    CHECK(rsp.unit[0].repeat == 0 && !rsp.unit[0].has_capability);
    CHECK(sle_access_rsp_info_parse(v, n - 1, &rsp) == SLE_ACC_TRUNCATED);
}

/* Field projections of the two WS63 requests described in node 3's A1
 * decision. Other fields use the valid fixture; these are not raw-PDU replays. */
static void test_layered_admission(void) {
    for (unsigned request = 0; request < 2; ++request) {
        sle_tx_indication_t p = valid_profile();
        begin_case(request ? "WS63-request-2-fields" : "WS63-request-1-fields");
        p.first_second = 0;
        p.first_max_time_offset = p.second_max_time_offset = 100;
        p.group_period_slots = p.event_period_slots = 100;
        p.intra_event_gap_us = p.inter_event_gap_us = 125;
        p.first_pdu_max = p.second_pdu_max = 2047;
        p.first_pilot = p.second_pilot = 0;
        p.first_feedback = p.second_feedback = 0;
        /* 202 * 125 = 25250 us > 100 * 125 = 12500 us. */
        CHECK(sle_reply_standard_check(&p) == SLE_REPLY_ADMIT_CONFLICT);
        CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_CONFLICT);
        p.first_max_time_offset = p.second_max_time_offset = 40;
        /* 82 * 125 = 10250 us; the pilot configuration is unsupported. */
        CHECK(sle_reply_standard_check(&p) == SLE_REPLY_ADMIT_OK);
        CHECK(sle_reply_capability_check(&p, SLE_REPLY_BACKEND_PL)
              == SLE_REPLY_ADMIT_UNSUPPORTED_PILOT);
        p.first_second = 1;
        CHECK(sle_reply_capability_check(&p, SLE_REPLY_BACKEND_PL)
              == SLE_REPLY_ADMIT_UNSUPPORTED_PILOT);
        p.first_pilot = p.second_pilot = 3;
        CHECK(sle_reply_capability_check(&p, SLE_REPLY_BACKEND_PL)
              == SLE_REPLY_ADMIT_UNSUPPORTED_FEEDBACK);
        p.first_feedback = 26;
        p.second_feedback = 7;
        CHECK(sle_reply_capability_check(&p, SLE_REPLY_BACKEND_PL)
              == SLE_REPLY_ADMIT_UNSUPPORTED_PDU);
    }
    begin_case("standard-time-units-and-dynamic-period");
    sle_tx_indication_t p = valid_profile();
    p.first_max_time_offset = p.second_max_time_offset = 0;
    for (unsigned grid = 0; grid <= 4; ++grid) {
        /* Literal minimum periods for a 250 us event on 25..125 us grids. */
        static const uint16_t periods[] = {10, 5, 4, 3, 2};
        p.sched_slot = grid;
        p.event_period_slots = periods[grid];
        CHECK(sle_reply_standard_check(&p) == SLE_REPLY_ADMIT_OK);
        --p.event_period_slots;
        CHECK(sle_reply_standard_check(&p) == SLE_REPLY_ADMIT_CONFLICT);
    }
    p = valid_profile();
    p.event_period_slots = 0;
    CHECK(sle_reply_standard_check(&p) == SLE_REPLY_ADMIT_OK);
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL)
          == SLE_REPLY_ADMIT_UNSUPPORTED_SCHEDULE);
    p.event_period_slots = 400;
    p.group_period_slots = 0;
    CHECK(sle_reply_standard_check(&p) == SLE_REPLY_ADMIT_OK);
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL)
          == SLE_REPLY_ADMIT_UNSUPPORTED_SCHEDULE);
    p = valid_profile();
    p.event_count = 0;
    CHECK(sle_reply_standard_check(&p) == SLE_REPLY_ADMIT_OK);
    CHECK(sle_reply_capability_check(&p, SLE_REPLY_BACKEND_PL)
          == SLE_REPLY_ADMIT_UNSUPPORTED_SCHEDULE);

    begin_case("standard-encoding-range");
#define RANGE(field, value)                                                                        \
    do {                                                                                           \
        p = valid_profile();                                                                       \
        p.field = (value);                                                                         \
        CHECK(sle_reply_standard_check(&p) == SLE_REPLY_ADMIT_RANGE);                              \
    } while (0)
    RANGE(start_offset_us, 0x1000000);
    RANGE(peer_id_type, 7);
    RANGE(peer_id_type, 1);
    RANGE(sleep_clock_accuracy, 8);
    RANGE(rsv0, 1);
    RANGE(rsv1, 1);
    RANGE(first_frame_type, 14);
    RANGE(second_frame_type, 16);
    RANGE(first_crc_type, 2);
    RANGE(second_crc_type, 2);
    RANGE(first_feedback, 35);
    RANGE(second_feedback, 8);
    RANGE(first_bw, 3);
    RANGE(second_bw, 4);
    RANGE(first_pilot, 4);
    RANGE(second_pilot, 4);
    RANGE(second_lid, 0x1000000);
#undef RANGE
    CHECK(sle_reply_standard_check(NULL) == SLE_REPLY_ADMIT_RANGE);
    p = valid_profile();
    CHECK(sle_reply_capabilities((sle_reply_backend_t)99) == NULL);
    CHECK(sle_reply_admit_backend(&p, (sle_reply_backend_t)99) == SLE_REPLY_ADMIT_RANGE);

    begin_case("PL-255-byte-budget-and-limits");
    p.intra_event_gap_us = p.inter_event_gap_us = 125;
    p.first_pdu_max = p.second_pdu_max = 255;
    p.first_max_time_offset = p.second_max_time_offset = 40;
    p.group_period_slots = p.event_period_slots = 100;
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_OK);
    int64_t offset = -1, end = -1;
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 255, 0, 255, 0, &offset, &end)
          == 0);
    CHECK(offset == 2375000);
    CHECK(end == 4515000);
    CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 0, 1, 0, 1, &offset, &end) == 0);
    CHECK(offset == 250000);
    CHECK(end == 326000);
    CHECK(sle_reply_capabilities(SLE_REPLY_BACKEND_PL)->order_mask == 3);
    for (unsigned order = 0; order < 2; order++) {
        p.first_second = order;
        p.first_pdu_max = 19;
        p.second_pdu_max = 255;
        CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == 0);
        CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 19, 0, 255, 0, &offset, &end)
              == 0);
        CHECK(offset == 375000);
        CHECK(end == 2515000);
        CHECK(sle_reply_frame_budget_backend(&p, SLE_REPLY_BACKEND_PL, 20, 0, 0, 1, &offset, &end)
              == SLE_REPLY_ADMIT_PDU);
        CHECK(offset == 0 && end == 0);
    }
    p.first_pdu_max = 255;
    p.second_pdu_max = 256;
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_UNSUPPORTED_PDU);
    p.second_pdu_max = 255;
    p.first_pdu_max = 256;
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_UNSUPPORTED_PDU);
    p.first_pdu_max = 255;
    p.intra_event_gap_us = 1024;
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_OK);
    p.intra_event_gap_us = 1025;
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_UNSUPPORTED_GAP);
    p.intra_event_gap_us = 0;
    /* Parameter acceptance only: no claim of executable zero IFS. */
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_OK);
    p.intra_event_gap_us = 125;
    p.first_max_time_offset = 17;
    CHECK(sle_reply_capability_check(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_OK);
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_BUDGET);
    p = valid_profile();
    p.intra_event_gap_us = 125;
    CHECK(sle_reply_admit_backend(&p, SLE_REPLY_BACKEND_PL) == SLE_REPLY_ADMIT_OK);

    begin_case("PL-backend-survives-install-and-update");
    sle_conn_sched_t sched;
    sle_link_t l;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    CHECK(sle_conn_sched_init(&sched, 0, &p) == 0);
    sle_link_init(&l, SLE_LINK_ROLE_T, &sched, p.first_crc_init);
    CHECK(sle_link_t_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL) == 0);
    CHECK(l.reply_backend == SLE_REPLY_BACKEND_PL);
    CHECK(sle_link_reply_frame_budget(&l, 64, 0, 64, 0) == 0);
    CHECK(l.reply_backend == SLE_REPLY_BACKEND_PL);
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    uint8_t update[sizeof(valid_update)];
    memcpy(update, valid_update, sizeof(update));
    update[11] = 125;
    update[12] = 0;
    receive_control(&l, update, sizeof(update), 0, &out);
    CHECK(out.went_down == 0);
    CHECK(l.pend_param.active == 1);
    CHECK(sle_reply_gate_take(&l.reply_gate,l.last_k,l.last_k) == 0);
    advance_old_reference(&l);
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(tx.n_apply == 1);
    CHECK(l.s.period_slots == 480);
    CHECK(l.reply_backend == SLE_REPLY_BACKEND_PL);
    CHECK(sle_link_reply_frame_budget(&l, 64, 0, 64, 0) == 0);

    begin_case("air-reason-engineering-mapping");
    CHECK(sle_reply_admission_reason(SLE_REPLY_ADMIT_OK) == 0);
    CHECK(sle_reply_admission_reason(SLE_REPLY_ADMIT_CONFLICT) == 3);
    CHECK(sle_reply_admission_reason(SLE_REPLY_ADMIT_RANGE) == 3);
    check_rejection_wire(SLE_REPLY_ADMIT_CONFLICT, 3);
    check_rejection_wire(SLE_REPLY_ADMIT_RANGE, 3);
    static const int resource[] = {SLE_REPLY_ADMIT_UNSUPPORTED_ORDER,
                                   SLE_REPLY_ADMIT_UNSUPPORTED_PHY,
                                   SLE_REPLY_ADMIT_UNSUPPORTED_PILOT,
                                   SLE_REPLY_ADMIT_UNSUPPORTED_FEEDBACK,
                                   SLE_REPLY_ADMIT_UNSUPPORTED_SCHEDULE,
                                   SLE_REPLY_ADMIT_UNSUPPORTED_PDU,
                                   SLE_REPLY_ADMIT_UNSUPPORTED_GAP,
                                   SLE_REPLY_ADMIT_BUDGET,
                                   SLE_REPLY_ADMIT_PIPELINE};
    for (size_t i = 0; i < COUNT(resource); ++i) {
        CHECK(sle_reply_admission_reason(resource[i]) == 2);
        check_rejection_wire(resource[i], 2);
    }
    CHECK(sle_reply_admission_reason(SLE_REPLY_ADMIT_STATE) == -1);
    CHECK(sle_reply_admission_reason(999) == -1);
}

static void test_phy_update_wrap(int rx_no_pilot) {
    /* Start 500 slots before the 30-bit clock wraps. The indicated slot 1
     * lies between events 1 and 2. Only event 2 may use the new sync. */
    uint8_t indication[] = {0x18, 0, 8, 0x11, 0xa5, 0xda, 1, 1, 0, 0, 0};
    sle_tx_indication_t p = valid_profile(), expected;
    sle_conn_sched_t sched;
    sle_link_t l;
    sle_link_tx_t tx;
    sle_link_rx_out_t rx;
    begin_case(rx_no_pilot ? "retained-directional-pilots-wrap" : "retained-PHY-instant-wrap");
    if (rx_no_pilot)
        indication[4] = 0xb5;
    p.base_slot = 0x40000000u - 500;
    p.first_bw = p.second_bw = 1;
    p.intra_event_gap_us = 125;
    CHECK(sle_conn_sched_init(&sched, 0, &p) == 0);
    sle_link_init(&l, SLE_LINK_ROLE_T, &sched, p.first_crc_init);
    CHECK(sle_link_t_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL) == 0);
    sle_link_enable_phy_indications(&l, 1, rx_no_pilot);
    CHECK((l.proc.local.features[2] & 0x50) == 0x50);
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(!sle_link_lmac_second_prepare(&l,&tx));
    receive_control(&l, indication, sizeof(indication), 0, &rx);
    CHECK(rx.deliver && !rx.went_down && l.phy_pending && !l.cq_len);
    CHECK(!sle_link_lmac_second_complete(&l,&tx,&rx));
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(tx.k == 1 && tx.ev.slot == 0x40000000u - 100 && !tx.n_apply);
    check_profile(&l.reply_profile, &p);
    CHECK(!sle_link_lmac_second_prepare(&l,&tx));
    receive_control(&l, indication, sizeof(indication), 1, &rx);
    /* PL has already staged this event's reply. The queued refusal survives
     * the PHY update and goes out on the next event. */
    CHECK(l.proc.last.reject_reason == 0x19 && l.cq_len == 1);
    CHECK(!sle_link_lmac_second_complete(&l,&tx,&rx) && tx.empty);
    CHECK(sle_link_t_listen(&l, 0, 0, &tx) == 0);
    CHECK(tx.k == 2 && tx.ev.slot == 300 && tx.n_apply == 1 && tx.apply[0].what == 3);
    CHECK(!l.phy_pending && l.s.sync32 != sched.sync32 && l.s.t0_ns == sched.t0_ns);
    expected = p;
    expected.first_frame_type = expected.second_frame_type = 1;
    expected.first_pilot = rx_no_pilot ? 3 : 2;
    expected.second_pilot = 2;
    check_profile(&l.reply_profile, &expected);
    CHECK(!sle_link_lmac_second_prepare(&l,&tx));
    receive_empty(&l);
    CHECK(!sle_link_lmac_second_complete(&l,&tx,&(sle_link_rx_out_t){0}));
    const uint8_t refused[] = {3, 0, 3, 0x18, 0, 0x19};
    CHECK(!tx.empty && tx.len == sizeof(refused) && !memcmp(tx.data, refused, sizeof(refused)));
}

int main(void) {
    test_phy_update_wrap(0);
    test_phy_update_wrap(1);
    test_layered_admission();
    test_profile_fields();
    test_frame_budget();
    test_budget_edges();
    test_profile_install();
    test_valid_update();
    test_invalid_updates();
    test_control_whitelist();
    test_pending_conflicts();
    test_update_offset_exact();
    test_apply_revalidation();
    test_old_tail_gap_update();
    test_raw_instant_high_bits();
    printf("reply_admission: cases=%u checks=%u failures=%u\n", cases, checks, failures);
    return failures ? 1 : 0;
}
