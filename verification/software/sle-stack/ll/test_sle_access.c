/* SPDX-License-Identifier: AGPL-3.0-only */
/* Access and clock C ABI checks against the recorded WS63 vectors.
 * Field expectations are literals transcribed from the recorded payloads. */
#include "sle_access.h"
#include "sle_clock.h"
#include "sle_phy.h"
#include "test_access_vectors.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_fail = 0;
#define CHECK(cond, ...)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            g_fail++;                                                                              \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                   \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fprintf(stderr, "\n");                                                                 \
        }                                                                                          \
    } while (0)

static size_t hex_to_bytes(const char *hex, uint8_t *out) {
    size_t n = strlen(hex) / 2;
    for (size_t i = 0; i < n; i++) {
        unsigned v;
        sscanf(hex + 2 * i, "%2x", &v);
        out[i] = (uint8_t)v;
    }
    return n;
}

static int bit_errors(const uint8_t *bits, size_t n, const char *ref) {
    size_t m = strlen(ref);
    int e = (int)(n > m ? n - m : m - n);
    for (size_t i = 0; i < n && i < m; i++)
        e += bits[i] != (uint8_t)(ref[i] - '0');
    return e;
}

static const uint8_t k_server[6] = {0x01, 0x02, 0x03, 0x04, 0x05, 0x06};
static const uint8_t k_client[6] = {0xee, 0xef, 0x33, 0x9b, 0x8d, 0x5c};
static const uint8_t k_hopmap[10] = {0xfe, 0xff, 0xbf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x3f};

/* Rebuild every TLV from its structured form, then the whole payload. */
static size_t structured_rebuild(const uint8_t *p, size_t n, uint8_t *out) {
    sle_bcast_pdu_t in, pdu;
    if (sle_bcast_pdu_parse(p, n, &in) != SLE_ACC_OK)
        return 0;
    pdu = in;
    pdu.n_tlv = 0;
    pdu.data_len = 0;
    for (unsigned k = 0; k < in.n_tlv; k++) {
        const uint8_t *d = in.data + in.tlv[k].off;
        size_t len = in.tlv[k].len, m = 0;
        uint8_t buf[256];
        if (in.tlv[k].type == SLE_TLV_DISC_ACCESS_CFG) {
            sle_access_resource_t u[4];
            size_t nu;
            if (sle_access_resource_parse(d, len, u, 4, &nu) != SLE_ACC_OK)
                return 0;
            m = sle_access_resource_build(u, nu, buf, sizeof buf);
        } else if (in.tlv[k].type == SLE_TLV_TX_INDICATION) {
            sle_tx_indication_t t;
            if (sle_tx_indication_parse(d, len, &t) != SLE_ACC_OK)
                return 0;
            m = sle_tx_indication_build(&t, buf, sizeof buf);
        } else if (in.tlv[k].type == SLE_TLV_ACCESS_REQ_INFO) {
            sle_access_req_info_t q;
            if (sle_access_req_info_parse(d, len, &q) != SLE_ACC_OK)
                return 0;
            m = sle_access_req_info_build(&q, buf, sizeof buf);
        } else if (in.tlv[k].type == SLE_TLV_ACCESS_RSP_INFO) {
            sle_access_rsp_info_t r;
            if (sle_access_rsp_info_parse(d, len, &r) != SLE_ACC_OK)
                return 0;
            m = sle_access_rsp_info_build(&r, buf, sizeof buf);
        } else {
            memcpy(buf, d, len);
            m = len;
        }
        if (m != len)
            return 0;
        if (sle_bcast_pdu_add_tlv(&pdu, in.tlv[k].type, buf, m) != SLE_ACC_OK)
            return 0;
    }
    return sle_bcast_pdu_build(&pdu, out, SLE_MAX_PAYLOAD_BYTES);
}

