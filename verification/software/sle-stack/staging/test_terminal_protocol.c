/* SPDX-License-Identifier: AGPL-3.0-only */
/* In-place SSAP and CMTC ABI checks. */
#include "terminal_ssap_server.h"
#include "sle_cmtc.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static unsigned checks;
#define CHECK(x)                                                                                   \
    do {                                                                                           \
        checks++;                                                                                  \
        if (!(x)) {                                                                                \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x);                                \
            exit(1);                                                                               \
        }                                                                                          \
    } while (0)
static const uint8_t cmtc_req[] = {0x60, 0, 2, 0, 8, 0, 1, 0, 4, 0, 0xa0, 0, 0, 0};
static void cmtc_unit(void) {
    uint8_t req[14], rsp[18];
    size_t n = 99;
    memcpy(req, cmtc_req, sizeof req);
    CHECK(sle_cmtc_capability_req_pdu(req, sizeof req));
    CHECK(!sle_cmtc_capability_rsp_pdu(req, sizeof req));
    for (unsigned id = 0; id < 256; id += 0x37) {
        req[7] = (uint8_t)id;
        CHECK(sle_cmtc_capability_req_pdu(req, sizeof req));
        CHECK(!sle_cmtc_capability_reply(req + 2, 12, rsp + 2, 16, &n) && n == 16);
        const uint8_t want[] = {2, 0, 12, 0, 2, (uint8_t)id, 8, 0, 0xa0, 0, 0, 0, 90, 0, 1, 1};
        CHECK(!memcmp(rsp + 2, want, 16));
        rsp[0] = 0x80;
        rsp[1] = 0;
        CHECK(sle_cmtc_capability_rsp_pdu(rsp, 18));
        CHECK(!sle_cmtc_capability_req_pdu(rsp, 18));
    }
    /* Every single-byte change outside the identifier is rejected. */
    req[7] = 0;
    for (size_t i = 0; i < sizeof req; i++) {
        if (i == 7)
            continue;
        req[i] ^= 1;
        CHECK(!sle_cmtc_capability_req_pdu(req, sizeof req));
        if (i >= 2) {
            n = 99;
            CHECK(sle_cmtc_capability_reply(req + 2, 12, rsp + 2, 16, &n) == -1 && n == 0);
        }
        req[i] ^= 1;
    }
    for (size_t i = 0; i < sizeof rsp; i++) {
        rsp[i] ^= 1;
        /* identifier and the MPS/version values are free; structure is not */
        int free_byte = i == 7 || i >= 14;
        CHECK(sle_cmtc_capability_rsp_pdu(rsp, sizeof rsp) == free_byte);
        rsp[i] ^= 1;
    }
    /* WS63's own response (MPS 672, version 0x0101) parses. */
    {
        const uint8_t ws63[] = {2, 0, 12, 0, 2, 5, 8, 0, 0xa0, 0, 0, 0, 0xa0, 2, 1, 1};
        uint8_t id = 0;
        uint16_t mps = 0, ver = 0;
        CHECK(!sle_cmtc_capability_parse_rsp(ws63, 16, &id, &mps, &ver) && id == 5 && mps == 672
              && ver == 0x0101);
        CHECK(sle_cmtc_capability_parse_rsp(ws63, 15, &id, &mps, &ver) == -1);
        CHECK(sle_cmtc_capability_parse_rsp(cmtc_req + 2, 12, &id, &mps, &ver) == -1);
        uint8_t q[12];
        size_t qn = 0;
        CHECK(!sle_cmtc_capability_request(9, q, sizeof q, &qn) && qn == 12);
        CHECK(q[5] == 9 && !memcmp(q, cmtc_req + 2, 5) && !memcmp(q + 6, cmtc_req + 8, 6));
        CHECK(sle_cmtc_capability_request(9, q, 11, &qn) == -1 && !qn);
    }
    CHECK(!sle_cmtc_capability_req_pdu(req, 13) && !sle_cmtc_capability_req_pdu(NULL, 14));
    CHECK(sle_cmtc_capability_reply(req + 2, 12, rsp + 2, 15, &n) == -1 && !n);
    CHECK(sle_cmtc_capability_reply(req + 2, 11, rsp + 2, 16, &n) == -1);
    CHECK(sle_cmtc_capability_reply(req + 2, 12, NULL, 16, &n) == -1);
    CHECK(sle_cmtc_capability_reply(req + 2, 12, rsp + 2, 16, NULL) == -1);
}
static void terminal_in_place_abi(void) {
    uint8_t out[TERMINAL_SSAP_VALUE_MAX];
    size_t n = 0;
    /* The server ABI explicitly permits input/output overlap. */
    terminal_ssap_server server;
    CHECK(!terminal_ssap_server_init(&server, 520));
    const uint8_t request[] = {10, 0, 6, 0, 2, 3, 8, 2, 1, 0};
    memcpy(out, request, sizeof request);
    CHECK(!terminal_ssap_server_rx(&server, 1, out, sizeof request, out, sizeof out, &n));
    CHECK(n == 10 && out[4] == 3 && server.negotiated && server.mtu == 520);
    terminal_ssap_server_clear(&server);
}

int main(void) {
    terminal_in_place_abi();
    cmtc_unit();
    printf("TERMINAL protocol: %u checks PASS (offline only)\n", checks);
    return 0;
}
