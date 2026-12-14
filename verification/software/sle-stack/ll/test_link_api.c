/* SPDX-License-Identifier: AGPL-3.0-only */
/* Public link API contract and the lifetimes it reports. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "trace_receipt.h"

static int checks, failures;
#define CHECK(x)                                                                                   \
    do {                                                                                           \
        ++checks;                                                                                  \
        if (!(x)) {                                                                                \
            ++failures;                                                                            \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x);                                \
        }                                                                                          \
    } while (0)

static void sched(sle_conn_sched_t *s) {
    static const uint8_t map[10] = {0xfe, 0xff, 0xbf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x3f};
    memset(s, 0, sizeof(*s));
    s->t0_ns = 1000000000LL;
    s->base_slot = 1000;
    s->period_slots = 100;
    s->slot_ns = 125000;
    s->lid = 0x66a275;
    s->sync32 = sle_sync32_from_lid(s->lid);
    s->n_used = sle_hop_map_used(map, 10, s->used);
    s->intra_gap_ns = 125000;
    s->timeout_ms = 600000;
}

/* Compare values, not padding: structure assignment need not copy padding. */
static int same_sched(const sle_conn_sched_t *a, const sle_conn_sched_t *b) {
    return a->t0_ns == b->t0_ns && a->base_slot == b->base_slot
           && a->period_slots == b->period_slots && a->slot_ns == b->slot_ns
           && a->sync32 == b->sync32 && a->lid == b->lid && a->n_used == b->n_used
           && !memcmp(a->used, b->used, sizeof(a->used)) && a->intra_gap_ns == b->intra_gap_ns
           && a->timeout_ms == b->timeout_ms;
}

static void ack(sle_link_t *l, uint8_t expected) {
    sle_link_rx_t rx = {0};
    sle_link_rx_out_t out;
    rx.kind = SLE_RX_OK;
    rx.empty = 1;
    rx.nesn = expected;
    trace_receive(l, &rx, &out);
    CHECK(out.acked);
}

static void test_queue_lifetime(void) {
    sle_conn_sched_t s;
    sle_link_t *l = calloc(1, sizeof(*l));
    sle_link_tx_t tx;
    uint8_t data[SLE_LINK_QUEUE_MAX + 8];
    sched(&s);
    CHECK(l != NULL);
    if (!l)
        return;
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0x123456);
    CHECK(sle_link_idle(l) && !sle_link_ready_for_rx(l));
    for (unsigned i = 0; i < SLE_LINK_QUEUE_MAX; ++i) {
        data[i] = (uint8_t)i;
        CHECK(sle_link_push(l, SLE_PTYPE_DATA, &data[i], 1) == 0);
    }
    CHECK(sle_link_data_queued(l) == SLE_LINK_QUEUE_MAX);
    CHECK(sle_link_buffer_referenced(l, &data[0]));
    CHECK(sle_link_buffer_referenced(l, &data[SLE_LINK_QUEUE_MAX - 1]));
    CHECK(sle_link_g_prepare(l, 0, 0, &tx) == 0 && tx.data == &data[0]);
    CHECK(sle_link_ready_for_rx(l) && sle_link_rx_header_allowed(l));
    CHECK(sle_link_data_queued(l) == SLE_LINK_QUEUE_MAX - 1 && !sle_link_idle(l));
    CHECK(sle_link_buffer_referenced(l, &data[0]));
    CHECK(sle_link_g_prepare(l, 0, 0, &tx) == 0 && tx.retx && tx.data == &data[0]);
    CHECK(sle_link_buffer_referenced(l, &data[0]));
    ack(l, 1);
    CHECK(!sle_link_buffer_referenced(l, &data[0]));
    for (unsigned i = 1; i <= 7; ++i) {
        CHECK(sle_link_g_prepare(l, 0, 0, &tx) == 0 && tx.data == &data[i]);
        ack(l, (uint8_t)(tx.sn ^ 1u));
    }
    for (unsigned i = SLE_LINK_QUEUE_MAX; i < SLE_LINK_QUEUE_MAX + 8; ++i)
        CHECK(sle_link_push(l, SLE_PTYPE_DATA, &data[i], 1) == 0);
    CHECK(sle_link_data_queued(l) == SLE_LINK_QUEUE_MAX);
    CHECK(!sle_link_buffer_referenced(l, &data[7]));
    CHECK(sle_link_buffer_referenced(l, &data[SLE_LINK_QUEUE_MAX + 7]));
    CHECK(!sle_link_buffer_referenced(l, NULL));
    /* Generated control is sent first, while its inline bytes never borrow data. */
    {
        uint8_t map[10] = {0};
        map[1] = 3;
        CHECK(sle_link_hopmap_update(l, map, 5000) == 0);
        CHECK(sle_link_g_prepare(l, 0, 0, &tx) == 0 && tx.ptype == SLE_PTYPE_CTRL);
        CHECK(!sle_link_buffer_referenced(l, tx.data));
        CHECK(sle_link_data_queued(l) == SLE_LINK_QUEUE_MAX);
        ack(l, (uint8_t)(tx.sn ^ 1u));
        CHECK(sle_link_g_prepare(l, 0, 0, &tx) == 0 && tx.data == &data[8]);
    }
    free(l);
}