static void test_access_frames_bit_exact(void) {
    int exact = 0;
    for (int i = 0; i < SLE_AV_ACCESS_COUNT; i++) {
        const sle_av_access_t *v = &sle_av_access[i];
        uint8_t p[256], q[256];
        size_t n = hex_to_bytes(v->payload_hex, p);
        CHECK((int)n == v->length, "%s length", v->name);
        size_t m = structured_rebuild(p, n, q);
        CHECK(m == n && memcmp(p, q, n) == 0, "%s structured rebuild differs", v->name);
        /* whitening seed = physical channel number (2414 MHz -> 11, 2424 -> 77) */
        int phys = sle_rf_to_phys(v->freq_mhz - 2402);
        CHECK(phys == v->seed, "%s seed %d vs phys %d", v->name, v->seed, phys);
        static uint8_t bits[SLE_MAX_FRAME_BITS];
        size_t nb = sle_access_encode_frame(bits,
                                            sizeof bits,
                                            q,
                                            m,
                                            (uint8_t)phys,
                                            (uint8_t)v->btype,
                                            (uint8_t)v->ptype);
        int e = bit_errors(bits, nb, v->raw_bits);
        CHECK(e == 0, "%s: %d bit errors vs recorded", v->name, e);
        exact += e == 0;
    }
    printf(
        "test_access_frames_bit_exact: %d/%d recorded frames bit-exact after structured re-encode\n",
        exact,
        SLE_AV_ACCESS_COUNT);
}

static void test_parsed_fields(void) {
    uint8_t p[256];
    sle_bcast_pdu_t pdu;
    size_t len;
    const uint8_t *d;

    /* primary 12 B: 09 00 | server id | resource word 0b 22 00 00 */
    size_t n = hex_to_bytes(sle_av_access[1].payload_hex, p);
    CHECK(sle_bcast_pdu_parse(p, n, &pdu) == SLE_ACC_OK, "primary parse");
    CHECK(pdu.present == (SLE_PRESENT_LOCAL_ID | SLE_PRESENT_RESOURCE), "primary present");
    CHECK(memcmp(pdu.local_id, k_server, 6) == 0, "primary local id");
    CHECK(pdu.resource_word == 0x0000220bu, "recorded primary resource bytes");

    /* aux 25 B: TLV 00 (resource config) + TLV ff (high-layer data) */
    n = hex_to_bytes(sle_av_access[2].payload_hex, p);
    CHECK(sle_bcast_pdu_parse(p, n, &pdu) == SLE_ACC_OK, "aux parse");
    CHECK(pdu.present == (SLE_PRESENT_LOCAL_ID | SLE_PRESENT_DATA) && pdu.n_tlv == 2,
          "aux structure");
    d = sle_bcast_pdu_find_tlv(&pdu, SLE_TLV_DISC_ACCESS_CFG, &len);
    sle_access_resource_t u[2];
    size_t nu = 0;
    CHECK(d && sle_access_resource_parse(d, len, u, 2, &nu) == SLE_ACC_OK && nu == 1,
          "aux cfg parse");
    CHECK(u[0].req_offset_us == 2500 && u[0].req_max_len == 255 && u[0].rsp_offset_us == 6250
              && u[0].gt == 0 && u[0].count == 1 && u[0].req_type == 2 && u[0].carry_info == 0
              && u[0].id_present == 0,
          "aux cfg fields");
    CHECK(sle_access_window_len_us(&u[0]) == 3625, "window length");

    /* request 84 B */
    n = hex_to_bytes(sle_av_access[3].payload_hex, p);
    CHECK(sle_bcast_pdu_parse(p, n, &pdu) == SLE_ACC_OK, "request parse");
    CHECK(pdu.present == 0x15 && pdu.local_id_type == 0 && pdu.peer_id_type == 0,
          "request structure");
    CHECK(memcmp(pdu.local_id, k_client, 6) == 0 && memcmp(pdu.peer_id, k_server, 6) == 0,
          "request ids");
    d = sle_bcast_pdu_find_tlv(&pdu, SLE_TLV_TX_INDICATION, &len);
    sle_tx_indication_t t;
    CHECK(d && len == 60 && sle_tx_indication_parse(d, len, &t) == SLE_ACC_OK,
          "tx indication parse");
    CHECK(t.base_slot == 0x00DF488Cu && t.start_offset_us == 9534 && t.group_period_slots == 100
              && t.event_period_slots == 100 && t.intra_event_gap_us == 125
              && t.inter_event_gap_us == 0 && t.event_count == 1,
          "tx indication timing");
    CHECK(memcmp(t.peer_id, k_server, 6) == 0 && t.peer_id_type == 0 && t.sleep_clock_accuracy == 1
              && t.first_second == 0 && t.sched_slot == 4 && sle_sched_slot_us(t.sched_slot) == 125,
          "tx indication roles");
    CHECK(t.first_lid == 0x66A275u && t.second_lid == 0x66A275u && t.first_lid == SLE_AV_CONN_LID,
          "tx indication LIDs");
    CHECK(t.first_crc_init == 0xE4004C6Eu && t.second_crc_init == 0xE4004C6Eu, "CRC init");
    CHECK(t.first_frame_type == 0 && t.second_frame_type == 0 && t.first_crc_type == 0
              && t.second_crc_type == 0 && t.first_pdu_max == 2047 && t.second_pdu_max == 2047
              && t.first_max_time_offset == 100 && t.second_max_time_offset == 100
              && t.latency_groups == 0 && t.timeout_10ms == 508,
          "tx indication link parameters");
    CHECK(t.hop_map_len == 10 && memcmp(t.hop_map, k_hopmap, 10) == 0, "hop map");
    d = sle_bcast_pdu_find_tlv(&pdu, SLE_TLV_ACCESS_REQ_INFO, &len);
    sle_access_req_info_t q;
    CHECK(d && len == 6 && sle_access_req_info_parse(d, len, &q) == SLE_ACC_OK, "req info parse");
    CHECK(q.present == 0xFF && q.gt == 1 && q.frame_struct == 3 && q.bandwidth == 7
              && q.mcs == 0x1540 && q.pilot == 0xD && q.sched_slot == 0x10 && q.switch_delay == 0
              && q.crc == 3,
          "req info fields");

    /* response 24 B */
    n = hex_to_bytes(sle_av_access[4].payload_hex, p);
    CHECK(sle_bcast_pdu_parse(p, n, &pdu) == SLE_ACC_OK && pdu.present == 0x11, "response parse");
    d = sle_bcast_pdu_find_tlv(&pdu, SLE_TLV_ACCESS_RSP_INFO, &len);
    sle_access_rsp_info_t r;
    CHECK(d && len == 14 && sle_access_rsp_info_parse(d, len, &r) == SLE_ACC_OK, "rsp info parse");
    static const uint8_t cap[6] = {0xff, 0xcc, 0x81, 0x6a, 0x43, 0x18};
    CHECK(r.count == 1 && memcmp(r.unit[0].peer_id, k_client, 6) == 0 && r.unit[0].rsp_type == 0
              && r.unit[0].peer_id_type == 0 && r.unit[0].repeat == 1 && r.unit[0].has_capability
              && memcmp(r.unit[0].capability, cap, 6) == 0,
          "rsp info fields");
    sle_access_req_info_t c;
    CHECK(sle_access_req_info_parse(r.unit[0].capability, 6, &c) == SLE_ACC_OK && c.gt == 0
              && c.mcs == q.mcs && c.sched_slot == q.sched_slot,
          "capability = request info layout, GT=T");
    printf("test_parsed_fields: ok\n");
}

