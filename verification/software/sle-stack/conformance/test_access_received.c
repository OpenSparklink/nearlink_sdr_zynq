/* SPDX-License-Identifier: AGPL-3.0-only */
/* LINK_PROCEDURES finite access subset, literal independent timing expectations. */
#include "sle_ll_init.h"
#include "sle_access_profile.h"
#include <stdio.h>
#include <string.h>
static int checks, failures;
#define CHECK(x)                                                                                   \
    do {                                                                                           \
        checks++;                                                                                  \
        if (!(x)) {                                                                                \
            failures++;                                                                            \
            fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x);                                   \
        }                                                                                          \
    } while (0)
static radio_peer peer;
static sle_found_frame_t aux;
static sle_access_plan_t event, plan;
static sle_access_resource_t unit;
static void build(void) {
    sle_bcast_pdu_t b;
    sle_bcast_pdu_init(&b);
    b.present = 1;
    memcpy(b.local_id, peer.server, 6);
    uint8_t data[32];
    size_t n = sle_access_resource_build(&unit, 1, data, sizeof data);
    CHECK(n);
    CHECK(!sle_bcast_pdu_add_tlv(&b, 0, data, n));
    aux.frame.length = aux.frame.payload_len =
        sle_bcast_pdu_build(&b, aux.frame.payload, sizeof aux.frame.payload);
}
static const char *run(int64_t now) {
    return radio_auxiliary(&peer, &event, &aux, now, 4000, &plan);
}
static void reason(const char *expected) {
    const char *s = run(404000);
    CHECK(s && !strcmp(s, expected));
}
static void profile_builder(void) {
    radio_peer p;
    const uint8_t local[6] = {1, 2, 3, 4, 5, 6}, server[6] = {6, 5, 4, 3, 2, 1};
    CHECK(!radio_peer_init(&p, local, server, 0x123456, 0x555555, 8));
    CHECK(!sle_access_standard_profile(&p, 125));
    CHECK(p.txi.first_second == 1 && p.txi.first_pdu_max == 115 && p.txi.second_pdu_max == 115);
    CHECK(p.txi.first_max_time_offset == 9 && p.txi.second_max_time_offset == 8);
    sle_access_profile_config c = {.indication = p.txi,
                                   .backend = SLE_REPLY_BACKEND_PL,
                                   .g_to_t_max = 255,
                                   .t_to_g_max = 255,
                                   .response_delay_us = 10000};
    c.indication.start_offset_us = 40000;
    c.indication.inter_event_gap_us = 125;
    c.indication.first_second = 0;
    uint8_t wire[84], saved[84];
    CHECK(!sle_access_profile_build(&p, &c, wire, sizeof wire));
    CHECK(p.txi.first_max_time_offset == 18 && p.txi.second_max_time_offset == 18);
    CHECK((p.txi.first_max_time_offset + p.txi.second_max_time_offset + 2) * 125 == 4750);
    CHECK(!sle_reply_admit_backend(&p.txi, SLE_REPLY_BACKEND_PL));
    sle_bcast_pdu_t b;
    CHECK(!sle_bcast_pdu_parse(wire, sizeof wire, &b));
    size_t n;
    const uint8_t *v = sle_bcast_pdu_find_tlv(&b, 1, &n);
    sle_tx_indication_t decoded;
    CHECK(v && !sle_tx_indication_parse(v, n, &decoded));
    CHECK(decoded.first_second == 0 && decoded.first_pdu_max == 255
          && decoded.first_max_time_offset == 18);
    CHECK(sle_access_first_budget_us(SLE_REPLY_BACKEND_PL, 1) == 24040);
    CHECK(sle_access_first_ready(&p.txi, SLE_REPLY_BACKEND_PL, 15960, 1));
    CHECK(!sle_access_first_ready(&p.txi, SLE_REPLY_BACKEND_PL, 15961, 1));
    CHECK(sle_access_first_ready(&p.txi, SLE_REPLY_BACKEND_PL, 17000, 0));
    CHECK(!sle_access_first_ready(&p.txi, SLE_REPLY_BACKEND_PL, 17001, 0));
    CHECK(!sle_access_first_ready(&p.txi, SLE_REPLY_BACKEND_PL, -1, 0));
    c.indication.start_offset_us = 34040;
    CHECK(!sle_access_profile_build(&p, &c, wire, sizeof wire));
    c.indication.start_offset_us = 34039;
    CHECK(sle_access_profile_build(&p, &c, wire, sizeof wire) == RADIO_RANGE);
    c.indication.start_offset_us = 40000;
    for (unsigned order = 0; order < 2; order++) {
        c.indication.first_second = order;
        c.g_to_t_max = 255;
        c.t_to_g_max = 19;
        CHECK(!sle_access_profile_build(&p, &c, wire, sizeof wire));
        CHECK(p.txi.first_pdu_max == (order ? 255 : 19)
              && p.txi.second_pdu_max == (order ? 19 : 255));
        CHECK(p.txi.first_max_time_offset == (order ? 18 : 2)
              && p.txi.second_max_time_offset == (order ? 2 : 18));
    }
    radio_peer before = p;
    memcpy(saved, wire, sizeof wire);
    c.indication.start_offset_us = 18039;
    CHECK(sle_access_profile_build(&p, &c, wire, sizeof wire) == RADIO_RANGE);
    CHECK(!memcmp(&before, &p, sizeof p) && !memcmp(saved, wire, sizeof wire));
    c.indication.start_offset_us = 20000;
    c.indication.event_period_slots = 1;
    CHECK(sle_access_profile_build(&p, &c, wire, sizeof wire) == RADIO_RANGE);
    CHECK(!memcmp(&before, &p, sizeof p) && !memcmp(saved, wire, sizeof wire));
}
int main(void) {
    profile_builder();
    const uint8_t local[6] = {1, 2, 3, 4, 5, 6}, server[6] = {6, 5, 4, 3, 2, 1};
    CHECK(!radio_peer_init(&peer, local, server, 0x123456, 0x555555, 8));
    peer.txi.start_offset_us = 20000;
    event = (sle_access_plan_t){.aux_sync_ns = 100000000, .aux_mhz = 2426, .aux_channel = 22};
    aux = (sle_found_frame_t){.sample_index = 400000, .channel_mhz = 2426};
    aux.frame = (sle_frame_t){.kind = SLE_FRAME_BROADCAST,
                              .packet_type = 1,
                              .broadcast_type = 1,
                              .seed = 22,
                              .crc12_ok = 1,
                              .has_crc24 = 1,
                              .crc24_ok = 1};
    {
        sle_bcast_pdu_t b;
        sle_bcast_pdu_init(&b);
        b.present = 9;
        memcpy(b.local_id, server, 6);
        sle_resource_word_t rw = {.channel = 22, .offset = 160};
        CHECK(!sle_resource_word_encode(&rw, &b.resource_word));
        sle_found_frame_t primary = {.sample_index = 320000, .channel_mhz = 2424};
        primary.frame = (sle_frame_t){.kind = SLE_FRAME_BROADCAST,
                                      .packet_type = 0,
                                      .broadcast_type = 1,
                                      .seed = 77,
                                      .crc12_ok = 1,
                                      .has_crc24 = 1,
                                      .crc24_ok = 1};
        primary.frame.length = primary.frame.payload_len =
            sle_bcast_pdu_build(&b, primary.frame.payload, sizeof primary.frame.payload);
        sle_access_plan_t p;
        CHECK(!radio_primary_standard(&peer, &primary, &p));
        CHECK(p.aux_sync_ns == 100000000 && p.req_sync_ns == 0 && p.rsp_sync_ns == 0);
        primary.frame.broadcast_type = 3;
        CHECK(!radio_primary_standard(&peer, &primary, &p));
        primary.frame.broadcast_type = 0;
        CHECK(radio_primary_standard(&peer, &primary, &p) == RADIO_IGNORE);
        primary.frame.broadcast_type = 1;
        primary.frame.crc24_ok = 0;
        CHECK(radio_primary_standard(&peer, &primary, &p) == RADIO_BAD_FRAME);
        primary.frame.crc24_ok = 1;
        primary.frame.payload[2] ^= 1;
        CHECK(radio_primary_standard(&peer, &primary, &p) == RADIO_IDENTITY);
    }
    unit = (sle_access_resource_t){.req_offset_us = 5000,
                                   .rsp_offset_us = 15000,
                                   .req_max_len = 84,
                                   .count = 1,
                                   .req_type = 1};
    build();
    CHECK(!run(404000));
    CHECK(plan.req_sync_ns == 105000000);
    CHECK(plan.rsp_sync_ns == 115000000);
    CHECK(plan.req_tx_start_ns == 104990000);
    CHECK(plan.window_len_us == 9875);
    aux.frame.broadcast_type = 3;
    CHECK(!run(404000));
    aux.frame.broadcast_type = 1;
#define FIELD(f, v, err)                                                                           \
    do {                                                                                           \
        unsigned old = unit.f;                                                                     \
        unit.f = v;                                                                                \
        build();                                                                                   \
        reason(err);                                                                               \
        unit.f = old;                                                                              \
        build();                                                                                   \
    } while (0)
    FIELD(rsp_offset_us, 15001, "aux_connection_budget");
    FIELD(rsp_offset_us, 60000, "aux_connection_budget");
    FIELD(req_type, 0, "aux_request_type");
    FIELD(req_type, 3, "aux_request_type");
    FIELD(carry_info, 1, "aux_carry_info");
    FIELD(carry_info, 2, "aux_carry_info");
    FIELD(count, 2, "aux_window_count");
    FIELD(req_max_len, 83, "aux_request_length");
    FIELD(gt, 1, "aux_role");
    FIELD(gt, 2, "aux_role");
    FIELD(gt, 3, "aux_role");
    FIELD(req_offset_us, 1, "aux_request_guard");
    FIELD(rsp_offset_us, 5100, "aux_config_timing");
    FIELD(rsp_offset_us, 5500, "aux_window_length");
    unit.req_type = 2;
    unit.carry_info = 3;
    build();
    CHECK(!run(404000));
    unit.id_present = 1;
    memcpy(unit.peer_id, local, 6);
    build();
    CHECK(!run(404000));
    unit.peer_id[0] ^= 1;
    build();
    reason("aux_peer_identity");
    unit.peer_id[0] ^= 1;
    FIELD(peer_id_type, 6, "aux_peer_identity");
    unit.id_present = 0;
    unit.peer_id_type = 6;
    build();
    CHECK(!run(404000));
    aux.frame.payload[2] ^= 1;
    reason("aux_identity");
    build();
    aux.frame.crc24_ok = 0;
    reason("aux_integrity");
    aux.frame.crc24_ok = 1;
    aux.frame.seed = 21;
    reason("aux_channel");
    aux.frame.seed = 22;
    aux.sample_index = 399000;
    reason("aux_event_time");
    aux.sample_index = 400000;
    const char *late = run(420000);
    CHECK(late && !strcmp(late, "aux_request_late"));
    aux.sample_index -= 501; /* one 4-MSps sample outside the 125-us window */
    reason("aux_event_time");
    aux.sample_index += 501;
    /* Exercise the negotiated schedule through the public G-side planner.
     * PL T receive close and first-reply slack depend on runtime options
     * in pl_terminal_radio.rs and pl_terminal_advertise.rs. */
    unit.rsp_offset_us = 12000;
    peer.txi.start_offset_us = 17000;
    build();
    CHECK(!run(415960)); /* 104990 us TX start less 1000 us lead, at 4 MS/s */
    CHECK(plan.window_len_us == 6875 && plan.rsp_sync_ns == 112000000);
    CHECK(plan.req_tx_start_ns == 104990000 && plan.req_sync_ns == 105000000);
    late = run(415961);
    CHECK(late && !strcmp(late, "aux_request_late"));
    peer.txi.start_offset_us--;
    reason("aux_connection_budget");
    peer.txi.start_offset_us = 20000;
    unit.rsp_offset_us = 15000;
    build();
    CHECK(!run(404000));
    {
        sle_found_frame_t req = {.channel_mhz = 2426};
        req.frame = (sle_frame_t){.kind = SLE_FRAME_BROADCAST,
                                  .packet_type = 4,
                                  .broadcast_type = 1,
                                  .seed = 22,
                                  .crc12_ok = 1,
                                  .has_crc24 = 1,
                                  .crc24_ok = 1};
        req.frame.length = req.frame.payload_len =
            sle_access_request_build(local,
                                     server,
                                     &peer.txi,
                                     &peer.req,
                                     req.frame.payload,
                                     sizeof req.frame.payload);
        sle_bcast_pdu_t parsed;
        CHECK(req.frame.payload_len == 84);
        CHECK(!radio_request_validate(server, &req, &parsed));
#define BADREQ(field, value, why)                                                                  \
    do {                                                                                           \
        unsigned old = req.frame.field;                                                            \
        req.frame.field = value;                                                                   \
        const char *r = radio_request_validate(server, &req, &parsed);                             \
        CHECK(r && !strcmp(r, why));                                                               \
        req.frame.field = old;                                                                     \
    } while (0)
        BADREQ(broadcast_type, 0, "request_header");
        BADREQ(crc12_ok, 0, "request_integrity");
        BADREQ(has_crc24, 0, "request_integrity");
        BADREQ(reserved, 1, "request_integrity");
        BADREQ(length, 83, "request_integrity");
        req.frame.payload[0] |= 0x80;
        CHECK(radio_request_validate(server, &req, &parsed) != NULL);
        req.frame.payload[0] &= 0x7f;
        req.frame.payload[1] |= 1;
        CHECK(radio_request_validate(server, &req, &parsed) != NULL);
        req.frame.payload[1] &= 0xfe;
        req.frame.payload[8] ^= 1;
        CHECK(radio_request_validate(server, &req, &parsed) != NULL);
        req.frame.payload[8] ^= 1;
        /* TLV01 peer ID begins 19 bytes into its value (after common14+TLV2). */
        req.frame.payload[35] ^= 1;
        CHECK(radio_request_validate(server, &req, &parsed) != NULL);
        req.frame.payload[35] ^= 1;
        req.frame.payload[76] = 1;
        CHECK(radio_request_validate(server, &req, &parsed) != NULL); /* duplicate TXI */
    }
    /* SLE 7.1.4.6 p98-99: independent refusal payload, capability absent.
     * Matching G must return REJECTED, not wait for access-response timeout. */
    {
        uint8_t bytes[] = {0x11, 0, 6, 5, 4, 3, 2, 1, 4, 8, 1, 1, 2, 3, 4, 5, 6, 2};
        sle_access_plan_t rp = {.aux_mhz = 2426, .aux_channel = 22, .rsp_sync_ns = 115000000};
        sle_found_frame_t response = {.sample_index = 460000, .channel_mhz = 2426};
        response.frame = (sle_frame_t){.kind = SLE_FRAME_BROADCAST,
                                       .packet_type = 5,
                                       .broadcast_type = 1,
                                       .seed = 22,
                                       .crc12_ok = 1,
                                       .has_crc24 = 1,
                                       .crc24_ok = 1,
                                       .length = 18,
                                       .payload_len = 18};
        for (unsigned reason = 1; reason <= 3; ++reason) {
            bytes[17] = reason;
            memcpy(response.frame.payload, bytes, sizeof bytes);
            CHECK(radio_response_standard(&peer, &rp, &response) == RADIO_REJECTED);
            response.frame.payload[11] ^= 1;
            CHECK(radio_response_standard(&peer, &rp, &response) == RADIO_IDENTITY);
            response.frame.payload[11] ^= 1;
            response.frame.crc24_ok = 0;
            CHECK(radio_response_standard(&peer, &rp, &response) == RADIO_BAD_FRAME);
            response.frame.crc24_ok = 1;
        }
    }
    printf("LINK_PROCEDURES access: %d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
