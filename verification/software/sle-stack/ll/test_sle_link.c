/* SPDX-License-Identifier: AGPL-3.0-only */
/* test_sle_link.c - Link model tests.
 *
 * 1. LMAC receipt and link edge cases (loss, duplicates, stale ack, bad body,
 *    late host, supervision, instants, parameter update boundaries).
 * 2. Control PDU codecs with hand-computed byte vectors.
 * 3. Regression against the WS63 recording (test_access_vectors.h):
 *    empty-frame SN convention and SN/NESN evolution between consecutive
 *    recorded events.
 * 4. Ordered LMAC offers, control procedures and profile updates.
 */
#include <inttypes.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "trace_receipt.h"
#include "test_access_vectors.h"

static int fails, checks;
#define CHECK(c)                                                                                   \
    do {                                                                                           \
        checks++;                                                                                  \
        if (!(c)) {                                                                                \
            fails++;                                                                               \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #c);                           \
        }                                                                                          \
    } while (0)

static const uint8_t MAP_ALL[10] = {0xfe, 0xff, 0xbf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x3f};
#define LID 0x66A275u
#define PERIOD_NS 12500000LL

static void make_sched(sle_conn_sched_t *s, uint32_t base_slot, uint32_t timeout_10ms) {
    memset(s, 0, sizeof(*s));
    s->t0_ns = 1000000000LL;
    s->base_slot = base_slot;
    s->period_slots = 100;
    s->slot_ns = 125000;
    s->lid = LID;
    s->sync32 = sle_sync32_from_lid(LID);
    s->n_used = sle_hop_map_used(MAP_ALL, 10, s->used);
    s->intra_gap_ns = 125000;
    s->timeout_ms = timeout_10ms * 10u;
}

static sle_link_rx_t
reply(sle_rx_kind_t kind, int empty, int sn, int nesn, const uint8_t *d, int n) {
    sle_link_rx_t r;
    memset(&r, 0, sizeof r);
    r.kind = kind;
    r.empty = (uint8_t)empty;
    r.sn = (uint8_t)sn;
    r.nesn = (uint8_t)nesn;
    r.ptype = SLE_PTYPE_DATA;
    r.data = d;
    r.len = (uint16_t)n;
    return r;
}

/* Prepare the next consecutive event. */
static int next(sle_link_t *l, sle_link_tx_t *tx) {
    return sle_link_g_prepare(l, 0, 0, tx);
}

static void test_ctrl_codecs(void) {
    uint8_t b[32], map[10];
    uint32_t lid, instant;
    uint8_t reason;
    static const uint8_t disc[] = {0x1e, 0x00, 0x04, 0x75, 0xa2, 0x66, 0x13};
    CHECK(sle_ctrl_disconnect_build(LID, 0x13, b, sizeof b) == 7 && !memcmp(b, disc, 7));
    CHECK(sle_ctrl_disconnect_parse(b, 7, &lid, &reason) == 0 && lid == LID && reason == 0x13);
    CHECK(sle_ctrl_disconnect_parse(b, 6, &lid, &reason) < 0);

    static const uint8_t hm[] = {0x13,
                                 0x00,
                                 0x0e,
                                 0xfe,
                                 0xff,
                                 0xbf,
                                 0xff,
                                 0xff,
                                 0xff,
                                 0xff,
                                 0xff,
                                 0xff,
                                 0x3f,
                                 0x78,
                                 0x56,
                                 0x34,
                                 0x12};
    CHECK(sle_ctrl_hopmap_build(MAP_ALL, 0x12345678u, b, sizeof b) == 17 && !memcmp(b, hm, 17));
    CHECK(sle_ctrl_hopmap_parse(b, 17, map, &instant) == 0 && instant == 0x12345678u
          && !memcmp(map, MAP_ALL, 10));

    /* Table 75 fields in order, LSB-first; last byte: sched 4 (3 bits) | first_second 1 << 3. */
    sle_param_update_t p = {2400, 6, 200, 150, 0x0102, 7, 100, 4, 1}, q;
    static const uint8_t pu[] = {0x3a, 0x00, 0x11, 0x60, 0x09, 0x00, 0x00, 0x06, 0x00, 0xc8,
                                 0x00, 0x96, 0x00, 0x02, 0x01, 0x07, 0x00, 0x64, 0x00, 0x0c};
    CHECK(sle_ctrl_param_update_build(&p, b, sizeof b) == 20 && !memcmp(b, pu, 20));
    CHECK(sle_ctrl_param_update_parse(b, 20, &q) == 0 && q.ref_slot == p.ref_slot
          && q.offset_slots == p.offset_slots && q.period_slots == p.period_slots
          && q.intra_gap_us == p.intra_gap_us && q.inter_gap_us == p.inter_gap_us
          && q.latency_groups == p.latency_groups && q.timeout_10ms == p.timeout_10ms
          && q.sched_slot == p.sched_slot && q.first_second == p.first_second);
    b[19] |= 0x10; /* reserved bit set */
    CHECK(sle_ctrl_param_update_parse(b, 20, &q) < 0);
    CHECK(sle_ctrl_param_update_build(&p, b, 19) == 0);
}

static void test_loss_dup_stale(void) {
    sle_conn_sched_t s;
    sle_link_t *l = calloc(1, sizeof *l);
    sle_link_tx_t tx;
    sle_link_rx_out_t o;
    static const uint8_t objects[] = {1, 2, 3}, event[] = {4}, pd[] = {9, 9};
    make_sched(&s, 1000, 508);
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0x4C6E);
    sle_link_push(l, 0, objects, 3);
    sle_link_push(l, 0, event, 1);

    CHECK(next(l, &tx) == 0 && tx.k == 0 && !tx.empty && tx.sn == 0 && tx.flow == 1 && !tx.retx);
    sle_link_rx_t r = reply(SLE_RX_NONE, 1, 0, 0, NULL, 0);
    trace_receive(l, &r, &o); /* lost reply */
    CHECK(!o.acked);
    CHECK(next(l, &tx) == 0 && tx.k == 1 && tx.sn == 0 && tx.len == 3 && tx.retx);
    r = reply(SLE_RX_HDRFAIL, 1, 0, 1, NULL, 0); /* header CRC failed: ignored */
    trace_receive(l, &r, &o);
    CHECK(!o.acked && l->last_valid_ns == s.t0_ns);
    CHECK(next(l, &tx) == 0 && tx.sn == 0 && tx.retx);
    r = reply(SLE_RX_OK, 1, 1, 0, NULL, 0); /* stale ack (NESN == our SN) */
    trace_receive(l, &r, &o);
    CHECK(!o.acked && l->last_valid_ns == tx.ev.t_ns);
    CHECK(next(l, &tx) == 0 && tx.sn == 0 && tx.retx);
    r = reply(SLE_RX_OK, 0, 0, 1, pd, 2); /* ack + peer data */
    trace_receive(l, &r, &o);
    CHECK(o.acked && o.acked_sn == 0 && o.deliver && o.len == 2);
    CHECK(next(l, &tx) == 0 && tx.sn == 1 && tx.len == 1 && tx.nesn == 1 && tx.flow == 0
          && !tx.retx);
    r = reply(SLE_RX_OK, 0, 0, 1, pd, 2); /* peer lost our ack: repeats SN 0 */
    trace_receive(l, &r, &o);
    CHECK(o.dup && !o.deliver && !o.acked);
    CHECK(next(l, &tx) == 0 && tx.sn == 1 && tx.retx && tx.nesn == 1);
    r = reply(SLE_RX_BODYFAIL, 0, 1, 0, NULL, 5); /* ack in header, body lost */
    trace_receive(l, &r, &o);
    CHECK(o.acked && o.badbody && !o.deliver);
    CHECK(next(l, &tx) == 0 && tx.empty && tx.sn == 0 && tx.nesn == 1 && tx.len == 0);
    CHECK(l->n_retx == 4 && l->n_dup == 1 && l->n_badbody == 1 && l->n_deliver == 1);
    free(l);
}

static void test_late_and_timeout(void) {
    sle_conn_sched_t s;
    sle_link_t *l = calloc(1, sizeof *l);
    sle_link_tx_t tx;
    make_sched(&s, 1000, 5); /* 50 ms supervision */
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0);
    /* preamble of event 3 starts at t0 + 3*12.5 ms - 10 us */
    sle_time_ns_t pre3 = s.t0_ns + 3 * PERIOD_NS - SLE_PREAMBLE_NS;
    CHECK(sle_link_g_prepare(l, pre3 - 5000, 5000, &tx) == 0 && tx.k == 3); /* lead counts */
    CHECK(sle_link_g_prepare(l, pre3, 0, &tx) == 0 && tx.k == 4); /* never the same event */
    /* supervision: event 4 at exactly t0 + 50 ms was allowed, event 5 is not */
    CHECK(tx.ev.t_ns - s.t0_ns == 4 * PERIOD_NS);
    CHECK(next(l, &tx) == 1 && tx.down && l->down_reason == SLE_LINK_REASON_TIMEOUT);
    CHECK(next(l, &tx) == 1);
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0);
    CHECK(sle_link_g_prepare(l, pre3 + 1, 0, &tx) == 0 && tx.k == 4); /* 1 ns late: skip 0..3 */
    free(l);
}

static void test_hopmap_instant(void) {
    sle_conn_sched_t s;
    sle_link_t *l = calloc(1, sizeof *l);
    sle_link_tx_t tx;
    uint8_t few[10] = {0};
    few[1] = 0x0f; /* RF 8..11 -> 4 channels */
    make_sched(&s, 1000, 508);
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0);
    CHECK(next(l, &tx) == 0 && tx.ev.slot == 1000);
    uint8_t one[10] = {0};
    one[1] = 0x01;
    CHECK(sle_link_hopmap_update(l, one, 1500) < 0);  /* < 2 channels */
    CHECK(sle_link_hopmap_update(l, few, 1000) < 0);  /* instant passed */
    CHECK(sle_link_hopmap_update(l, few, 1350) == 0); /* between slots 1300/1400 */
    CHECK(sle_link_hopmap_update(l, few, 1600) < 0);  /* one pending */
    for (int k = 1; k <= 3; k++) {
        CHECK(next(l, &tx) == 0 && tx.n_apply == 0);
    }
    CHECK(next(l, &tx) == 0 && tx.k == 4 && tx.n_apply == 1 && tx.apply[0].what == 2
          && tx.apply[0].k == 4 && tx.ev.mhz >= 2410 && tx.ev.mhz <= 2413);
    for (int k = 0; k < 50; k++) {
        next(l, &tx);
        CHECK(tx.ev.mhz >= 2410 && tx.ev.mhz <= 2413);
    }
    /* instant exactly on an event slot, applied while events are skipped */
    uint32_t cur = tx.ev.slot;
    CHECK(sle_link_hopmap_update(l, MAP_ALL, (cur + 300) & SLE_SLOT_MASK) == 0);
    sle_time_ns_t late = tx.ev.t_ns + 5 * PERIOD_NS;
    CHECK(sle_link_g_prepare(l, late, 0, &tx) == 0 && tx.k == l->last_k && tx.n_apply == 1
          && tx.apply[0].k == tx.k - 3);
    free(l);
}

static void test_param_update(void) {
    sle_conn_sched_t s;
    sle_link_t *l = calloc(1, sizeof *l);
    sle_link_tx_t tx;
    make_sched(&s, 1000, 508);
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0);
    next(l, &tx); /* k=0, slot 1000 */
    sle_param_update_t p = {1450, 6, 60, 150, 0, 0, 100, 4, 0};
    CHECK(sle_link_param_update(l, &p) < 0); /* not an event slot */
    p.ref_slot = 1000;
    CHECK(sle_link_param_update(l, &p) < 0); /* ref already used */
    p.ref_slot = 1500;
    p.offset_slots = 0;
    CHECK(sle_link_param_update(l, &p) < 0);
    p.offset_slots = 6;
    p.sched_slot = 5;
    CHECK(sle_link_param_update(l, &p) < 0);
    p.sched_slot = 4;
    CHECK(sle_link_param_update(l, &p) == 0); /* k_ref = 5 */
    CHECK(sle_link_param_update(l, &p) < 0);  /* pending */
    sle_time_ns_t t5 = s.t0_ns + 5 * PERIOD_NS;
    for (int k = 1; k <= 5; k++)
        next(l, &tx);
    CHECK(tx.k == 5 && tx.ev.slot == 1500 && tx.ev.t_ns == t5 && tx.n_apply == 0);
    CHECK(next(l, &tx) == 0 && tx.k == 6 && tx.n_apply == 1 && tx.apply[0].what == 1
          && tx.apply[0].k == 6 && tx.ev.slot == 1506 && tx.ev.t_ns == t5 + 6 * 125000);
    CHECK(next(l, &tx) == 0 && tx.ev.slot == 1566 && tx.ev.t_ns == t5 + 66 * 125000);
    CHECK(l->s.timeout_ms == 1000);
    /* slot length change: numbering restarts at 0 at the instant */
    uint32_t ref = (tx.ev.slot + 60) & SLE_SLOT_MASK;
    sle_param_update_t p2 = {ref, 3, 50, 150, 0, 0, 508, 3, 0};
    CHECK(sle_link_param_update(l, &p2) == 0);
    next(l, &tx);
    sle_time_ns_t tref = tx.ev.t_ns;
    CHECK(next(l, &tx) == 0 && tx.n_apply == 1 && tx.ev.slot == 0 && tx.ev.white_seed == 0x40
          && tx.ev.t_ns == tref + 3 * 125000);
    CHECK(next(l, &tx) == 0 && tx.ev.slot == 50 && tx.ev.t_ns == tref + 3 * 125000 + 50 * 100000);
    free(l);
}