static void test_resource_word(void) {
    sle_resource_word_t rw = {.channel = 55, .offset = 17};
    uint32_t word = 0;
    CHECK(sle_resource_word_encode(&rw, &word) == SLE_ACC_OK && word == 0x00001137u,
          "standard fixed vector 37 11 00 00");
    sle_resource_word_t parsed = {0};
    sle_resource_word_decode(0x00001137u, &parsed);
    CHECK(parsed.channel == 55 && parsed.offset == 17 && parsed.unit == 0
              && sle_resource_word_offset_us(&parsed) == 2125,
          "standard fixed decode");
    rw = (sle_resource_word_t){.channel = 0x55,
                               .unit = 1,
                               .offset = 0xabc,
                               .frame_type = 6,
                               .bandwidth = 2,
                               .pilot = 1,
                               .clock_accuracy = 5};
    CHECK(sle_resource_word_encode(&rw, &word) == SLE_ACC_OK && word == 0xd66abc55u,
          "asymmetric standard word");
    sle_resource_word_decode(0xd66abc55u, &parsed);
    CHECK(parsed.channel == 0x55 && parsed.unit == 1 && parsed.offset == 0xabc
              && parsed.frame_type == 6 && parsed.bandwidth == 2 && parsed.pilot == 1
              && parsed.clock_accuracy == 5,
          "asymmetric standard fields");
    rw = (sle_resource_word_t){.channel = 255,
                               .unit = 1,
                               .offset = 4095,
                               .frame_type = 15,
                               .bandwidth = 3,
                               .pilot = 3,
                               .clock_accuracy = 7};
    CHECK(sle_resource_word_encode(&rw, &word) == SLE_ACC_OK && word == UINT32_MAX,
          "upper field boundary");
    sle_resource_word_decode(word, &parsed);
    CHECK(parsed.channel == rw.channel && parsed.unit == rw.unit && parsed.offset == rw.offset
              && parsed.frame_type == rw.frame_type && parsed.bandwidth == rw.bandwidth
              && parsed.pilot == rw.pilot && parsed.clock_accuracy == rw.clock_accuracy,
          "upper field roundtrip");
    rw.offset = 4096;
    CHECK(sle_resource_word_encode(&rw, &word) == SLE_ACC_RANGE, "standard rejects 13-bit offset");
    rw.offset = 17;
    rw.unit = 2;
    CHECK(sle_resource_word_encode(&rw, &word) == SLE_ACC_RANGE, "reject 2-bit unit");
    printf("test_resource_word: standard fixed vectors, boundaries ok\n");
}