static void test_gate_and_clock(void) {
    sle_conn_sched_t s, copy;
    sle_link_t *t = calloc(1, sizeof(*t));
    sle_link_t *g = calloc(1, sizeof(*g));
    sle_link_tx_t tx;
    sle_link_rx_t rx = {0};
    sle_link_rx_out_t out;
    sched(&s);
    CHECK(t && g);
    if (!t || !g) {
        free(t);
        free(g);
        return;
    }
    sle_link_init(t, SLE_LINK_ROLE_T, &s, 0x123456);
    sle_link_init(g, SLE_LINK_ROLE_G, &s, 0x123456);
    CHECK(!sle_link_rx_header_allowed(t) && sle_link_last_event(t) == -1);
    CHECK(sle_link_t_listen(t, 0, 0, &tx) == 0);
    CHECK(sle_link_last_event(t) == 0 && sle_link_rx_header_allowed(t));
    /* Wrong event identity must be visible through the public query. */
    t->reply_gate.event++;
    CHECK(!sle_link_rx_header_allowed(t)); /* wrong event identity */
    t->reply_gate.event--;
    rx.kind = SLE_RX_HDRFAIL;
    trace_receive(t, &rx, &out);
    CHECK(!sle_link_rx_header_allowed(t)); /* closed group */
    CHECK(sle_link_t_listen(t, 0, 0, &tx) == 0);
    CHECK(sle_link_rx_header_allowed(t));
    rx.kind = SLE_RX_OK;
    rx.empty = 1;
    trace_receive(t, &rx, &out);
    CHECK(!sle_link_rx_header_allowed(g));
    CHECK(sle_link_g_prepare(g, 0, 0, &tx) == 0 && sle_link_rx_header_allowed(g));
    CHECK(!sle_link_rx_duplicate(g, 0) && sle_link_rx_duplicate(g, 1));
    rx.empty = 0;
    rx.sn = 0;
    rx.data = (const uint8_t *)"x";
    rx.len = 1;
    trace_receive(g, &rx, &out);
    CHECK(out.deliver && sle_link_rx_duplicate(g, 0) && !sle_link_rx_duplicate(g, 1));
    sle_link_get_schedule(g, &copy);
    CHECK(same_sched(&copy, &s) && sle_link_crc_init(g) == 0x123456);
    sle_link_adjust_anchor(g, 2500);
    CHECK(same_sched(&copy, &s)); /* earlier copy is not a view into the link */
    sle_link_get_schedule(g, &copy);
    CHECK(copy.t0_ns == s.t0_ns + 2500 && g->last_t_ns == s.t0_ns);
    sle_link_adjust_anchor(g, -4000);
    sle_link_get_schedule(g, &copy);
    CHECK(copy.t0_ns == s.t0_ns - 1500);
    CHECK(g->last_valid_ns == s.t0_ns && sle_link_last_event(g) == 0);
    CHECK(sle_link_g_prepare(g, 0, 0, &tx) == 0 && tx.ev.t_ns == s.t0_ns + 12500000 - 1500);
    CHECK(sle_link_disconnect(g, 0x13) == 0 && !sle_link_idle(g));
    CHECK(sle_link_data_queued(g) == 0);
    CHECK(sle_link_g_prepare(g, 0, 0, &tx) == 0 && tx.ptype == SLE_PTYPE_CTRL);
    ack(g, (uint8_t)(tx.sn ^ 1u));
    CHECK(sle_link_is_down(g) && sle_link_down_reason(g) == 0x13);
    CHECK(sle_link_idle(g) && !sle_link_ready_for_rx(g) && !sle_link_rx_header_allowed(g));
    free(t);
    free(g);
}