static void test_disconnect_and_wrap(void) {
    sle_conn_sched_t s;
    sle_link_t *l = calloc(1, sizeof *l);
    sle_link_tx_t tx;
    sle_link_rx_out_t o;
    make_sched(&s, SLE_SLOT_MASK - 150, 508); /* wraps after event 1 */
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0);
    next(l, &tx);
    CHECK(tx.ev.slot == SLE_SLOT_MASK - 150);
    next(l, &tx);
    CHECK(tx.ev.slot == SLE_SLOT_MASK - 50);
    next(l, &tx);
    CHECK(tx.ev.slot == 49 && tx.ev.white_seed == (0x40 | 49));
    CHECK(sle_link_hopmap_update(l, MAP_ALL, SLE_SLOT_MASK - 10) < 0); /* behind, across wrap */
    CHECK(sle_link_hopmap_update(l, MAP_ALL, 200) == 0);
    sle_link_disconnect(l, 0x13);
    next(l, &tx); /* hop map PDU */
    sle_link_rx_t r = reply(SLE_RX_OK, 1, 0, 1, NULL, 0);
    trace_receive(l, &r, &o);
    CHECK(o.acked && !l->down);
    next(l, &tx);
    CHECK(tx.ptype == SLE_PTYPE_CTRL && tx.len == 7 && tx.data[0] == 0x1e && tx.sn == 1);
    r = reply(SLE_RX_OK, 1, 0, 0, NULL, 0);
    trace_receive(l, &r, &o);
    CHECK(o.acked && o.went_down && l->down && l->down_reason == 0x13);
    CHECK(next(l, &tx) == 1);

    /* peer-initiated disconnect */
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0);
    next(l, &tx);
    uint8_t d[8];
    sle_ctrl_disconnect_build(LID, 0x16, d, sizeof d);
    r = reply(SLE_RX_OK, 0, 0, 0, d, 7);
    r.ptype = SLE_PTYPE_CTRL;
    trace_receive(l, &r, &o);
    CHECK(o.deliver && o.went_down && l->down_reason == 0x16);
    free(l);
}

static void test_t_instant_passed(void) {
    sle_conn_sched_t s;
    sle_link_t *t = calloc(1, sizeof *t);
    sle_link_tx_t tx;
    sle_link_rx_out_t o;
    uint8_t d[24];
    make_sched(&s, 1000, 508);
    sle_link_init(t, SLE_LINK_ROLE_T, &s, 0);
    for (int k = 0; k < 3; k++)
        sle_link_t_listen(t, 0, 0, &tx);                          /* k=2, slot 1200 */
    CHECK(sle_reply_gate_take(&t->reply_gate,t->last_k,t->last_k) == -1);
    size_t n = sle_ctrl_hopmap_build(MAP_ALL, 1300, d, sizeof d); /* next event: still valid */
    sle_link_rx_t r = reply(SLE_RX_OK, 0, 0, 0, d, (int)n);
    r.ptype = SLE_PTYPE_CTRL;
    trace_receive(t, &r, &o);
    CHECK(o.deliver && !t->down && t->pend_map.active);
    CHECK(!sle_reply_gate_take(&t->reply_gate,t->last_k,t->last_k) && t->arq.rx_nesn == 1);
    sle_link_t_listen(t, 0, 0, &tx); /* k=3, applies */
    CHECK(tx.n_apply == 1 && tx.apply[0].k == 3);
    n = sle_ctrl_hopmap_build(MAP_ALL, 1300, d, sizeof d); /* now in the past */
    r = reply(SLE_RX_OK, 0, 1, 0, d, (int)n);
    r.ptype = SLE_PTYPE_CTRL;
    trace_receive(t, &r, &o);
    CHECK(t->down && t->down_reason == SLE_LINK_REASON_INSTANT_PASSED);
    free(t);
}

/* ---- 3. Recorded frames ---------------------------------------------- */

static void test_recorded(void) {
    int n = SLE_AV_CONN_COUNT;
    int empty_sn0 = 0, empties = 0, c_nesn_t = 0, c_nesn_g = 0, c_sn_g = 0, c_sn_t = 0;
    CHECK(n % 2 == 0);
    for (int i = 0; i < n; i++)
        if (sle_av_conn[i].empty) {
            empties++;
            empty_sn0 += sle_av_conn[i].sn == 0;
        }
    CHECK(empties > 0 && empty_sn0 == empties);
    int64_t t_first = sle_av_conn[0].t_sync_ns;
    for (int e = 1; e < n / 2; e++) {
        const sle_av_conn_t *g0 = &sle_av_conn[2 * e - 2], *t0 = &sle_av_conn[2 * e - 1];
        const sle_av_conn_t *g1 = &sle_av_conn[2 * e], *t1 = &sle_av_conn[2 * e + 1];
        int64_t k0 = (g0->t_sync_ns - t_first + PERIOD_NS / 2) / PERIOD_NS;
        int64_t k1 = (g1->t_sync_ns - t_first + PERIOD_NS / 2) / PERIOD_NS;
        CHECK(t0->t_sync_ns > g0->t_sync_ns && t0->t_sync_ns - g0->t_sync_ns < 1000000);
        if (k1 != k0 + 1)
            continue; /* an unrecorded event in between */
        CHECK((g0->nesn ^ (!t0->empty && t0->sn == g0->nesn)) == g1->nesn);
        c_nesn_g++;
        if (!g0->empty) { /* G SN: new PDU iff acked */
            if (t0->nesn != g0->sn) {
                CHECK(g1->empty || g1->sn != g0->sn);
            } else {
                CHECK(!g1->empty && g1->sn == g0->sn && g1->length == g0->length);
            }
            c_sn_g++;
        }
        /* T side: NESN after the G frame of the later event (same event reply) */
        CHECK((t0->nesn ^ (!g1->empty && g1->sn == t0->nesn)) == t1->nesn);
        c_nesn_t++;
        if (!t0->empty) {
            if (g1->nesn != t0->sn) {
                CHECK(t1->empty || t1->sn != t0->sn);
            } else {
                CHECK(!t1->empty && t1->sn == t0->sn && t1->length == t0->length);
            }
            c_sn_t++;
        }
    }
    /* sle_link_encode reproduces every recorded frame (both senders) bit for bit */
    sle_conn_sched_t s;
    make_sched(&s, 0, 508);
    sle_link_t *l = calloc(1, sizeof *l);
    sle_link_init(l, SLE_LINK_ROLE_G, &s, 0xE4004C6Eu);
    static uint8_t bits[SLE_MAX_FRAME_BITS], pay[SLE_MAX_CONNECT_PAYLOAD_BYTES];
    int exact = 0;
    for (int i = 0; i < n; i++) {
        const sle_av_conn_t *f = &sle_av_conn[i];
        sle_link_tx_t tx;
        memset(&tx, 0, sizeof tx);
        tx.ev.white_seed = (uint8_t)f->seed;
        tx.ptype = (uint8_t)f->pkt_type;
        tx.empty = (uint8_t)f->empty;
        tx.sn = (uint8_t)f->sn;
        tx.nesn = (uint8_t)f->nesn;
        tx.flow = (uint8_t)f->flow;
        tx.len = (uint16_t)f->length;
        for (int j = 0; j < f->length; j++) {
            unsigned v;
            sscanf(f->payload_hex + 2 * j, "%2x", &v);
            pay[j] = (uint8_t)v;
        }
        tx.data = pay;
        size_t nb = sle_link_encode(l, &tx, bits, sizeof bits);
        int same = nb > 0 && strlen(f->raw_bits) == nb;
        for (size_t j = 0; same && j < nb; j++)
            same = bits[j] == (uint8_t)(f->raw_bits[j] - '0');
        exact += same;
    }
    free(l);
    CHECK(exact == n);
    printf(
        "recorded: %d frames (%d re-encoded bit-exact), empty SN=0 %d/%d, consecutive-event checks "
        "NESN G %d T %d, SN G %d T %d\n",
        n,
        exact,
        empty_sn0,
        empties,
        c_nesn_g,
        c_nesn_t,
        c_sn_g,
        c_sn_t);
    CHECK(c_nesn_g == 17 && c_nesn_t == 17 && c_sn_g == 1 && c_sn_t == 1);
}

static void test_loss_timeout(void) {
    sle_conn_sched_t s;
    sle_link_t *g = calloc(1, sizeof *g);
    sle_link_tx_t tx;
    sle_link_rx_out_t o;
    make_sched(&s, 1000, 508);
    sle_link_init(g, SLE_LINK_ROLE_G, &s, 0);
    int k = 0;
    sle_link_rx_t none = {.kind = SLE_RX_NONE};
    while (next(g, &tx) == 0) {
        trace_receive(g, &none, &o);
        k++;
    }
    /* 5.08 s / 12.5 ms = 406.4: events 0..406 are sent, 407 is past the timeout */
    CHECK(k == 407 && g->down_reason == SLE_LINK_REASON_TIMEOUT);
    free(g);
}

/* Ordered PL model; synthetic protocol inputs, no hardware substitute. */
static void test_pl_first(void) {
    sle_conn_sched_t s;
    make_sched(&s, 0, 100);
    sle_tx_indication_t p = {0};
    p.first_lid = p.second_lid = LID;
    p.first_crc_init = p.second_crc_init = 0x123456;
    p.first_pdu_max = 19;
    p.second_pdu_max = 255;
    p.first_pilot = p.second_pilot = 3;
    p.first_feedback = 26;
    p.second_feedback = 7;
    p.event_count = 1;
    p.group_period_slots = p.event_period_slots = 100;
    p.sched_slot = 4;
    p.first_max_time_offset = p.second_max_time_offset = 18;
    p.timeout_10ms = 100;
    p.intra_event_gap_us = p.inter_event_gap_us = 125;
    p.hop_map_len = 10;
    memcpy(p.hop_map, MAP_ALL, 10);
    static sle_link_t l;
    sle_link_init(&l, SLE_LINK_ROLE_T, &s, 0x123456);
    CHECK(sle_link_t_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL) == 0);
    CHECK(l.local_order == SLE_LINK_FIRST && l.role == SLE_LINK_ROLE_T);
    sle_link_direction_t td, rd;
    sle_link_direction(&l, 1, &td);
    sle_link_direction(&l, 0, &rd);
    CHECK(td.pdu_max == 19 && rd.pdu_max == 255);
    CHECK(sle_link_reply_frame_budget(&l, 255, 0, 19, 0) == 0);
    CHECK(sle_link_reply_frame_budget(&l, 19, 0, 255, 0) == SLE_REPLY_ADMIT_PDU);
    static const uint8_t data[] = {1, 2, 3};
    CHECK(sle_link_push(&l, 0, data, sizeof data) == 0);
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 0 && tx.sn == 0 && tx.nesn == 0);
    CHECK(l.cur_sent == 0 && l.n_tx == 0 && tx.source == SLE_TX_EVENT_TIMER);
    sle_link_rx_t rx = reply(SLE_RX_OK, 1, 0, 1, NULL, 0);
    trace_receive(&l, &rx, &out);
    CHECK(!out.acked && l.arq.has_cur && l.arq.tx_sn == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 1);
    CHECK(sle_link_tx_complete(&l, &tx) == -1);
    int64_t target = tx.ev.t_ns - SLE_PREAMBLE_NS;
    CHECK(sle_link_tx_authorize(&l, &tx, target + 1, target, target + 124000) == -1);
    CHECK(sle_link_tx_authorize(&l, &tx, 0, target, target + 4750001) == -1);
    sle_link_tx_t bad = tx;
    bad.config_generation++;
    CHECK(sle_link_tx_authorize(&l, &bad, 0, target, target + 124000) == -1);
    bad = tx;
    bad.source = SLE_TX_CURRENT_RX;
    CHECK(sle_link_tx_authorize(&l, &bad, 0, target, target + 124000) == -1);
    sle_link_event_cancel(&l);
    /* A proven preparation skip counts a miss without inventing a TX or
     * consuming the unsent PDU/SN. The next event retries the same offer. */
    {
        sle_link_t skipped = l;
        sle_link_tx_t retry, cancelled = tx;
        cancelled.owner = &skipped;
        sle_link_rx_t none = {.kind = SLE_RX_NONE};
        sle_link_rx_out_t result;
        CHECK(sle_link_tx_complete(&skipped, &cancelled) == -1);
        trace_receive(&skipped, &none, &result);
        CHECK(skipped.n_tx == l.n_tx && skipped.n_miss == l.n_miss + 1);
        CHECK(!result.deliver && !result.acked && skipped.arq.has_cur);
        CHECK(!sle_link_event_prepare(&skipped, 0, 0, &retry));
        CHECK(!sle_link_first_tx_prepare(&skipped, &retry));
        CHECK(!retry.retx && retry.sn == tx.sn && retry.len == tx.len
              && !memcmp(retry.data, tx.data, tx.len));
    }
    CHECK(sle_link_tx_authorize(&l, &tx, 0, target, target + 124000) == -1);
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 0 && !tx.retx && tx.sn == 0);
    target = tx.ev.t_ns - SLE_PREAMBLE_NS;
    tx.mic_bytes = 4;
    CHECK(sle_link_tx_wire_length(&tx) == tx.len + 4u);
    CHECK(sle_link_tx_authorize(&l,
                                &tx,
                                0,
                                target,
                                target + sle_frame_air_ns(tx.len, tx.empty) + 2000)
          == -1);
    CHECK(l.tx_state == SLE_TX_PREPARED);
    tx.mic_bytes = 0;
    CHECK(sle_link_tx_authorize(&l, &tx, 0, target, target + 124000) == 0);
    CHECK(sle_link_tx_authorize(&l, &tx, 0, target, target + 124000) == -1);
    CHECK(l.n_tx == 0 && l.cur_sent == 0);
    CHECK(sle_link_tx_complete(&l, &tx) == 0);
    CHECK(sle_link_tx_complete(&l, &tx) == -1);
    CHECK(l.n_tx == 1 && l.cur_sent == 1);
    rx = reply(SLE_RX_NONE, 1, 0, 0, NULL, 0);
    trace_receive(&l, &rx, &out);
    CHECK(l.n_miss == 1 && l.arq.has_cur);
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 0 && tx.retx && tx.sn == 0);
    target = tx.ev.t_ns - SLE_PREAMBLE_NS;
    CHECK(sle_link_tx_authorize(&l, &tx, 0, target, target + 124000) == 0);
    CHECK(sle_link_tx_complete(&l, &tx) == 0);
    rx = reply(SLE_RX_OK, 0, 0, 1, data, 3);
    trace_receive(&l, &rx, &out);
    CHECK(out.acked && out.deliver && l.arq.tx_sn == 1 && l.arq.rx_nesn == 1);
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 0 && tx.empty && tx.sn == 0 && tx.nesn == 1);
    trace_receive(&l, &rx, &out);
    CHECK(out.dup && !out.deliver && !out.acked);
    rx = reply(SLE_RX_OK, 1, 1, 0, NULL, 0);
    trace_receive(&l, &rx, &out);
    CHECK(l.arq.tx_sn == 1 && l.arq.rx_nesn == 1); /* empty SN ignored */
    /* No dynamic order change; ARQ remains intact on rejected update. */
    uint8_t ctrl[20];
    sle_param_update_t u = {.ref_slot = 500,
                            .offset_slots = 100,
                            .period_slots = 100,
                            .intra_gap_us = 125,
                            .inter_gap_us = 125,
                            .timeout_10ms = 100,
                            .sched_slot = 4,
                            .first_second = 1};
    size_t n = sle_ctrl_param_update_build(&u, ctrl, sizeof ctrl);
    rx = reply(SLE_RX_OK, 0, 1, 1, ctrl, n);
    rx.ptype = SLE_PTYPE_CTRL;
    trace_receive(&l, &rx, &out);
    CHECK(!l.down && !l.pend_param.active && l.cq_len == 1);
    const uint8_t rejected_update[] = {3, 0, 3, 0x3a, 0, 15};
    CHECK(l.cq[l.cq_head].len == 6 && !memcmp(l.cq[l.cq_head].inl, rejected_update, 6));
    CHECK(l.local_order == SLE_LINK_FIRST && l.arq.tx_sn == 1);
    sle_link_init(&l, SLE_LINK_ROLE_T, &s, 0x123456);
    CHECK(sle_link_t_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL) == 0);
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0);
    n = sle_ctrl_disconnect_build(LID, 0x16, ctrl, sizeof ctrl);
    rx = reply(SLE_RX_OK, 0, 0, 0, ctrl, n);
    rx.ptype = SLE_PTYPE_CTRL;
    trace_receive(&l, &rx, &out);
    CHECK(l.down && !l.reply_once && l.down_reason == 0x16);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 1 && sle_link_lmac_second_prepare(&l,&tx) == -1);
    sle_link_init(&l, SLE_LINK_ROLE_T, &s, 0x123456);
    CHECK(sle_link_t_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL) == 0);
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 0);
    sle_link_tx_t old_token = tx;
    sle_link_init(&l, SLE_LINK_ROLE_T, &s, 0x123456);
    CHECK(sle_link_t_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL) == 0);
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 0);
    target = tx.ev.t_ns - SLE_PREAMBLE_NS;
    CHECK(sle_link_tx_authorize(&l, &old_token, 0, target, target + 76000) == -1);
    /* Legal same-order update changes IFS at the instant without ARQ reset. */
    u.ref_slot = 100;
    u.first_second = 0;
    u.intra_gap_us = 250;
    n = sle_ctrl_param_update_build(&u, ctrl, sizeof ctrl);
    rx = reply(SLE_RX_OK, 0, 0, 0, ctrl, n);
    rx.ptype = SLE_PTYPE_CTRL;
    trace_receive(&l, &rx, &out);
    CHECK(!l.down && l.pend_param.active && l.arq.rx_nesn == 1);
    uint64_t generation = l.config_generation;
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0 && tx.k == 1);
    CHECK(sle_link_event_prepare(&l, 0, 0, &tx) == 0 && tx.k == 2 && tx.n_apply == 1);
    CHECK(l.s.intra_gap_ns == 250000 && l.config_generation > generation);
    CHECK(l.local_order == SLE_LINK_FIRST && l.arq.rx_nesn == 1 && l.arq.tx_sn == 0);
    CHECK(sle_link_first_tx_prepare(&l, &tx) == 0 && tx.empty && tx.nesn == 1);
    sle_link_init(&l, SLE_LINK_ROLE_T, &s, 0x123456);
    CHECK(sle_link_t_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL) == 0);
    CHECK(sle_link_event_prepare(&l, s.t0_ns + 1000000001LL, 0, &tx) == 1);
    CHECK(l.down_reason == SLE_LINK_REASON_TIMEOUT);
}