static void test_resource_list_contract(void) {
    sle_access_resource_t u[2] = {{.req_offset_us = 2500,
                                   .req_max_len = 64,
                                   .rsp_offset_us = 6250,
                                   .count = 3,
                                   .req_type = 1},
                                  {.req_offset_us = 2500,
                                   .req_max_len = 64,
                                   .rsp_offset_us = 6250,
                                   .count = 3,
                                   .req_type = 0}};
    uint8_t out[32];
    CHECK(sle_access_resource_build(u, 0, out, sizeof out) == 0, "list build rejects zero items");
    u[1].count = 2;
    CHECK(sle_access_resource_build(u, 2, out, sizeof out) == 0,
          "list build rejects differing prefixes");
    size_t nu = 9;
    sle_access_resource_t got[2];
    static const uint8_t prefix_only[] = {0xc4, 0x09, 0x40, 0x6a, 0x18, 0x0c};
    CHECK(sle_access_resource_parse(prefix_only, sizeof prefix_only, got, 2, &nu)
              == SLE_ACC_TRUNCATED,
          "list parse requires one selection item");
    static const uint8_t three[] = {0xc4, 0x09, 0x40, 0x6a, 0x18, 0x0c, 0x01, 0x00, 0x05};
    CHECK(sle_access_resource_parse(three, sizeof three, got, 2, &nu) == SLE_ACC_CAPACITY,
          "list parse capacity");
    printf("test_resource_list_contract: ok\n");
}

static void get_request(sle_tx_indication_t *t, sle_access_req_info_t *q) {
    uint8_t p[256];
    sle_bcast_pdu_t pdu;
    size_t len;
    size_t n = hex_to_bytes(sle_av_access[3].payload_hex, p);
    sle_bcast_pdu_parse(p, n, &pdu);
    const uint8_t *d = sle_bcast_pdu_find_tlv(&pdu, SLE_TLV_TX_INDICATION, &len);
    sle_tx_indication_parse(d, len, t);
    d = sle_bcast_pdu_find_tlv(&pdu, SLE_TLV_ACCESS_REQ_INFO, &len);
    sle_access_req_info_parse(d, len, q);
}

static void test_high_level_build(void) {
    sle_tx_indication_t t;
    sle_access_req_info_t q;
    uint8_t p[256], out[256];
    get_request(&t, &q);
    size_t n = hex_to_bytes(sle_av_access[3].payload_hex, p);
    size_t m = sle_access_request_build(k_client, k_server, &t, &q, out, sizeof out);
    CHECK(m == n && memcmp(out, p, n) == 0, "request build from fields");

    sle_access_rsp_info_t r;
    memset(&r, 0, sizeof r);
    r.count = 1;
    memcpy(r.unit[0].peer_id, k_client, 6);
    r.unit[0].repeat = 1;
    r.unit[0].has_capability = 1;
    q.gt = 0; /* the server capability equals the client info with GT = T */
    CHECK(sle_access_req_info_build(&q, r.unit[0].capability, 6) == 6, "capability build");
    n = hex_to_bytes(sle_av_access[4].payload_hex, p);
    m = sle_access_response_build(k_server, &r, out, sizeof out);
    CHECK(m == n && memcmp(out, p, n) == 0, "response build from fields");
    CHECK(sle_access_request_build(k_client, k_server, &t, &q, out, 50) == 0, "capacity check");
    printf("test_high_level_build: ok\n");
}