static void test_schedule_update_snapshot(void) {
    sle_conn_sched_t s, before, after;
    sle_link_t *g = calloc(1, sizeof(*g));
    sle_link_tx_t tx;
    sle_param_update_t p = {0};
    sched(&s);
    CHECK(g != NULL);
    if (!g)
        return;
    sle_link_init(g, SLE_LINK_ROLE_G, &s, 0x123456);
    sle_link_get_schedule(g, &before);
    p.ref_slot = 1300; /* event 3 under the old segment */
    p.offset_slots = 6;
    p.period_slots = 60;
    p.intra_gap_us = 150;
    p.timeout_10ms = 100;
    p.sched_slot = 4;
    CHECK(sle_link_param_update(g, &p) == 0);
    CHECK(!sle_link_idle(g) && sle_link_data_queued(g) == 0); /* pending control only */
    for (int k = 0; k <= 3; ++k) {
        CHECK(sle_link_g_prepare(g, 0, 0, &tx) == 0 && tx.k == k);
        CHECK(tx.n_apply == 0);
    }
    sle_link_get_schedule(g, &after);
    CHECK(same_sched(&before, &after));
    CHECK(sle_link_g_prepare(g, 0, 0, &tx) == 0 && tx.k == 4);
    CHECK(tx.n_apply == 1 && tx.apply[0].what == 1);
    sle_link_get_schedule(g, &after);
    CHECK(after.t0_ns == s.t0_ns + 3 * 12500000LL + 6 * 125000LL);
    CHECK(after.base_slot == 1306 && after.period_slots == 60 && after.intra_gap_ns == 150000
          && after.timeout_ms == 1000);
    CHECK(tx.ev.t_ns == after.t0_ns && tx.ev.slot == after.base_slot);
    CHECK(same_sched(&before, &s)); /* previous snapshot kept its original values */
    CHECK(!same_sched(&before, &after));
    free(g);
}

static void test_reply_budget(void) {
    sle_conn_sched_t s;
    sle_link_t *l = calloc(1, sizeof(*l));
    sle_tx_indication_t p = {0};
    sched(&s);
    CHECK(l != NULL);
    if (!l)
        return;
    sle_link_init(l, SLE_LINK_ROLE_T, &s, 0x55aa33);
    p.group_period_slots = p.event_period_slots = 400;
    p.intra_event_gap_us = 125;
    p.event_count = p.first_second = 1;
    p.first_pilot = p.second_pilot = 3;
    p.first_feedback = 26;
    p.second_feedback = 7;
    p.sched_slot = 4;
    p.first_lid = p.second_lid = 0x123456;
    p.first_pdu_max = p.second_pdu_max = 64;
    p.first_max_time_offset = p.second_max_time_offset = 64;
    p.first_crc_init = p.second_crc_init = 0x55aa33;
    p.timeout_10ms = 100;
    p.hop_map[0] = 0x06;
    p.hop_map_len = 10;
    l->reply_profile = p;
    l->reply_backend = SLE_REPLY_BACKEND_PL;
    CHECK(sle_link_first_pdu_max(l) == 64);
    CHECK(sle_link_reply_frame_budget(l, 65, 0, 64, 0) == SLE_REPLY_ADMIT_PDU);
    CHECK(sle_link_reply_frame_budget(l, 0, 1, 64, 0) == SLE_REPLY_ADMIT_OK);
    free(l);
}

static void test_down_with_outstanding(void) {
    sle_conn_sched_t s;
    sle_link_t *l = calloc(1, sizeof(*l));
    sle_link_tx_t tx;
    sle_link_rx_t rx = {0};
    sle_link_rx_out_t out;
    uint8_t payload = 0x42, disc[7];
    sched(&s);
    CHECK(l != NULL);
    if (!l)
        return;
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0);
    CHECK(sle_link_push(l, SLE_PTYPE_DATA, &payload, 1) == 0);
    CHECK(sle_link_g_prepare(l, 0, 0, &tx) == 0 && tx.data == &payload);
    CHECK(sle_ctrl_disconnect_build(s.lid, 0x13, disc, sizeof(disc)) == sizeof(disc));
    rx.kind = SLE_RX_OK;
    rx.ptype = SLE_PTYPE_CTRL;
    rx.data = disc;
    rx.len = sizeof(disc);
    rx.nesn = tx.sn; /* no ACK for our outstanding payload */
    trace_receive(l, &rx, &out);
    CHECK(out.went_down && sle_link_is_down(l) && !sle_link_idle(l));
    CHECK(sle_link_buffer_referenced(l, &payload) && sle_link_data_queued(l) == 0);
    free(l);
}

int main(void) {
    test_queue_lifetime();
    test_gate_and_clock();
    test_schedule_update_snapshot();
    test_reply_budget();
    test_down_with_outstanding();
    printf("test_link_api: %d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