/* ANCHOR_FOLLOW: both roles/order combinations use the same real-RX ledger. */
static void test_pl_ordered_roles(void) {
    sle_tx_indication_t p = {0};
    p.first_lid = p.second_lid = LID;
    p.first_crc_init = p.second_crc_init = 0x123456;
    p.first_pdu_max = 19;
    p.second_pdu_max = 255;
    p.first_pilot = p.second_pilot = 3;
    p.first_feedback = 26;
    p.second_feedback = 7;
    p.event_count = 1;
    p.group_period_slots = p.event_period_slots = 100;
    p.sched_slot = 4;
    p.first_max_time_offset = 2;
    p.second_max_time_offset = 18;
    p.timeout_10ms = 100;
    p.intra_event_gap_us = p.inter_event_gap_us = 125;
    p.hop_map_len = 10;
    p.start_offset_us = 20000;
    memcpy(p.hop_map, MAP_ALL, 10);
    static sle_link_t l;
    static const uint8_t body[19] = {0x88, 0, 1, 2, 3};
    for (unsigned role = 0; role < 2; role++)
        for (unsigned order = 0; order < 2; order++) {
            p.first_second = order;
            sle_conn_sched_t s;
            CHECK(!sle_conn_sched_init(&s, 1000000000, &p));
            sle_link_init(&l, (sle_link_role_t)role, &s, p.first_crc_init);
            CHECK(!sle_link_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL));
            int first = role == SLE_LINK_ROLE_G ? order : !order;
            CHECK(l.role == role && l.local_order == (first ? SLE_LINK_FIRST : SLE_LINK_SECOND));
            sle_link_direction_t rd, td;
            sle_link_direction(&l, 0, &rd);
            sle_link_direction(&l, 1, &td);
            CHECK(td.pdu_max == (first ? 19 : 255) && rd.pdu_max == (first ? 255 : 19));
            sle_link_tx_t plan, tx;
            sle_link_rx_out_t out;
            CHECK(!sle_link_event_prepare(&l, 0, 0, &plan) && plan.k == 0);
            if (first) {
                CHECK(!sle_link_push(&l, SLE_PTYPE_DATA, body, sizeof body));
                tx = plan;
                CHECK(!sle_link_first_tx_prepare(&l, &tx));
                CHECK(l.cur_sent == 0 && l.n_tx == 0 && tx.source == SLE_TX_EVENT_TIMER);
                int64_t start = tx.ev.t_ns - SLE_PREAMBLE_NS;
                CHECK(!sle_link_tx_authorize(&l, &tx, 0, start, start + 252000));
                CHECK(l.cur_sent == 0 && l.n_tx == 0);
                CHECK(!sle_link_tx_complete(&l, &tx));
                CHECK(l.cur_sent == 1 && l.n_tx == 1);
                CHECK(sle_link_tx_complete(&l, &tx) == -1);
                sle_link_rx_t rx = reply(SLE_RX_OK, 1, 0, 1, NULL, 0);
                trace_receive(&l, &rx, &out);
                CHECK(out.acked && l.n_ack == 1 && l.arq.tx_sn == 1);
            } else {
                int64_t last = l.last_valid_ns;
                CHECK(!sle_link_lmac_second_prepare(&l, &tx));
                CHECK(tx.empty && l.n_tx == 0 && l.tx_state == SLE_TX_PREPARED);
                CHECK(l.rx_hdr_ok == 0 && l.last_valid_ns == last);
                CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1);
                sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 0, body, sizeof body);
                trace_receive(&l, &rx, &out);
                CHECK(out.deliver && l.n_tx == 0);
                CHECK(!sle_link_lmac_second_complete(&l,&tx,&out));
                CHECK(l.n_tx == 1 && l.arq.rx_nesn == 1 && l.cur_sent == 0);
                CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1);
                CHECK(!sle_link_event_prepare(&l, 0, 0, &plan) && plan.k == 1);
                CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1);
                CHECK(!sle_link_lmac_second_prepare(&l,&tx));
                rx = reply(SLE_RX_HDRFAIL, 0, 0, 0, NULL, 0);
                trace_receive(&l, &rx, &out);
                CHECK(sle_link_lmac_second_complete(&l,&tx,&out) == -1 && l.n_tx == 1);
            }
        }
    /* LMAC: committed owner facts override deliberately contradictory raw bits.
     * A prepared body is retained until real take; header ACK then selects the
     * empty fallback without dequeuing a new body in the current event. */
    p.first_second = 0;
    sle_conn_sched_t owner_schedule;
    CHECK(!sle_conn_sched_init(&owner_schedule, 1000000000, &p));
    sle_link_init(&l, SLE_LINK_ROLE_G, &owner_schedule, p.first_crc_init);
    CHECK(!sle_link_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL));
    CHECK(!sle_link_push(&l, SLE_PTYPE_DATA, body, sizeof body));
    sle_link_tx_t owner_plan, offered;
    sle_link_rx_out_t owner_out;
    CHECK(!sle_link_event_prepare(&l, 0, 0, &owner_plan));
    CHECK(!sle_link_lmac_second_prepare(&l, &offered));
    CHECK(!offered.empty && !l.cur_sent && l.arq.has_cur && l.n_tx == 0);
    sle_link_rx_t owner_rx = reply(SLE_RX_OK, 0, 1, 1, body, sizeof body);
    owner_rx.lmac_valid = 1;
    owner_rx.lmac_bits = 6;
    sle_link_on_rx(&l, &owner_rx, &owner_out);
    CHECK(owner_out.deliver && !owner_out.acked && l.arq.rx_nesn == 1 && l.arq.tx_sn == 0);
    CHECK(!sle_link_lmac_second_complete(&l, &offered, &owner_out));
    CHECK(l.cur_sent == 1 && l.n_tx == 1);
    CHECK(sle_link_lmac_second_complete(&l, &offered, &owner_out) == -1);
    CHECK(!sle_link_event_prepare(&l, 0, 0, &owner_plan));
    CHECK(!sle_link_lmac_second_prepare(&l, &offered) && offered.retx);
    owner_rx.kind = SLE_RX_BODYFAIL;
    owner_rx.nesn = 0;
    owner_rx.lmac_bits = 3;
    owner_rx.lmac_acked = 1;
    sle_link_on_rx(&l, &owner_rx, &owner_out);
    CHECK(owner_out.acked && owner_out.badbody && !owner_out.deliver && !l.arq.has_cur);
    CHECK(l.arq.tx_sn == 1 && l.arq.rx_nesn == 1 && l.n_ack == 1);
    CHECK(!sle_link_lmac_second_complete(&l, &offered, &owner_out));
    CHECK(l.cur_sent == 1 && l.n_tx == 2 && l.n_retx == 0);
    CHECK(!sle_link_event_prepare(&l, 0, 0, &owner_plan));
    CHECK(!sle_link_lmac_second_prepare(&l, &offered) && offered.empty);
    owner_rx.kind = SLE_RX_OK;
    owner_rx.lmac_bits = 11;
    owner_rx.lmac_acked = 0;
    sle_link_on_rx(&l, &owner_rx, &owner_out);
    CHECK(owner_out.dup && !owner_out.deliver && l.n_dup == 1 && l.n_deliver == 1);
    CHECK(!sle_link_lmac_second_complete(&l, &offered, &owner_out));
    /* G update initiation is transactional and uses all three admission layers. */
    for (unsigned order = 0; order < 2; order++) {
        p.first_second = order;
        sle_conn_sched_t s;
        CHECK(!sle_conn_sched_init(&s, 0, &p));
        sle_link_init(&l, SLE_LINK_ROLE_G, &s, p.first_crc_init);
        CHECK(!sle_link_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL));
        sle_param_update_t u = {.ref_slot = 100,
                                .offset_slots = 100,
                                .period_slots = 120,
                                .intra_gap_us = 125,
                                .inter_gap_us = 125,
                                .timeout_10ms = 100,
                                .sched_slot = 4,
                                .first_second = order};
        u.period_slots = 20;
        CHECK(sle_link_param_update(&l, &u) == -1);
        u.period_slots = 120;
        u.offset_slots = 21;
        CHECK(sle_link_param_update(&l, &u) == -1);
        u.offset_slots = 100;
        u.intra_gap_us = 1025;
        CHECK(sle_link_param_update(&l, &u) == -1);
        u.intra_gap_us = 125;
        u.first_second = !order;
        CHECK(sle_link_param_update(&l, &u) == -1);
        u.first_second = order;
        u.timeout_10ms = 0;
        CHECK(sle_link_param_update(&l, &u) == -1);
        u.timeout_10ms = 100;
        CHECK(!l.pend_param.active && l.cq_len == 0);
        CHECK(!sle_link_param_update(&l, &u) && l.pend_param.active && l.cq_len == 1);
        sle_link_tx_t plan;
        CHECK(!sle_link_event_prepare(&l, 0, 0, &plan) && plan.k == 0);
        CHECK(!sle_link_event_prepare(&l, 0, 0, &plan) && plan.k == 1);
        CHECK(!sle_link_event_prepare(&l, 0, 0, &plan) && plan.k == 2 && plan.n_apply == 1);
        CHECK(l.s.period_slots == 120 && l.reply_backend == SLE_REPLY_BACKEND_PL
              && l.arq.tx_sn == 0);
    }
}