static void test_modified_roundtrip(void) {
    /* Software-only: no recording contains these values. */
    sle_tx_indication_t t, t2;
    sle_access_req_info_t q;
    get_request(&t, &q);
    static const uint8_t me[6] = {0x11, 0x22, 0x33, 0x44, 0x55, 0x66};
    static const uint8_t peer[6] = {0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f};
    t.first_lid = t.second_lid = 0x123456;
    t.first_crc_init = t.second_crc_init = 0x00A5B4C3;
    t.base_slot = 0x2ABCDEF;
    memcpy(t.peer_id, peer, 6);
    uint8_t p[256];
    size_t n = sle_access_request_build(me, peer, &t, &q, p, sizeof p);
    CHECK(n == 84, "modified request length %zu", n);
    static uint8_t bits[SLE_MAX_FRAME_BITS];
    size_t nb = sle_access_encode_frame(bits,
                                        sizeof bits,
                                        p,
                                        n,
                                        11,
                                        SLE_BTYPE_CONN_NOQUERY,
                                        SLE_PTYPE_ACCESS_REQ);
    uint8_t sync[32];
    for (int k = 0; k < 32; k++)
        sync[k] = (uint8_t)((SLE_BROADCAST_SYNC_WORD >> k) & 1u);
    sle_frame_t fr;
    CHECK(sle_decode_broadcast(bits, nb, 11, sync, &fr) == SLE_DECODE_OK && fr.crc12_ok
              && fr.crc24_ok,
          "modified frame decode");
    CHECK(fr.broadcast_type == 1 && fr.packet_type == 4, "A1 header");
    sle_bcast_pdu_t pdu;
    size_t len;
    CHECK(sle_bcast_pdu_parse(fr.payload, fr.payload_len, &pdu) == SLE_ACC_OK, "modified parse");
    const uint8_t *d = sle_bcast_pdu_find_tlv(&pdu, SLE_TLV_TX_INDICATION, &len);
    CHECK(d && sle_tx_indication_parse(d, len, &t2) == SLE_ACC_OK, "modified txi parse");
    CHECK(memcmp(pdu.local_id, me, 6) == 0 && memcmp(pdu.peer_id, peer, 6) == 0
              && t2.first_lid == 0x123456 && t2.first_crc_init == 0x00A5B4C3
              && t2.base_slot == 0x2ABCDEF && memcmp(&t2, &t, sizeof t) == 0,
          "modified fields restored");
    /* one flipped payload bit must fail CRC24 */
    bits[64 + 8 * 20 + 3] ^= 1u;
    CHECK(sle_decode_broadcast(bits, nb, 11, sync, &fr) == SLE_DECODE_CRC24_FAIL,
          "bit flip rejected");
    /* range checks */
    t.first_lid = 0x1000000;
    CHECK(sle_access_request_build(me, peer, &t, &q, p, sizeof p) == 0, "24-bit LID range");
    printf("test_modified_roundtrip: ok\n");
}