/* Independent wire vectors; both role/crypto combinations use the LL cq. */
static void length_link(sle_link_t *,unsigned,unsigned,uint16_t,uint16_t);
static void complete_control(sle_link_t *l,sle_link_tx_t *tx,sle_link_rx_out_t *out) {
    CHECK(!sle_link_t_listen(l,0,0,tx));
    CHECK(!sle_link_lmac_second_prepare(l,tx));
    sle_link_rx_t rx=reply(SLE_RX_OK,1,0,0,NULL,0);
    trace_receive(l,&rx,out);
    CHECK(!sle_link_lmac_second_complete(l,tx,out));
}
static void test_ctrl_responders(void) {
    static const struct {
        uint8_t pdu[16], n, response;
    } cases[] = {{{0x0d, 0, 5, 9, 0x34, 0x12, 0x78, 0x56}, 8, 0x0d},
                 {{0x0a, 0, 10, 0xff}, 13, 0x0b},
                 {{0x87, 0x56, 0}, 3, 0x0c},
                 {{0x0a, 0, 9}, 12, 0x0c}, /* standard descriptor mismatch */
                 {{0x0d, 0, 4}, 8, 0x0c},  /* header vs actual mismatch */
                 {{0x18, 0, 8}, 11, 0x0c}, /* disallowed G; explicit rejection at T */
                 {{0x17, 0, 4}, 7, 0x0c},  /* disallowed T; explicit rejection at G */
                 {{0x0c, 0, 2, 0x34, 0x12}, 5, 0},
                 {{0x03, 0, 3, 0x78, 0x56, 13}, 6, 0},
                 {{0x0b, 0, 10, 0xa5}, 13, 0}};
    static sle_link_t l;
    sle_conn_sched_t s;
    make_sched(&s, 1000, 100);
    for (unsigned role = 0; role < 2; role++)
        for (int crypto = 0; crypto < 2; crypto++)
            for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
                if(role) length_link(&l,role,0,115,115);
                else sle_link_init(&l, (sle_link_role_t)role, &s, 0x4c6e);
                sle_ll_proc_init(&l.proc, crypto);
                sle_link_tx_t tx;
                sle_link_rx_out_t out;
                CHECK(!(role ? sle_link_t_listen(&l, 0, 0, &tx) : next(&l, &tx)));
                sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 0, cases[i].pdu, cases[i].n);
                rx.ptype = SLE_PTYPE_CTRL;
                trace_receive(&l, &rx, &out);
                CHECK(out.deliver && out.ctrl.present && !out.went_down && !l.down);
                CHECK(l.proc.n_rx == 1
                      && out.ctrl.opcode == (uint16_t)(cases[i].pdu[0] | cases[i].pdu[1] << 8));
                if (!cases[i].response) {
                    CHECK(out.ctrl.action == SLE_LL_PROC_CONSUMED && l.proc.n_consumed == 1
                          && sle_link_idle(&l));
                    if (i == 7)
                        CHECK(l.proc.have_unknown && l.proc.unknown_type == 0x1234);
                    if (i == 8)
                        CHECK(l.proc.have_reject && l.proc.rejected_type == 0x5678
                              && l.proc.reject_reason == 13);
                    if (i == 9)
                        CHECK(l.proc.have_features && l.proc.peer.features[0] == 0xa5);
                    continue;
                }
                uint8_t want[13] = {cases[i].response, 0, 0};
                size_t n;
                int phy_reject =
                    (i == 5 && role == SLE_LINK_ROLE_T) || (i == 6 && role == SLE_LINK_ROLE_G);
                if (cases[i].response == 0x0d) {
                    const uint8_t version[] = {0x0d, 0, 5, 1, 0xff, 0xff, 1, 0};
                    memcpy(want, version, sizeof version);
                    n = sizeof version;
                    CHECK(l.proc.have_version && l.proc.peer.company_id == 0x1234
                          && l.proc.peer.sub_version == 0x5678);
                } else if (cases[i].response == 0x0b) {
                    want[2] = 10;
                    want[3] = (uint8_t)(crypto | 2);
                    want[7] = 0x12;
                    want[10] = 1;
                    n = 13;
                } else if (phy_reject) {
                    want[0] = 3;
                    want[2] = 3;
                    want[3] = cases[i].pdu[0];
                    want[5] = 14;
                    n = 6;
                    CHECK(out.ctrl.rejected_opcode == cases[i].pdu[0]
                          && out.ctrl.reject_reason == 14);
                    CHECK(!l.pend_map.active && !l.pend_param.active);
                } else {
                    want[2] = 2;
                    want[3] = cases[i].pdu[0];
                    want[4] = cases[i].pdu[1];
                    n = 5;
                }
                CHECK(l.cq_len == 1 && !l.q_len && l.proc.n_queued == 1 && !l.proc.n_fresh
                      && !sle_link_idle(&l));
                CHECK(out.ctrl.action
                      == (want[0] == 0x0c ? SLE_LL_PROC_UNKNOWN_QUEUED : SLE_LL_PROC_REPLY_QUEUED));
                if(role) complete_control(&l,&tx,&out); else CHECK(!next(&l,&tx));
                CHECK(tx.ptype == SLE_PTYPE_CTRL && tx.len == n && !memcmp(tx.data, want, n)
                      && !tx.retx);
                CHECK(l.proc.n_fresh == 1 && !l.proc.n_ack && l.cur.is_proc);
                /* Same request SN is delivered once; its unacknowledged reply retries. */
                if (role)
                    CHECK(!sle_link_t_listen(&l, 0, 0, &tx));
                trace_receive(&l, &rx, &out);
                CHECK(out.dup && !out.ctrl.present && l.proc.n_rx == 1 && !l.cq_len);
                if(role) complete_control(&l,&tx,&out); else CHECK(!next(&l,&tx));
                CHECK(tx.retx && tx.len == n && !memcmp(tx.data, want, n) && l.proc.n_fresh == 1);
                if (role)
                    CHECK(!sle_link_t_listen(&l, 0, 0, &tx));
                rx = reply(SLE_RX_OK, 1, 0, 1, NULL, 0);
                trace_receive(&l, &rx, &out);
                CHECK(out.acked && l.n_ack == 1 && l.proc.n_ack == 1 && sle_link_idle(&l));
            }
    /* Startup window holds unknown feedback; normal cq priority resumes
     * after the encryption owner clears the window, without dropping it. */
    sle_link_init(&l, SLE_LINK_ROLE_G, &s, 0x4c6e);
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    CHECK(!next(&l, &tx));
    l.proc.crypto_window = 1;
    sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 0, cases[2].pdu, cases[2].n);
    rx.ptype = SLE_PTYPE_CTRL;
    trace_receive(&l, &rx, &out);
    CHECK(!l.down && l.cq_len == 1 && out.ctrl.action == SLE_LL_PROC_UNKNOWN_QUEUED);
    CHECK(!next(&l, &tx) && tx.empty && !l.proc.n_fresh && l.cq_len == 1);
    l.proc.crypto_window = 0;
    CHECK(!next(&l, &tx) && tx.len == 5 && tx.data[0] == 12 && l.proc.n_fresh == 1);
    /* Existing explicit request callers (including the scripted G) consume
     * the peer's same-opcode response, without a request/response loop. */
    sle_link_init(&l, SLE_LINK_ROLE_G, &s, 0x4c6e);
    CHECK(!sle_link_ll_request(&l, 0x000d));
    CHECK(l.proc.request_pending && sle_link_ll_request(&l, 0x000d) == -1);
    CHECK(!next(&l, &tx));
    rx = reply(SLE_RX_OK, 0, 0, 1, cases[0].pdu, cases[0].n);
    rx.ptype = SLE_PTYPE_CTRL;
    trace_receive(&l, &rx, &out);
    CHECK(out.acked && out.ctrl.action == SLE_LL_PROC_CONSUMED && !l.proc.request_pending);
    CHECK(l.proc.have_version && l.proc.n_queued == 1 && sle_link_idle(&l));
    /* Without an outstanding request, a fresh D must again get a response. */
    CHECK(!next(&l, &tx));
    rx.sn = 1;
    trace_receive(&l, &rx, &out);
    CHECK(out.ctrl.action == SLE_LL_PROC_REPLY_QUEUED && l.cq_len == 1);
    /* Stage D changes only malformed 0x0013 delegation to 0x000C. */
    const uint8_t legacy[] = {0x1e, 0x3a};
    for (unsigned role = 0; role < 2; role++)
        for (size_t i = 0; i < sizeof legacy; i++) {
            sle_ll_proc_reply r;
            uint8_t d[] = {legacy[i], 0, 0};
            CHECK(sle_ll_proc_on_rx(&l.proc, role, d, sizeof d, 0, &r) == SLE_LL_PROC_NOT_MINE
                  && !r.len);
        }
    const unsigned map_lengths[] = {2, 3, 16, 17, 18};
    for (unsigned role = 0; role < 2; role++)
        for (unsigned declared = 13; declared <= 15; declared++)
            for (size_t i = 0; i < sizeof map_lengths / sizeof map_lengths[0]; i++) {
                sle_ll_proc_reply r;
                uint8_t d[18] = {0x13, 0, (uint8_t)declared};
                const uint8_t unknown[] = {12, 0, 2, 0x13, 0};
                enum sle_ll_proc_rx action =
                    sle_ll_proc_on_rx(&l.proc, role, d, map_lengths[i], 0, &r);
                if (declared == 14 && map_lengths[i] == 17)
                    CHECK(action == SLE_LL_PROC_NOT_MINE && !r.len);
                else
                    CHECK(action == SLE_LL_PROC_UNKNOWN_QUEUED && r.len == sizeof unknown
                          && !memcmp(r.data, unknown, sizeof unknown));
            }
}

/* PL FIRST accounts only actual take; SECOND keeps the already loaded frame
 * intact and sends the new response in the next authorized event. */
static void test_ctrl_pl(void) {
    sle_tx_indication_t p = {0};
    p.first_lid = p.second_lid = LID;
    p.first_crc_init = p.second_crc_init = 0x123456;
    p.first_pdu_max = p.second_pdu_max = 115;
    p.first_pilot = p.second_pilot = 3;
    p.first_feedback = 26;
    p.second_feedback = 7;
    p.event_count = 1;
    p.group_period_slots = p.event_period_slots = 100;
    p.sched_slot = 4;
    p.first_max_time_offset = p.second_max_time_offset = 10;
    p.timeout_10ms = 100;
    p.intra_event_gap_us = p.inter_event_gap_us = 125;
    p.hop_map_len = 10;
    p.start_offset_us = 20000;
    memcpy(p.hop_map, MAP_ALL, 10);
    static sle_link_t l;
    const uint8_t req[] = {13, 0, 5, 2, 3, 4, 5, 6}, want[] = {13, 0, 5, 1, 255, 255, 1, 0};
    for (unsigned role = 0; role < 2; role++)
        for (unsigned first = 0; first < 2; first++) {
            p.first_second = role == SLE_LINK_ROLE_G ? first : !first;
            sle_conn_sched_t s;
            CHECK(!sle_conn_sched_init(&s, 1000000000, &p));
            sle_link_init(&l, (sle_link_role_t)role, &s, p.first_crc_init);
            CHECK(!sle_link_set_reply_profile_backend(&l, &p, SLE_REPLY_BACKEND_PL));
            for (unsigned k = 0; k < 3; k++) {
                sle_link_tx_t plan, tx;
                sle_link_rx_out_t out;
                CHECK(!sle_link_event_prepare(&l, 0, 0, &plan));
                if (first) {
                    tx = plan;
                    CHECK(!sle_link_first_tx_prepare(&l, &tx));
                } else {
                    CHECK(!sle_link_lmac_second_prepare(&l, &tx));
                }
                /* SECOND offers the outstanding response until a committed header
                 * ACK selects the empty frame during the same event. */
                CHECK(tx.empty == (k == 0 || (first && k == 2)));
                if (k == 1)
                    CHECK(tx.len == sizeof want && !memcmp(tx.data, want, sizeof want));
                if (first) {
                    int64_t start = tx.ev.t_ns - SLE_PREAMBLE_NS;
                    CHECK(
                        !sle_link_tx_authorize(&l,
                                               &tx,
                                               0,
                                               start,
                                               start + sle_frame_air_ns(tx.len, tx.empty) + 2000));
                    CHECK(!sle_link_tx_complete(&l, &tx));
                }
                sle_link_rx_t rx = reply(SLE_RX_OK,
                                         k != 0,
                                         0,
                                         first ? k > 0 : k == 2,
                                         k == 0 ? req : NULL,
                                         k == 0 ? sizeof req : 0);
                rx.ptype = SLE_PTYPE_CTRL;
                trace_receive(&l, &rx, &out);
                if (!first) {
                    int64_t off;
                    CHECK(!sle_link_reply_frame_budget(&l, rx.len, rx.empty, tx.len, tx.empty));
                    CHECK(!sle_reply_frame_budget_backend(&p,
                                                          SLE_REPLY_BACKEND_PL,
                                                          rx.len,
                                                          rx.empty,
                                                          tx.len,
                                                          tx.empty,
                                                          &off,
                                                          NULL));
                    CHECK(!sle_link_lmac_second_complete(&l,&tx,&out));
                }
                CHECK(!l.down && l.proc.n_queued == 1 && l.proc.n_fresh == (k > 0)
                      && l.proc.n_ack == (first ? k > 0 : k == 2));
            }
            CHECK(sle_link_idle(&l) && l.n_tx == 3 && l.n_ack == 1 && !l.n_retx);
        }
}

/* Real link codecs/ARQ and profile admission; no radio mock. */
static void
length_link(sle_link_t *l, unsigned role, unsigned first, uint16_t first_max, uint16_t second_max) {
    sle_tx_indication_t p = {0};
    p.first_lid = p.second_lid = LID;
    p.first_crc_init = p.second_crc_init = 0x123456;
    p.first_pdu_max = first_max;
    p.second_pdu_max = second_max;
    p.first_pilot = p.second_pilot = 3;
    p.first_feedback = 26;
    p.second_feedback = 7;
    p.event_count = 1;
    p.group_period_slots = p.event_period_slots = 100;
    p.sched_slot = 4;
    p.first_max_time_offset = p.second_max_time_offset = 18;
    p.timeout_10ms = 100;
    p.intra_event_gap_us = p.inter_event_gap_us = 125;
    p.hop_map_len = 10;
    p.start_offset_us = 20000;
    p.first_second = role == SLE_LINK_ROLE_G ? first : !first;
    memcpy(p.hop_map, MAP_ALL, 10);
    sle_conn_sched_t s;
    CHECK(!sle_conn_sched_init(&s, 1000000000, &p));
    sle_link_init(l, (sle_link_role_t)role, &s, p.first_crc_init);
    CHECK(!sle_link_set_reply_profile_backend(l, &p, SLE_REPLY_BACKEND_PL));
}
static void proc_first_tx(sle_link_t *l, sle_link_tx_t *tx) {
    CHECK(!sle_link_event_prepare(l, 0, 0, tx));
    CHECK(!sle_link_first_tx_prepare(l, tx));
    int64_t start = tx->ev.t_ns - SLE_PREAMBLE_NS;
    CHECK(!sle_link_tx_authorize(l,
                                 tx,
                                 0,
                                 start,
                                 start + sle_frame_air_ns(tx->len, tx->empty) + 2000));
    CHECK(!sle_link_tx_complete(l, tx));
}
static void test_length_and_requests(void) {
    static sle_link_t l;
    /* 115-byte type-1 GFSK: 10 + 32 + 32 + 920 + 24 = 1018 us. */
    const uint8_t length_req[] = {14, 0, 8, 115, 0, 0xfa, 3, 115, 0, 0xfa, 3};
    const uint8_t length_rsp[] = {15, 0, 8, 115, 0, 0xfa, 3, 115, 0, 0xfa, 3};
    const uint8_t peer_req[] = {14, 0, 8, 60, 0, 0x58, 2, 80, 0, 0x20, 3};
    CHECK(sle_frame_air_ns(115, 0) == 1018000);
    for (unsigned role = 0; role < 2; role++)
        for (unsigned first = 0; first < 2; first++) {
            length_link(&l, role, first, 115, 115);
            sle_link_tx_t tx;
            sle_link_rx_out_t out;
            CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
            sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 0, peer_req, sizeof peer_req);
            rx.ptype = SLE_PTYPE_CTRL;
            trace_receive(&l, &rx, &out);
            CHECK(out.ctrl.action == SLE_LL_PROC_REPLY_QUEUED && l.cq_len == 1);
            CHECK(l.cq[l.cq_head].len == sizeof length_rsp
                  && !memcmp(l.cq[l.cq_head].inl, length_rsp, sizeof length_rsp));
            CHECK(l.proc.have_length && l.proc.peer.length.rx_bytes == 60
                  && l.proc.peer.length.rx_time_us == 600 && l.proc.peer.length.tx_bytes == 80
                  && l.proc.peer.length.tx_time_us == 800);
            CHECK(l.proc.effective_tx_bytes == 60 && l.proc.effective_rx_bytes == 80);
            sle_link_direction_t td, rd;
            sle_link_direction(&l, 1, &td);
            sle_link_direction(&l, 0, &rd);
            CHECK(td.pdu_max == 60 && rd.pdu_max == 80);
            if (first)
                proc_first_tx(&l, &tx);
            else {
                CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
                rx = reply(SLE_RX_OK, 1, 0, 0, NULL, 0);
                CHECK(!sle_link_lmac_second_prepare(&l, &tx));
                trace_receive(&l, &rx, &out);
                int64_t offset;
                CHECK(!sle_reply_frame_budget_backend(&l.reply_profile,
                                                      l.reply_backend,
                                                      0,
                                                      1,
                                                      tx.len,
                                                      0,
                                                      &offset,
                                                      NULL));
                CHECK(!sle_link_lmac_second_complete(&l,&tx,&out));
            }
            CHECK(tx.len == sizeof length_rsp && !memcmp(tx.data, length_rsp, sizeof length_rsp)
                  && l.proc.n_fresh == 1);
        }
    /* Unequal directions follow first/second order, not G/T role. Subminimum
     * signalling rounds up while the underlying admission remains 19 bytes. */
    for (unsigned role = 0; role < 2; role++)
        for (unsigned first = 0; first < 2; first++) {
            length_link(&l, role, first, 19, 115);
            CHECK(!sle_link_ll_request(&l, 14));
            CHECK(l.proc.local.length.tx_bytes == (first ? 31 : 115));
            CHECK(l.proc.local.length.rx_bytes == (first ? 115 : 31));
            CHECK(l.proc.local.length.tx_time_us == (first ? 346 : 1018));
            CHECK(l.proc.local.length.rx_time_us == (first ? 1018 : 346));
        }
    /* The existing authorization check is the sole TX profile limit. */
    uint8_t data[61] = {0};
    for (unsigned exchanged = 0; exchanged < 2; exchanged++) {
        length_link(&l, 0, 1, 115, 115);
        sle_link_tx_t tx;
        sle_link_rx_out_t out;
        if (exchanged) {
            CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
            uint8_t rsp[sizeof peer_req];
            memcpy(rsp, peer_req, sizeof rsp);
            rsp[0] = 15;
            sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 0, rsp, sizeof rsp);
            rx.ptype = SLE_PTYPE_CTRL;
            trace_receive(&l, &rx, &out);
        }
        CHECK(!sle_link_push(&l, 0, data, sizeof data));
        CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
        CHECK(!sle_link_first_tx_prepare(&l, &tx));
        int64_t start = tx.ev.t_ns - SLE_PREAMBLE_NS;
        CHECK(sle_link_tx_authorize(&l, &tx, 0, start, start + sle_frame_air_ns(tx.len, 0) + 2000)
              == (exchanged ? -1 : 0));
    }
    const uint16_t ops[] = {10, 13, 14};
    for (unsigned role = 0; role < 2; role++)
        for (unsigned i = 0; i < 3; i++)
            for (unsigned close = 0; close < 4; close++) {
                length_link(&l, role, 1, 115, 115);
                CHECK(l.proc.request_timeout_ns == INT64_C(40000000000));
                l.proc.request_timeout_ns = 2 * PERIOD_NS;
                CHECK(!sle_link_ll_request(&l, ops[i]));
                CHECK(l.proc.request.phase == SLE_LL_REQ_QUEUED && l.proc.request.k_sent == -1
                      && !sle_link_idle(&l));
                for (unsigned j = 0; j < 3; j++)
                    CHECK(sle_link_ll_request(&l, ops[j]) == -1 && l.cq_len == 1
                          && l.proc.n_requests == 1);
                sle_link_tx_t tx;
                proc_first_tx(&l, &tx);
                uint8_t want[13] = {10, 0, 10, 2, 0, 0, 0, 0x12, 0, 0, 1};
                size_t n = 13;
                if (i == 1) {
                    const uint8_t v[] = {13, 0, 5, 1, 255, 255, 1, 0};
                    n = sizeof v;
                    memcpy(want, v, n);
                }
                if (i == 2) {
                    n = sizeof length_req;
                    memcpy(want, length_req, n);
                }
                CHECK(tx.len == n && !memcmp(tx.data, want, n) && l.proc.n_fresh == 1
                      && l.proc.request.k_sent == 0);
                /* A real encoded frame round-trip proves the emitted payload bytes. */
                uint8_t bits[256];
                sle_frame_t frame;
                sle_link_rx_t decoded;
                size_t nb = sle_link_encode(&l, &tx, bits, sizeof bits);
                CHECK(nb > 0);
                sle_link_decode(&l, &tx.ev, bits, nb, &frame, &decoded);
                CHECK(decoded.kind == SLE_RX_OK && decoded.len == n
                      && !memcmp(decoded.data, want, n));
                sle_link_rx_out_t out;
                /* Unrelated feedback cannot close this procedure. ACK alone is not an answer. */
                uint8_t unrelated[] = {12, 0, 2, 0x87, 0};
                sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 1, unrelated, sizeof unrelated);
                rx.ptype = SLE_PTYPE_CTRL;
                trace_receive(&l, &rx, &out);
                CHECK(out.acked && l.proc.request_pending && !sle_link_idle(&l)
                      && l.proc.n_ack == 1);
                if (close == 3) {
                    CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
                    CHECK(l.proc.request_pending);
                    CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
                    CHECK(tx.request.outcome == SLE_LL_REQ_TIMEOUT && l.proc.n_timeout == 1
                          && !l.down);
                } else {
                    uint8_t response[13];
                    memcpy(response, want, n);
                    if (!close)
                        response[0] = i == 0 ? 11 : i == 1 ? 13 : 15;
                    else {
                        response[0] = close == 1 ? 3 : 12;
                        response[1] = 0;
                        response[2] = close == 1 ? 3 : 2;
                        response[3] = (uint8_t)ops[i];
                        response[4] = 0;
                        response[5] = 14;
                        n = close == 1 ? 6 : 5;
                    }
                    rx = reply(SLE_RX_OK, 0, 1, 1, response, (int)n);
                    rx.ptype = SLE_PTYPE_CTRL;
                    trace_receive(&l, &rx, &out);
                    CHECK(out.ctrl.action == SLE_LL_PROC_CONSUMED
                          && out.ctrl.request.opcode == ops[i]);
                    CHECK(out.ctrl.request.outcome
                          == (enum sle_ll_request_outcome)(SLE_LL_REQ_ANSWERED + close));
                    CHECK(l.proc.n_answered == (!close) && l.proc.n_rejected == (close == 1)
                          && l.proc.n_req_unknown == (close == 2));
                    if (!close)
                        CHECK(out.ctrl.request.k_answered == 0
                              && out.ctrl.request.peer.features[0] == (i == 0 ? 2 : 0));
                    if (!close && i == 2)
                        CHECK(out.ctrl.request.peer.length.rx_bytes == 115
                              && l.proc.effective_tx_bytes == 115);
                    trace_receive(&l, &rx, &out);
                    CHECK(out.dup && !out.ctrl.present);
                }
                CHECK(!l.proc.request_pending && sle_link_idle(&l) && l.proc.n_queued == 1
                      && !l.cq_len);
                CHECK(!sle_link_ll_request(&l, ops[i]));
            }
    /* A request retries under ARQ without resetting its deadline or fresh
     * count. Expiry also works with an unacknowledged tail; it never cancels it. */
    length_link(&l, 0, 1, 115, 115);
    l.proc.request_timeout_ns = 2 * PERIOD_NS;
    CHECK(!sle_link_ll_request(&l, 14));
    sle_link_tx_t tx;
    proc_first_tx(&l, &tx);
    proc_first_tx(&l, &tx);
    CHECK(tx.retx && l.proc.n_fresh == 1 && l.n_retx == 1 && l.proc.request.k_sent == 0);
    CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
    CHECK(tx.request.outcome == SLE_LL_REQ_TIMEOUT && l.proc.n_timeout == 1 && !l.down
          && !sle_link_idle(&l));
    CHECK(l.arq.has_cur && l.cur_sent == 2 && !l.proc.request_pending);
    /* Startup deferral does not start a deadline for an unsent request. */
    length_link(&l, 0, 1, 115, 115);
    l.proc.crypto_window = 1;
    l.proc.request_timeout_ns = 1;
    CHECK(!sle_link_ll_request(&l, 14));
    proc_first_tx(&l, &tx);
    proc_first_tx(&l, &tx);
    CHECK(tx.empty && !l.proc.n_fresh && l.proc.request.phase == SLE_LL_REQ_QUEUED
          && !l.proc.n_timeout);
    l.proc.crypto_window = 0;
    proc_first_tx(&l, &tx);
    CHECK(!tx.empty && l.proc.request.k_sent == 2 && l.proc.n_fresh == 1);
    /* Raw version pushes no longer arm a request; cq exhaustion is atomic. */
    length_link(&l, 0, 1, 115, 115);
    const uint8_t version[] = {13, 0, 5, 1, 255, 255, 1, 0};
    CHECK(!sle_link_push(&l, 3, version, sizeof version) && !l.proc.request_pending);
    CHECK(sle_link_ll_request(&l, 0x0020) == -1 && !l.proc.n_requests);
    l.cq_len = SLE_LINK_CQ_MAX;
    CHECK(sle_link_ll_request(&l, 14) == -1 && !l.proc.request_pending && !l.proc.n_requests);
}

static sle_param_req_t param_target(unsigned period) {
    sle_param_req_t r = {.period_min = period, .period_max = period, .timeout_10ms = 100};
    for (unsigned i = 0; i < 6; i++)
        r.offsets[i] = UINT16_MAX;
    return r;
}

static void param_air(sle_link_t *from,
                      sle_link_t *to,
                      const sle_link_tx_t *tx,
                      const uint8_t *want,
                      size_t n,
                      sle_link_rx_t *rx,
                      sle_link_rx_out_t *out) {
    static uint8_t bits[512];
    static sle_frame_t frame;
    CHECK(tx->len == n && (n ? !tx->empty && !memcmp(tx->data, want, n) : tx->empty));
    size_t nb = sle_link_encode(from, tx, bits, sizeof bits);
    CHECK(nb > 0);
    sle_link_decode(to, &tx->ev, bits, nb, &frame, rx);
    CHECK(rx->kind == SLE_RX_OK && rx->len == n && (!n || !memcmp(rx->data, want, n)));
    trace_receive(to, rx, out);
}