static void test_access_timing(void) {
    const sle_av_access_t *prim = &sle_av_access[1], *aux = &sle_av_access[2];
    const sle_av_access_t *req = &sle_av_access[3], *rsp = &sle_av_access[4];
    uint8_t p[256];
    sle_bcast_pdu_t pdu;
    /* Known primary on channel 11, offset 17 slots in the standard layout. */
    const uint32_t word = 0x0000110bu;
    size_t n = hex_to_bytes(aux->payload_hex, p);
    sle_bcast_pdu_parse(p, n, &pdu);
    size_t len, nu;
    sle_access_resource_t u;
    const uint8_t *cfg = sle_bcast_pdu_find_tlv(&pdu, SLE_TLV_DISC_ACCESS_CFG, &len);
    CHECK(cfg && sle_access_resource_parse(cfg, len, &u, 1, &nu) == SLE_ACC_OK, "aux cfg");

    sle_access_plan_in_t in;
    memset(&in, 0, sizeof in);
    in.have_aux = 1;
    in.aux_sync_ns = aux->t_sync_ns;
    in.primary_sync_ns = prim->t_sync_ns;
    in.resource_word = word;
    in.now_ns = aux->t_sync_ns + 300000; /* after aux decode */
    in.tx_lead_ns = 1000000;
    in.request_len = 84;
    sle_access_plan_t pl;
    CHECK(sle_access_plan(&in, &u, &pl) == SLE_PLAN_OK, "plan ok");
    double e_req = (double)(req->t_sync_ns - pl.req_sync_ns) / 1000.0;
    double e_rsp = (double)(rsp->t_sync_ns - pl.rsp_sync_ns) / 1000.0;
    CHECK(pl.aux_channel == 11 && pl.aux_mhz == 2414 && pl.window == 0, "plan channel");
    CHECK(pl.req_tx_start_ns == pl.req_sync_ns - SLE_PREAMBLE_NS, "preamble convention");
    CHECK(e_req > -5.0 && e_req < 5.0, "request error %.2f us", e_req);
    CHECK(e_rsp > -1.0 && e_rsp < 1.0, "response error %.2f us", e_rsp);
    /* aux predicted from the primary: WS63 2424 MHz primary truncates 2150 -> 2125 us */
    in.have_aux = 0;
    in.aux_correction_ns = 25000;
    sle_access_plan_t pp;
    sle_access_plan(&in, &u, &pp);
    double e_pred = (double)(req->t_sync_ns - pp.req_sync_ns) / 1000.0;
    CHECK(e_pred > -5.0 && e_pred < 5.0, "request error with predicted aux %.2f us", e_pred);
    /* late: pipeline lead cannot be met -> skip, never transmit inside the window */
    in.have_aux = 1;
    in.now_ns = aux->t_sync_ns + 2400000;
    in.tx_lead_ns = 200000;
    CHECK(sle_access_plan(&in, &u, &pl) == SLE_PLAN_LATE, "late detection");
    /* synthetic N=2 windows: second window used only when allowed */
    sle_access_resource_t u2 = u;
    u2.count = 2;
    in.allow_later_window = 1;
    CHECK(sle_access_plan(&in, &u2, &pl) == SLE_PLAN_OK && pl.window == 1
              && pl.req_sync_ns == aux->t_sync_ns + (2500 + 1812) * 1000LL,
          "second window");
    in.request_len = 255; /* 2.114 ms > 1.812 ms window */
    CHECK(sle_access_plan(&in, &u2, &pl) == SLE_PLAN_TOO_LONG, "window too short");
    printf("test_access_timing: request error %.2f us (measured aux), %.2f us (predicted aux), "
           "response error %.2f us\n",
           e_req,
           e_pred,
           e_rsp);
}