/* Both real PL link owners: prepare/predict, physical take, encoded air,
 * receive, reconcile the already prepared second frame. No radio mock. */
static void param_step(sle_link_t *g,
                       sle_link_t *t,
                       const uint8_t *gw,
                       size_t gn,
                       const uint8_t *tw,
                       size_t tn) {
    sle_link_tx_t gt, tt, plan;
    sle_link_rx_t rx;
    sle_link_rx_out_t out;
    proc_first_tx(g, &gt);
    CHECK(!sle_link_event_prepare(t, 0, 0, &plan));
    CHECK(plan.k == gt.k && plan.ev.slot == gt.ev.slot && plan.ev.t_ns == gt.ev.t_ns);
    CHECK(!sle_link_lmac_second_prepare(t,&tt));
    param_air(g, t, &gt, gw, gn, &rx, &out);
    int64_t offset;
    CHECK(!sle_reply_frame_budget_backend(&t->reply_profile,
                                          t->reply_backend,
                                          rx.len,
                                          rx.empty,
                                          tt.len,
                                          tt.empty,
                                          &offset,
                                          NULL));
    CHECK(!sle_link_lmac_second_complete(t,&tt,&out));
    tt.nesn = t->arq.rx_nesn;
    if(out.acked) { tt.empty=1; tt.len=0; tt.data=NULL; tt.ptype=0; tt.sn=0; }
    param_air(t, g, &tt, tw, tn, &rx, &out);
    CHECK(!g->down && !t->down);
}

static void param_pair(sle_link_t *g, sle_link_t *t) {
    length_link(g, SLE_LINK_ROLE_G, 1, 115, 115);
    length_link(t, SLE_LINK_ROLE_T, 0, 115, 115);
}

static void test_param_procedures(void) {
    static sle_link_t g, t;
    sle_param_req_t r = param_target(200), decoded;
    uint8_t req[30], rsp[30], update[20], reject[6] = {3, 0, 3, 0x20, 0, 15};
    const uint8_t want[] = {0x20, 0,   27,  0xc8, 0,   0xc8, 0,   0,   0,   100,
                            0,    0,   0,   0,    0,   0,    255, 255, 255, 255,
                            255,  255, 255, 255,  255, 255,  255, 255, 0,   0};
    CHECK(sle_ctrl_param_req_build(0x20, &r, req, sizeof req) == 30 && !memcmp(req, want, 30));
    CHECK(sle_ctrl_param_req_build(0x21, &r, rsp, sizeof rsp) == 30
          && !memcmp(req + 1, rsp + 1, 29));
    CHECK(!sle_ctrl_param_req_parse(0x20, req, 30, &decoded) && decoded.period_min == 200
          && decoded.timeout_10ms == 100 && decoded.offsets[5] == 65535);
    CHECK(sle_ctrl_param_req_build(0x20, &r, req, 29) == 0);
    CHECK(sle_ctrl_param_req_parse(0x20, req, 29, &decoded) == -1);
    CHECK(sle_ctrl_param_req_parse(0x21, req, 30, &decoded) == -1);
    req[2] = 26;
    CHECK(sle_ctrl_param_req_parse(0x20, req, 30, &decoded) == -1);
    req[2] = 27;
    /* Nonzero fields distinguish every byte position of the shared body. */
    sle_param_req_t varied = {.period_min = 0x1234,
                              .period_max = 0x5678,
                              .latency_groups = 0x9abc,
                              .timeout_10ms = 0xdef0,
                              .preferred_unit = 17,
                              .ref_slot = 0x12345678,
                              .offsets = {0x102, 0x304, 0x506, 0x708, 0x90a, 0xb0c},
                              .slice_length = 13,
                              .slice_count = 14};
    const uint8_t varied_wire[] = {0x21, 0,  27,   0x34, 0x12, 0x78, 0x56, 0xbc, 0x9a, 0xf0,
                                   0xde, 17, 0x78, 0x56, 0x34, 0x12, 2,    1,    4,    3,
                                   6,    5,  8,    7,    10,   9,    12,   11,   13,   14};
    CHECK(sle_ctrl_param_req_build(0x21, &varied, rsp, 30) == 30 && !memcmp(rsp, varied_wire, 30));
    CHECK(!sle_ctrl_param_req_parse(0x21, rsp, 30, &decoded) && decoded.ref_slot == varied.ref_slot
          && decoded.latency_groups == varied.latency_groups && decoded.slice_count == 14
          && decoded.offsets[4] == 0x90a);
    sle_ctrl_param_req_build(0x21, &r, rsp, 30);
    param_pair(&g, &t);
    sle_param_update_t p;
    CHECK(!sle_link_param_choose(&g, &r, 0, &p) && p.ref_slot == 600 && p.offset_slots == 100
          && p.period_slots == 200 && p.intra_gap_us == 125 && p.inter_gap_us == 125
          && p.sched_slot == 4 && p.first_second == 1);
    const uint8_t update_wire[] = {0x3a, 0,   17, 0x58, 2, 0, 0, 100, 0, 200,
                                   0,    125, 0,  125,  0, 0, 0, 100, 0, 12};
    CHECK(sle_ctrl_param_update_build(&p, update, 20) == 20 && !memcmp(update, update_wire, 20));
    sle_param_req_t anchors = r;
    anchors.period_min = 191;
    anchors.period_max = 220;
    anchors.preferred_unit = 20;
    anchors.ref_slot = 100;
    anchors.offsets[0] = 110;
    anchors.offsets[1] = 150;
    /* Candidate 0 gives 10 slots, too short for old grant; candidate 1 gives 50. */
    CHECK(!sle_link_param_choose(&g, &anchors, 0, &p) && p.period_slots == 200
          && p.offset_slots == 50);
    anchors.preferred_unit = 23;
    anchors.period_max = 200;
    CHECK(sle_link_param_choose(&g, &anchors, 0, &p) == -1);
    /* Modular reference translation across the 30-bit slot wrap. */
    g.s.base_slot = SLE_SLOT_MASK - 299;
    anchors = r;
    anchors.ref_slot = g.s.base_slot;
    anchors.offsets[0] = 50;
    CHECK(!sle_link_param_choose(&g, &anchors, 0, &p) && p.ref_slot == 300 && p.offset_slots == 50);
    /* a/c/e/g share the same chosen indication and apply path. */
    for (unsigned flow = 0; flow < 4; flow++) {
        param_pair(&g, &t);
        CHECK(!sle_link_param_choose(&g, &r, 0, &p));
        if (!flow)
            CHECK(!sle_link_param_update(&g, &p));
        if (flow == 1 || flow == 3)
            CHECK(!sle_link_param_request(&t, &r));
        if (flow >= 2)
            CHECK(!sle_link_param_request(&g, &r));
        CHECK(sle_ctrl_param_update_build(&p, update, 20) == 20);
        if (!flow)
            param_step(&g, &t, update, 20, NULL, 0);
        if (flow == 1) {
            param_step(&g, &t, NULL, 0, req, 30);
            param_step(&g, &t, update, 20, NULL, 0);
        }
        if (flow >= 2) {
            param_step(&g, &t, req, 30, flow == 3 ? req : NULL, flow == 3 ? 30 : 0);
            CHECK(t.cq[t.cq_head].len == 30 && !memcmp(t.cq[t.cq_head].inl, rsp, 30));
            if (flow == 3) {
                CHECK(g.proc.request_pending && !g.pend_param.active);
                reject[5] = 25;
                /* The reject ACKs T's outstanding request. Its queued
                 * response can first be offered in the following event. */
                param_step(&g, &t, reject, 6, NULL, 0);
            }
            param_step(&g, &t, NULL, 0, rsp, 30);
            p = g.pend_param.p;
            sle_ctrl_param_update_build(&p, update, 20);
            param_step(&g, &t, update, 20, NULL, 0);
        }
        CHECK(g.pend_param.active && t.pend_param.active && g.pend_param.acked);
        int64_t kr = g.pend_param.k_ref;
        int64_t response_event = flow >= 2 ? flow - 1 : 0;
        CHECK(kr == response_event + 6 && p.ref_slot % 100 == 0 && kr - response_event >= 6);
        CHECK(!flow
              || (flow == 1 ? t.proc.request.outcome : g.proc.request.outcome)
                     == SLE_LL_REQ_ANSWERED);
        if (flow == 3)
            CHECK(t.proc.request.outcome == SLE_LL_REQ_REJECTED
                  && t.proc.request.reject_reason == 25);
        while (g.last_k <= kr)
            param_step(&g, &t, NULL, 0, NULL, 0);
        CHECK(g.s.period_slots == 200 && t.s.period_slots == 200 && g.config_generation == 3
              && t.config_generation == 3);
        CHECK(g.proc.n_fresh == g.proc.n_ack && g.proc.n_fresh == g.proc.n_queued
              && t.proc.n_fresh == t.proc.n_ack && t.proc.n_fresh == t.proc.n_queued);
        CHECK(sle_link_idle(&g) && sle_link_idle(&t));
    }
    /* d: well-formed but invalid T request; no disconnect. */
    param_pair(&g, &t);
    req[3] = 201;
    CHECK(!sle_link_push(&t, 3, req, 30));
    param_step(&g, &t, NULL, 0, req, 30);
    reject[5] = 15;
    param_step(&g, &t, reject, 6, NULL, 0);
    req[3] = 200;
    CHECK(!g.pend_param.active);
    /* T also rejects an unsupported latency rather than echoing it. */
    param_pair(&g, &t);
    req[7] = 1;
    CHECK(!sle_link_push(&g, 3, req, 30));
    param_step(&g, &t, req, 30, NULL, 0);
    param_step(&g, &t, NULL, 0, reject, 6);
    req[7] = 0;
    /* f: a busy T rejects G's request; existing request record closes once. */
    param_pair(&g, &t);
    CHECK(!sle_link_param_request(&g, &r));
    t.pend_map.active = 1;
    t.pend_map.instant = 10000;
    memcpy(t.pend_map.map, MAP_ALL, 10);
    param_step(&g, &t, req, 30, NULL, 0);
    reject[5] = 25;
    param_step(&g, &t, NULL, 0, reject, 6);
    CHECK(g.proc.request.outcome == SLE_LL_REQ_REJECTED && g.proc.request.reject_reason == 25
          && !g.pend_param.active);
    /* G busy, both pending-map and pending-param cases. */
    for (unsigned map = 0; map < 2; map++) {
        param_pair(&g, &t);
        CHECK(!sle_link_param_request(&t, &r));
        if (map) {
            g.pend_map.active = 1;
            g.pend_map.instant = 10000;
            memcpy(g.pend_map.map, MAP_ALL, 10);
        } else {
            g.pend_param.active = 1;
            g.pend_param.k_ref = 100;
        }
        param_step(&g, &t, NULL, 0, req, 30);
        param_step(&g, &t, reject, 6, NULL, 0);
        CHECK(t.proc.request.outcome == SLE_LL_REQ_REJECTED && t.proc.request.reject_reason == 25);
    }
    /* Answer values must fit the original range, including both preferences. */
    for (unsigned bad = 0; bad < 2; bad++) {
        param_pair(&g, &t);
        sle_param_req_t ask = r;
        ask.period_min = 100;
        ask.period_max = 240;
        ask.preferred_unit = 30;
        uint8_t aq[30], ar[30];
        sle_ctrl_param_req_build(0x20, &ask, aq, 30);
        CHECK(!sle_link_param_request(&g, &ask));
        param_step(&g, &t, aq, 30, NULL, 0);
        sle_param_req_t answer = ask;
        answer.period_min = 130;
        answer.period_max = bad ? 250 : 220;
        answer.preferred_unit = 20;
        sle_ctrl_param_req_build(0x21, &answer, ar, 30);
        memcpy(t.cq[t.cq_head].inl, ar, 30);
        param_step(&g, &t, NULL, 0, ar, 30);
        CHECK(g.proc.request.outcome == (bad ? SLE_LL_REQ_REJECTED : SLE_LL_REQ_ANSWERED));
        CHECK(g.pend_param.active == !bad && g.proc.request.peer.param.period_min == 130);
        if (!bad)
            CHECK(g.pend_param.p.period_slots == 180
                  && g.proc.request.peer.param.preferred_unit == 20);
        else
            CHECK(!g.cq_len);
    }
    /* Invalid indication rejects 0x003A/0x0F; passed instant still goes down. */
    param_pair(&g, &t);
    CHECK(!sle_link_param_choose(&g, &r, 0, &p));
    p.period_slots = 1;
    sle_ctrl_param_update_build(&p, update, 20);
    CHECK(!sle_link_push(&g, 3, update, 20));
    param_step(&g, &t, update, 20, NULL, 0);
    reject[3] = 0x3a;
    reject[5] = 15;
    param_step(&g, &t, NULL, 0, reject, 6);
    CHECK(!t.down && !t.pend_param.active);
    p.period_slots = 200;
    p.ref_slot = 0;
    sle_ctrl_param_update_build(&p, update, 20);
    sle_link_tx_t tx;
    CHECK(!sle_link_event_prepare(&t, 0, 0, &tx));
    sle_link_rx_t rx = reply(SLE_RX_OK, 0, t.arq.rx_nesn, t.arq.tx_sn, update, 20);
    rx.ptype = 3;
    sle_link_rx_out_t out;
    trace_receive(&t, &rx, &out);
    CHECK(t.down && t.down_reason == SLE_LINK_REASON_INSTANT_PASSED);
    /* Refusal of G's indication before the instant cancels its apply. */
    param_pair(&g, &t);
    CHECK(!sle_link_param_choose(&g, &r, 0, &p));
    CHECK(!sle_link_param_update(&g, &p));
    proc_first_tx(&g, &tx);
    rx = reply(SLE_RX_OK, 0, 0, 1, reject, 6);
    rx.ptype = 3;
    trace_receive(&g, &rx, &out);
    CHECK(!g.pend_param.active && !g.down && g.config_generation == 2);
    CHECK(!sle_link_param_choose(&g, &r, 1, &p) && !sle_link_param_update(&g, &p));
    const uint8_t malformed_reject[] = {3, 0, 0};
    rx = reply(SLE_RX_OK, 0, 1, 1, malformed_reject, 3);
    rx.ptype = 3;
    trace_receive(&g, &rx, &out);
    CHECK(g.pend_param.active && out.ctrl.action == SLE_LL_PROC_UNKNOWN_QUEUED);
    /* An ACK of a raw indication cannot mark the generated one accepted. */
    length_link(&g, 0, 1, 115, 115);
    CHECK(!sle_link_push(&g, 3, update, 20));
    proc_first_tx(&g, &tx);
    CHECK(!sle_link_param_choose(&g, &r, 1, &p) && !sle_link_param_update(&g, &p));
    rx = reply(SLE_RX_OK, 1, 0, 1, NULL, 0);
    trace_receive(&g, &rx, &out);
    CHECK(out.acked && !g.pend_param.acked);
    proc_first_tx(&g, &tx);
    rx.nesn = 0;
    trace_receive(&g, &rx, &out);
    CHECK(out.acked && g.pend_param.acked);
    /* Wrong length uses the descriptor's 0x000C policy; a full CQ on a
     * well-formed request reports resource failure without disconnecting. */
    length_link(&g, 0, 1, 115, 115);
    proc_first_tx(&g, &tx);
    rx = reply(SLE_RX_OK, 0, 0, 0, req, 29);
    rx.ptype = 3;
    trace_receive(&g, &rx, &out);
    const uint8_t unknown[] = {12, 0, 2, 32, 0};
    CHECK(out.ctrl.action == SLE_LL_PROC_UNKNOWN_QUEUED
          && !memcmp(g.cq[g.cq_head].inl, unknown, 5));
    g.cq_len = SLE_LINK_CQ_MAX;
    rx.sn = 1;
    rx.len = 30;
    trace_receive(&g, &rx, &out);
    CHECK(!g.down && out.ctrl.queue_error && g.proc.n_queue_failed == 1 && !g.pend_param.active);
    /* G SECOND defers a newly queued response until the next offer. */
    length_link(&g, 0, 0, 115, 115);
    sle_link_tx_t plan;
    CHECK(!sle_link_event_prepare(&g, 0, 0, &plan));
    CHECK(!sle_link_lmac_second_prepare(&g, &tx) && tx.empty);
    rx = reply(SLE_RX_OK, 0, 0, 0, req, 30);
    rx.ptype = 3;
    trace_receive(&g, &rx, &out);
    int64_t offset;
    CHECK(g.pend_param.active && g.cq_deferred == 1 && g.proc.n_queued == 1);
    CHECK(!sle_reply_frame_budget_backend(&g.reply_profile,
                                          g.reply_backend,
                                          30,
                                          0,
                                          0,
                                          1,
                                          &offset,
                                          NULL));
    CHECK(!sle_link_lmac_second_complete(&g,&tx,&out));
    CHECK(!g.proc.n_fresh && g.n_tx == 1);
    /* Same outstanding rule and event-clock timeout on both roles. */
    for (unsigned role = 0; role < 2; role++) {
        length_link(&g, role, 1, 115, 115);
        g.proc.request_timeout_ns = PERIOD_NS;
        CHECK(!sle_link_param_request(&g, &r));
        CHECK(sle_link_param_request(&g, &r) == -1 && sle_link_ll_request(&g, 10) == -1);
        proc_first_tx(&g, &tx);
        CHECK(g.proc.request.k_sent == 0 && g.proc.n_fresh == 1);
        CHECK(!sle_link_event_prepare(&g, 0, 0, &tx) && tx.request.outcome == SLE_LL_REQ_TIMEOUT
              && !g.down);
    }
}

static void test_stage_c(void) {
    static sle_link_t l;
    sle_link_tx_t tx;
    sle_link_rx_out_t out;
    const uint8_t power_req[] = {25, 0, 3, 0xc0, 0, 127}, power_rsp[] = {26, 0, 4, 0, 0, 127, 0};
    const uint8_t indication[] = {27, 0, 4, 0xc0, 2, 0xfb, 0xf6}; /* max, -5 dB, -10 dBm */
    const uint8_t features[] = {2, 0, 0, 0, 0x12, 0, 0, 1, 0, 0};
    for (unsigned role = 0; role < 2; role++)
        for (unsigned first = 0; first < 2; first++) {
            length_link(&l, role, first, 115, 115);
            CHECK(!memcmp(l.proc.local.features, features, 10));
            CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
            sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 0, power_req, sizeof power_req);
            rx.ptype = 3;
            trace_receive(&l, &rx, &out);
            CHECK(!l.down && out.ctrl.action == SLE_LL_PROC_REPLY_QUEUED && l.cq_len == 1);
            CHECK(l.cq[0].len == sizeof power_rsp
                  && !memcmp(l.cq[0].inl, power_rsp, sizeof power_rsp));
            CHECK(l.cq_deferred == !first && l.proc.have_power
                  && out.ctrl.peer.power.tx_power == 127);
            CHECK(!l.pend_map.active && !l.pend_param.active);
            /* A fresh unsolicited response and indication are consumed, retain
         * signed fields, and do not reuse absent fields from an earlier PDU. */
            const uint8_t *incoming[] = {power_rsp, indication};
            for (unsigned j = 0; j < 2; j++) {
                CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
                rx = reply(SLE_RX_OK, 0, 1 - j, 0, incoming[j], 7);
                rx.ptype = 3;
                trace_receive(&l, &rx, &out);
                CHECK(out.ctrl.action == SLE_LL_PROC_CONSUMED && l.cq_len == 1 && !l.down);
                CHECK(out.ctrl.peer.power.opcode == 26 + j && out.ctrl.peer.power.reduction == 0);
                CHECK(out.ctrl.peer.power.tx_power == (j ? -10 : 127));
                CHECK(out.ctrl.peer.power.delta == (j ? -5 : 0)
                      && out.ctrl.peer.power.level == (j ? 2 : 0));
                CHECK(out.ctrl.peer.power.phy == (j ? 0xc0 : 0));
            }
        }
    /* Local request: both roles, normal ARQ retry, same lifecycle including
     * reject/unknown/timeout; immutable response snapshot after indication. */
    for (unsigned role = 0; role < 2; role++)
        for (unsigned outcome = 0; outcome < 4; outcome++) {
            length_link(&l, role, 1, 115, 115);
            CHECK(!sle_link_ll_request(&l, 25) && l.proc.request.response_opcode == 26);
            CHECK(sle_link_ll_request(&l, 25) == -1 && l.cq_len == 1);
            proc_first_tx(&l, &tx);
            CHECK(tx.len == sizeof power_req && !memcmp(tx.data, power_req, sizeof power_req));
            proc_first_tx(&l, &tx);
            CHECK(tx.retx && l.proc.n_fresh == 1 && l.proc.request.k_sent == 0);
            uint8_t answer[] = {26, 0, 4, 3, 0xfe, 0xf6, 9};
            size_t n = sizeof answer;
            if (outcome == 1) {
                const uint8_t reject[] = {3, 0, 3, 25, 0, 14};
                memcpy(answer, reject, 6);
                n = 6;
            }
            if (outcome == 2) {
                const uint8_t unknown[] = {12, 0, 2, 25, 0};
                memcpy(answer, unknown, 5);
                n = 5;
            }
            if (outcome < 3) {
                sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 1, answer, (int)n);
                rx.ptype = 3;
                trace_receive(&l, &rx, &out);
                CHECK(out.ctrl.request.outcome
                      == (enum sle_ll_request_outcome)(SLE_LL_REQ_ANSWERED + outcome));
                CHECK(!l.proc.request_pending && l.proc.n_ack == 1 && !l.down);
                if (!outcome) {
                    CHECK(out.ctrl.request.peer.power.opcode == 26
                          && out.ctrl.request.peer.power.reduction == 9);
                    CHECK(out.ctrl.request.peer.power.delta == -2
                          && out.ctrl.request.peer.power.tx_power == -10);
                    CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
                    rx.sn = 1;
                    rx.data = indication;
                    rx.len = 7;
                    trace_receive(&l, &rx, &out);
                    CHECK(l.proc.peer.power.delta == -5 && l.proc.request.peer.power.delta == -2);
                }
            } else {
                l.proc.request_timeout_ns = 2 * PERIOD_NS;
                CHECK(!sle_link_event_prepare(&l, 0, 0, &tx)
                      && tx.request.outcome == SLE_LL_REQ_TIMEOUT && !l.down);
            }
        }
    /* Every new descriptor rejects bad lengths before inspecting the body;
     * role restrictions remain UNKNOWN, never a misleading PHY reject. */
    const uint8_t ops[] = {20, 23, 24, 25, 26, 27}, lens[] = {2, 4, 8, 3, 4, 4};
    for (unsigned role = 0; role < 2; role++)
        for (unsigned i = 0; i < sizeof ops; i++) {
            sle_ll_proc p;
            sle_ll_proc_reply r;
            uint8_t d[12] = {ops[i], 0, lens[i]};
            sle_ll_proc_init(&p, 0);
            CHECK(sle_ll_proc_on_rx(&p, role, d, lens[i] + 2, 0, &r) == SLE_LL_PROC_UNKNOWN_QUEUED);
            CHECK(r.len == 5 && r.data[3] == ops[i]);
            d[2]--;
            CHECK(sle_ll_proc_on_rx(&p, role, d, lens[i] + 3, 0, &r) == SLE_LL_PROC_UNKNOWN_QUEUED);
            d[2] = lens[i];
            if ((ops[i] == 20 || ops[i] == 23) ? role == 1 : ops[i] == 24 && role == 0)
                CHECK(sle_ll_proc_on_rx(&p, role, d, lens[i] + 3, 0, &r)
                      == SLE_LL_PROC_UNKNOWN_QUEUED);
        }
    /* Min channels: exact lower/upper bounds; retain or widen; invalid/busy;
     * whole map and schedule stay unchanged until the inclusive instant. */
    for (unsigned scenario = 0; scenario < 13; scenario++) {
        length_link(&l, 0, 1, 115, 115);
        uint8_t req[] = {20, 0, 2, 0xc0, 2}, old[10];
        if (scenario == 1 || scenario == 2) {
            memset(l.reply_profile.hop_map, 0, 10);
            l.reply_profile.hop_map[1] = 0x0c;
            l.s.n_used = sle_hop_map_used(l.reply_profile.hop_map, 10, l.s.used);
            req[4] = scenario == 1 ? 4 : 76;
        }
        if (scenario == 3)
            req[4] = 1;
        if (scenario == 4)
            req[4] = 77;
        if (scenario == 5)
            req[3] = 0xf0;
        if (scenario == 6)
            req[3] = 0xce;
        if (scenario == 7)
            req[3] = 0xcf;
        if (scenario == 8)
            l.pend_map.active = 1;
        if (scenario == 9)
            l.pend_param.active = 1;
        if (scenario == 10)
            l.cq_len = SLE_LINK_CQ_MAX;
        if (scenario == 11)
            req[4] = 0;
        if (scenario == 12)
            req[4] = 255;
        /* Mark pending only after event preparation (no synthetic apply). */
        int busy_map = l.pend_map.active, busy_param = l.pend_param.active;
        l.pend_map.active = l.pend_param.active = 0;
        CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
        l.pend_map.active = busy_map;
        l.pend_param.active = busy_param;
        memcpy(old, l.reply_profile.hop_map, 10);
        uint64_t generation = l.config_generation;
        sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 0, req, sizeof req);
        rx.ptype = 3;
        trace_receive(&l, &rx, &out);
        CHECK(!l.down && !memcmp(l.reply_profile.hop_map, old, 10)
              && l.config_generation == generation);
        if (scenario < 3) {
            uint8_t expected[10];
            memcpy(expected, old, 10);
            if (scenario == 1)
                expected[0] = 6; /* retain RF10/11, add RF1/2 */
            if (scenario == 2)
                memcpy(expected, MAP_ALL, 10);
            CHECK(l.cq_len == 1 && l.proc.n_queued == 1 && l.cq[0].is_proc && l.pend_map.active);
            CHECK(out.ctrl.action == SLE_LL_PROC_REPLY_QUEUED && l.pend_map.instant == 600);
            CHECK(!memcmp(l.pend_map.map, expected, 10) && !memcmp(l.cq[0].inl + 3, expected, 10));
            sle_param_update_t param = {.ref_slot = 800,
                                        .offset_slots = 100,
                                        .period_slots = 100,
                                        .intra_gap_us = 125,
                                        .inter_gap_us = 125,
                                        .timeout_10ms = 100,
                                        .sched_slot = 4,
                                        .first_second = 1};
            CHECK(sle_link_param_update(&l, &param) == -1);
            proc_first_tx(&l, &tx);
            CHECK(l.pend_map.k_sent == 1 && l.proc.n_fresh == 1);
            rx = reply(SLE_RX_OK, 1, 0, 1, NULL, 0);
            trace_receive(&l, &rx, &out);
            CHECK(l.pend_map.acked && l.pend_map.k_acked == 1 && l.proc.n_ack == 1);
            for (int k = 2; k <= 6; k++) {
                CHECK(!sle_link_event_prepare(&l, 0, 0, &tx) && tx.k == k);
                CHECK(tx.n_apply == (k == 6));
            }
            CHECK(tx.apply[0].what == 2 && tx.apply[0].k == 6
                  && l.config_generation == generation + 1);
            CHECK(!memcmp(l.reply_profile.hop_map, expected, 10) && !l.pend_map.active);
        } else if (scenario == 10) {
            CHECK(out.ctrl.queue_error && l.proc.n_queue_failed == 1 && !l.pend_map.active);
        } else {
            uint8_t reason = scenario == 8 || scenario == 9 ? 25 : 15;
            const uint8_t reject[] = {3, 0, 3, 20, 0, reason};
            CHECK(l.cq_len == 1 && !memcmp(l.cq[0].inl, reject, 6));
            CHECK(out.ctrl.rejected_opcode == 20 && out.ctrl.reject_reason == reason);
            CHECK(l.pend_map.active == busy_map && l.pend_param.active == busy_param);
        }
    }
    /* Profile map floor counts only the 76 DATA channels, not broadcast
     * RF0/22/78 or unused bit79. Review both T orders and wrap alignment. */
    for (unsigned first = 0; first < 2; first++)
        for (unsigned scenario = 0; scenario < 13; scenario++) {
            length_link(&l, 1, first, 115, 115);
            if (scenario == 7)
                l.s.base_slot = l.reply_profile.base_slot = SLE_SLOT_MASK - 49;
            if (scenario == 12)
                l.reply_profile_enabled = 0; /* retained legacy off-grid acceptance */
            CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
            uint8_t map[10] = {6}, d[17];
            uint32_t instant = (tx.ev.slot + 200) & SLE_SLOT_MASK;
            if (scenario == 1 || scenario == 9)
                map[0] = 2;
            if (scenario == 2) {
                map[0] = 1;
                map[2] = 0x40;
                map[9] = 0xc0;
            }
            if (scenario == 3)
                instant = tx.ev.slot;
            if (scenario == 4)
                instant++;
            if (scenario == 5)
                instant |= UINT32_C(1) << 30;
            if (scenario == 6 || scenario == 10) {
                l.pend_param.active = 1;
                l.pend_param.k_ref = 5;
            }
            if (scenario == 8) {
                l.pend_map =
                    (sle_link_pend_map_t){.active = 1, .instant = 500, .k_sent = -1, .k_acked = -1};
                memcpy(l.pend_map.map, MAP_ALL, 10);
            }
            if (scenario == 9 || scenario == 10)
                l.cq_len = SLE_LINK_CQ_MAX;
            if (scenario == 12)
                instant--; /* 199 applies at slot 200, as before */
            sle_ctrl_hopmap_build(map, instant, d, sizeof d);
            uint16_t n = sizeof d;
            if (scenario == 11) {
                d[2]--;
                n--;
            } /* self-consistent but wrong body size */
            uint64_t generation = l.config_generation;
            sle_link_pend_map_t pending_map;
            sle_link_pend_param_t pending_param;
            memcpy(&pending_map, &l.pend_map, sizeof pending_map);
            memcpy(&pending_param, &l.pend_param, sizeof pending_param);
            uint8_t old_used[76];
            memcpy(old_used, l.s.used, sizeof old_used);
            sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 0, d, n);
            rx.ptype = 3;
            trace_receive(&l, &rx, &out);
            if (!scenario || scenario == 7 || scenario == 12) {
                CHECK(!l.down && l.pend_map.active && l.s.n_used == 76);
                CHECK(!sle_link_event_prepare(&l, 0, 0, &tx) && !tx.n_apply);
                CHECK(!sle_link_event_prepare(&l, 0, 0, &tx) && tx.n_apply == 1
                      && tx.apply[0].what == 2);
                CHECK(tx.ev.slot == instant + (scenario == 12) && tx.apply[0].k == 2
                      && l.config_generation == generation + 1);
                CHECK(l.s.n_used == 2 && l.s.used[0] == 0 && l.s.used[1] == 1);
                if (scenario != 12)
                    CHECK(!memcmp(l.reply_profile.hop_map, map, 10));
            } else {
                CHECK(l.config_generation == generation && l.s.n_used == 76
                      && !memcmp(l.s.used, old_used, sizeof old_used));
                CHECK(!memcmp(l.reply_profile.hop_map, MAP_ALL, 10));
                CHECK(!memcmp(&l.pend_map, &pending_map, sizeof pending_map));
                CHECK(!memcmp(&l.pend_param, &pending_param, sizeof pending_param));
                if (scenario == 3) {
                    CHECK(out.went_down && l.down && l.down_reason == SLE_LINK_REASON_INSTANT_PASSED
                          && !l.cq_len);
                    continue;
                }
                CHECK(!out.went_down && !l.down);
                if (scenario == 9 || scenario == 10) {
                    CHECK(out.ctrl.queue_error && l.proc.n_queue_failed == 1
                          && l.cq_len == SLE_LINK_CQ_MAX);
                    CHECK(out.ctrl.action == SLE_LL_PROC_CONSUMED && !l.proc.n_queued);
                    CHECK(out.ctrl.rejected_opcode == 0x13
                          && out.ctrl.reject_reason == (scenario == 9 ? 0x0f : 0x19));
                    continue;
                }
                uint8_t reason = scenario == 6 || scenario == 8 ? 0x19 : 0x0f;
                uint8_t want[] = {3, 0, 3, 0x13, 0, reason};
                size_t len = sizeof want;
                if (scenario == 11) {
                    want[0] = 12;
                    want[2] = 2;
                    len = 5;
                }
                CHECK(l.cq_len == 1 && l.cq[0].len == len && !memcmp(l.cq[0].inl, want, len));
                CHECK(l.proc.n_queued == 1 && l.cq[0].is_proc && l.cq_deferred == !first
                      && !out.ctrl.queue_error);
                CHECK(out.ctrl.action
                      == (scenario == 11 ? SLE_LL_PROC_UNKNOWN_QUEUED : SLE_LL_PROC_REPLY_QUEUED));
                if (scenario != 11)
                    CHECK(out.ctrl.rejected_opcode == 0x13 && out.ctrl.reject_reason == reason);
            }
        }
    /* G profile admission uses the same aligned, base-slot instant; refused
     * map indication cancels its future apply, preserving the old map. */
    for (unsigned busy = 0; busy < 2; busy++) {
        length_link(&l, 0, 1, 115, 115);
        CHECK(sle_link_hopmap_update(&l, MAP_ALL, 101) == -1);
        CHECK(!sle_link_hopmap_update(&l, MAP_ALL, 600));
        proc_first_tx(&l, &tx);
        const uint8_t refused[] = {3, 0, 3, 0x13, 0, busy ? 0x19 : 0x0f};
        sle_link_rx_t rx = reply(SLE_RX_OK, 0, 0, 1, refused, sizeof refused);
        rx.ptype = 3;
        trace_receive(&l, &rx, &out);
        CHECK(!l.pend_map.active && !l.down && out.ctrl.rejected_opcode == 0x13);
        CHECK(l.s.n_used == 76 && !memcmp(l.reply_profile.hop_map, MAP_ALL, 10));
    }
}