static void test_conn_schedule(void) {
    sle_tx_indication_t t;
    sle_access_req_info_t q;
    get_request(&t, &q);
    sle_conn_sched_t s;
    CHECK(sle_conn_sched_init(&s, sle_av_access[3].t_sync_ns, &t) == 0, "sched init");
    CHECK(s.n_used == 76, "76 usable channels (only broadcast RF 0/22/78 disabled)");
    CHECK(s.sync32 == sle_sync32_from_lid(0x66A275) && (s.sync32 & 0xFFF) == 0xC4A,
          "sync/CRC12 seed");
    int events = 0, ch_ok = 0, seed_ok = 0, pairs = 0, gap_ok = 0;
    double first_err = 1e9, max_err = 0;
    for (int i = 0; i < SLE_AV_CONN_COUNT; i++) {
        const sle_av_conn_t *c = &sle_av_conn[i];
        int64_t span = (int64_t)s.period_slots * s.slot_ns;
        int64_t k = (c->t_sync_ns - s.t0_ns + span / 2) / span;
        sle_conn_event_t ev;
        sle_conn_event(&s, (uint32_t)k, &ev);
        int second = i > 0 && (sle_av_conn[i].t_sync_ns - sle_av_conn[i - 1].t_sync_ns) < 2000000;
        if (!second) {
            events++;
            ch_ok += ev.mhz == c->freq_mhz;
            seed_ok += ev.white_seed == c->seed;
            double err = (double)(c->t_sync_ns - ev.t_ns) / 1000.0;
            if (k == 0)
                first_err = err;
            if (err > max_err)
                max_err = err;
        } else {
            pairs++;
            const sle_av_conn_t *f = &sle_av_conn[i - 1];
            int64_t pred = sle_second_sender_offset_ns(&s, (uint32_t)f->length, f->empty);
            double d = (double)(c->t_sync_ns - f->t_sync_ns - pred) / 1000.0;
            gap_ok += d > -4.0 && d < 0.0;
            CHECK(ev.mhz == c->freq_mhz && ev.white_seed == c->seed,
                  "second frame same channel/seed");
        }
    }
    CHECK(events == 51 && ch_ok == 51 && seed_ok == 51,
          "events %d ch %d seed %d",
          events,
          ch_ok,
          seed_ok);
    CHECK(first_err > -2.0 && first_err < 2.0, "first event error %.2f us", first_err);
    CHECK(max_err < 60.0, "drift over 2 s %.2f us", max_err);
    CHECK(pairs == 51 && gap_ok == 51, "second-sender offsets %d/%d", gap_ok, pairs);
    sle_conn_event_t e0;
    sle_conn_event(&s, 0, &e0);
    CHECK(e0.mhz == 2418 && e0.white_seed == 76 && e0.slot == 0x00DF488Cu, "event 0");
    /* late handling: a deadline just after event 0 preamble start moves to event 1 */
    CHECK(sle_conn_next_event(&s, s.t0_ns - SLE_PREAMBLE_NS) == 0, "next event at boundary");
    CHECK(sle_conn_next_event(&s, s.t0_ns - SLE_PREAMBLE_NS + 1) == 1, "late -> next event");
    CHECK(!sle_conn_timed_out(&s, 0, 5080000000LL) && sle_conn_timed_out(&s, 0, 5080000001LL),
          "timeout 508 x 10 ms");
    printf("test_conn_schedule: %d/%d channels, %d/%d seeds, first event %+.2f us, "
           "max drift %.2f us, second-sender %d/%d\n",
           ch_ok,
           events,
           seed_ok,
           events,
           first_err,
           max_err,
           gap_ok,
           pairs);
}

static void test_conn_frames_encode(void) {
    sle_tx_indication_t t;
    sle_access_req_info_t q;
    get_request(&t, &q);
    int exact = 0, nonempty = 0;
    for (int i = 0; i < SLE_AV_CONN_COUNT; i++) {
        const sle_av_conn_t *c = &sle_av_conn[i];
        sle_connect_config_t cfg = {t.first_lid,
                                    (uint8_t)c->seed,
                                    SLE_CRC_TYPE_24,
                                    t.first_crc_init,
                                    0};
        uint8_t pay[256];
        size_t n = hex_to_bytes(c->payload_hex, pay);
        CHECK((int)n == c->length, "conn payload length");
        static uint8_t bits[SLE_MAX_FRAME_BITS];
        size_t nb = sle_encode_connect_config(bits,
                                              sizeof bits,
                                              pay,
                                              n,
                                              &cfg,
                                              (uint8_t)c->pkt_type,
                                              (uint8_t)c->empty,
                                              (uint8_t)c->sn,
                                              (uint8_t)c->nesn,
                                              (uint8_t)c->flow,
                                              (uint8_t)c->mgmt_rx,
                                              (uint8_t)c->rsv);
        int e = bit_errors(bits, nb, c->raw_bits);
        CHECK(nb && e == 0, "conn frame %d: %d bit errors", i, e);
        exact += nb && e == 0;
        nonempty += c->length > 0;
    }
    printf(
        "test_conn_frames_encode: %d/%d recorded A2 frames bit-exact (%d non-empty, CRC24 init from request)\n",
        exact,
        SLE_AV_CONN_COUNT,
        nonempty);
}

int main(void) {
    printf("vectors: capture %s\n  %s %s\n",
           SLE_AV_CAPTURE_SHA256,
           SLE_AV_SRC_TIMING,
           SLE_AV_SRC_TIMING_SHA256);
    test_access_frames_bit_exact();
    test_parsed_fields();
    test_resource_word();
    test_resource_list_contract();
    test_high_level_build();
    test_modified_roundtrip();
    test_access_timing();
    test_conn_schedule();
    test_conn_frames_encode();
    if (g_fail) {
        fprintf(stderr, "%d failure(s)\n", g_fail);
        return 1;
    }
    printf("all sle_access/sle_clock tests passed\n");
    return 0;
}