/* Pure schedule/estimator arithmetic, not a board or radio simulation. Each
 * case covers 288000 x 12.5 ms, then separately exercises real LL instants. */
static void test_peer_anchor_long(void) {
    const int ppb[] = {-1900, 1900, -40000, 40000};
    for (unsigned rate = 0; rate < 4; rate++) {
        for (int follow = 0; follow <= 1; follow++) {
            sle_link_t l;
            length_link(&l, SLE_LINK_ROLE_G, 0, 19, 1);
            l.s.t0_ns += (INT64_C(1) << 54) * 250; /* above exact double integer range */
            sle_peer_clock_t c = {0};
            int64_t base = sle_ns_to_samples(l.s.t0_ns, 4000000);
            int64_t lost = -1;
            unsigned errors = 0;
            for (int64_t k = 0; k < 288000; k++) {
                sle_conn_event_t ev;
                sle_link_event(&l, k, &ev);
                int64_t nominal = sle_ns_to_samples(ev.t_ns, 4000000);
                int64_t elapsed = k * 50000;
                int64_t drift = (elapsed * ppb[rate]) / 1000000000LL;
                int64_t anchor = base + elapsed + drift;
                int64_t before = c.offset;
                if (sle_peer_clock_observe(&c, nominal, anchor, 400, 24600, 8, 1)) {
                    if (lost < 0)
                        lost = k;
                    continue;
                }
                sle_time_ns_t valid = l.last_valid_ns;
                uint64_t generation = l.config_generation;
                errors += sle_link_follow_peer_anchor(&l, &c, 4000000, follow) != 0;
                errors += l.last_valid_ns != valid || l.config_generation != generation;
                errors += follow && (c.offset || llabs(anchor - nominal - before) > 2);
                errors += c.anchor_ns != c.anchor_samples * 250;
                /* The next centre is EXACTLY the old centre plus bounded
                 * measurement, in either mode (also for negative drift). */
                sle_conn_event_t next_ev;
                sle_link_event(&l, k + 1, &next_ev);
                if (follow)
                    errors += sle_ns_to_samples(next_ev.t_ns, 4000000) + c.offset != anchor + 50000;
            }
            CHECK(!errors);
            CHECK(follow ? !c.slew_limited : c.slew_limited > 0);
            CHECK(follow ? lost == -1 && c.received == 288000 && !c.offset : lost >= 0);
            CHECK(fabs(sle_peer_clock_ppm(&c) - ppb[rate] / 1000.0) < 0.001);
            if (!follow) {
                CHECK(!c.anchor_samples && !c.anchor_ns && !c.anchor_step_max);
                CHECK(llabs(c.offset) == 24600);
            } else {
                CHECK(c.anchor_samples == 287999LL * 50000 * ppb[rate] / 1000000000LL);
                CHECK(c.anchor_step_max <= 2);
                CHECK(c.offset_min == 0 && c.offset_max == 0);
            }
        }
    }
    /* Transfer is a strict no-op for G-first and for either T order. */
    for (unsigned role = 0; role < 2; role++) {
        for (unsigned first = 0; first < 2; first++) {
            if (role == SLE_LINK_ROLE_G && !first)
                continue;
            sle_link_t l, saved;
            length_link(&l, role, first, 19, 19);
            saved = l;
            sle_peer_clock_t c = {.offset = -8}, old = c;
            CHECK(!sle_link_follow_peer_anchor(&l, &c, 4000000, 1));
            CHECK(!memcmp(&l, &saved, sizeof l) && !memcmp(&c, &old, sizeof c));
        }
    }
    /* Exact-grid rejection and signed-overflow checks are atomic. */
    sle_link_t l, saved;
    length_link(&l, SLE_LINK_ROLE_G, 0, 115, 115);
    sle_peer_clock_t c = {.offset = 1}, old = c;
    saved = l;
    CHECK(sle_link_follow_peer_anchor(&l, &c, 3000000, 1) == -1);
    CHECK(!memcmp(&l, &saved, sizeof l) && !memcmp(&c, &old, sizeof c));
    l.s.t0_ns = INT64_MAX - 249;
    saved = l;
    CHECK(sle_link_follow_peer_anchor(&l, &c, 4000000, 1) == -1);
    CHECK(!memcmp(&l, &saved, sizeof l) && !memcmp(&c, &old, sizeof c));

    /* An aligned hop instant straddles 30-bit wrap during anchor following.
     * Then 0x003A rebases at k_ref+1 using the already-followed reference. */
    length_link(&l, SLE_LINK_ROLE_G, 0, 115, 115);
    l.s.base_slot = SLE_SLOT_MASK - 299;
    c = (sle_peer_clock_t){0};
    uint8_t map[10] = {6};
    CHECK(!sle_link_hopmap_update(&l, map, 300));
    int64_t ref_time = 0;
    for (int k = 0; k < 16; k++) {
        sle_link_tx_t tx;
        CHECK(!sle_link_event_prepare(&l, 0, 0, &tx));
        CHECK(tx.k == k);
        if (k == 6)
            CHECK(tx.ev.slot == 300 && tx.n_apply == 1 && tx.apply[0].what == 2);
        if (k == 8) {
            sle_param_req_t req = param_target(200);
            sle_param_update_t p;
            CHECK(!sle_link_param_choose(&l, &req, k, &p));
            CHECK(!sle_link_param_update(&l, &p));
            CHECK(l.pend_param.k_ref == 14);
        }
        if (k == 14)
            ref_time = tx.ev.t_ns;
        if (k == 15)
            CHECK(tx.n_apply == 1 && tx.apply[0].what == 1
                  && tx.ev.t_ns == ref_time + 500 + PERIOD_NS && l.s.period_slots == 200);
        int64_t nominal = sle_ns_to_samples(tx.ev.t_ns, 4000000);
        CHECK(!sle_peer_clock_observe(&c, nominal, nominal + 2, 400, 24600, 8, 1));
        l.last_valid_ns = (nominal + 2) * 250;
        sle_time_ns_t valid = l.last_valid_ns;
        CHECK(!sle_link_follow_peer_anchor(&l, &c, 4000000, 1));
        CHECK(l.last_valid_ns == valid);
    }
    CHECK(l.config_generation == 4 && c.anchor_samples == 32 && c.anchor_ns == 8000);
    /* Following doesn't reset supervision or a request timeout. */
    sle_link_tx_t tx;
    int64_t timeout = l.last_valid_ns + (int64_t)l.s.timeout_ms * 1000000 + 1;
    CHECK(sle_link_event_prepare(&l, timeout, 0, &tx) != 0
          && l.down_reason == SLE_LINK_REASON_TIMEOUT);
}

int main(void) {
    test_peer_anchor_long();
    test_stage_c();
    test_param_procedures();
    test_length_and_requests();
    test_ctrl_responders();
    test_ctrl_pl();
    test_pl_ordered_roles();
    test_pl_first();
    test_ctrl_codecs();
    test_loss_dup_stale();
    test_late_and_timeout();
    test_hopmap_instant();
    test_param_update();
    test_disconnect_and_wrap();
    test_t_instant_passed();
    test_recorded();
    test_loss_timeout();
    printf("test_sle_link: %d checks, %d failures\n", checks, fails);
    return fails ? 1 : 0;
}
