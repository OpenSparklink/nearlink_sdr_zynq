/* SPDX-License-Identifier: AGPL-3.0-only */
/* Independent access/LL conformance probes. No production fixes or xfails.
 *
 * Local baseline (page numbers are printed/PDF, PDF starts at 1):
 * GB/T 46803.2-2025 6.1.4.2 Fig.5/Table 3 pp.8-9/16-17:
 *   channel 0..7, offset 8..19, frame 20..23, bandwidth 24..25,
 *   pilot 26..27, clock 28..30, unit 31 (0=125us, 1=1250us).
 * T/XS 10002-2025 V2.1.1 7.1.4.1 Table 27 pp.88-89/96-97 agrees.
 * GB/T 46803.2-2025 6.1.4.3 Fig.6/Table 4 pp.9-10/17-18:
 *   one six-byte prefix, followed by selectors and optional six-byte IDs.
 * T/XS 10002-2025 V2.1.1 7.1.4.2 Table 28 pp.89-90/97-98 agrees.
 *
 * All bytes below are original, hand-selected fixtures, NOT standard annex
 * vectors, captured WS63 packets, or outputs of a production/reference codec.
 * Parser inputs and builder expectations are literals; there is no roundtrip.
 * See README.md for coverage and integration boundaries.
 */
#include "sle_access.h"

#include <inttypes.h>
#include <stdio.h>
#include <string.h>

/* Vector 0 also matches the current T advertiser's semantic values.
 * Vector 1 separates bit31 from bit8: even offset (bit8=0), unit=1. Other fields zero
 * select the type-1/1-MHz profile.
 */
static const sle_resource_word_t words[] = {
    {.channel = 22, .unit = 0, .offset = 160},
    {.channel = 22, .unit = 1, .offset = 294},
};
static const uint32_t standard_words[] = {UINT32_C(0x0000a016), UINT32_C(0x80012616)};

/* Prefix: request 2500us, maximum 64 bytes, response 6250us, negotiable
 * T (GT=0), THREE request windows. Window count deliberately differs from
 * the ONE or TWO resource selectors. Selectors: 00=query/no data/no ID;
 * 05=access/carry-info 1/no ID; e0/e5=the same with private ID type 6 and ID.
 * No identity bytes come from an actual device.
 */
static const uint8_t single_bytes[] = {0xc4, 0x09, 0x40, 0x6a, 0x18, 0x0c, 0x05};
static const uint8_t two_no_id_bytes[] = {0xc4, 0x09, 0x40, 0x6a, 0x18, 0x0c, 0x00, 0x05};
static const uint8_t mixed_id_bytes[] =
    {0xc4, 0x09, 0x40, 0x6a, 0x18, 0x0c, 0xe5, 0x02, 0x13, 0x24, 0x35, 0x46, 0x57, 0x00};
static const uint8_t two_id_bytes[] = {0xc4, 0x09, 0x40, 0x6a, 0x18, 0x0c, 0xe0, 0x02, 0x13, 0x24,
                                       0x35, 0x46, 0x57, 0xe5, 0x68, 0x79, 0x2a, 0x3b, 0x4c, 0x5d};
/* Explicitly marked ID with only five bytes: a structural negative control. */
static const uint8_t short_id_bytes[] =
    {0xc4, 0x09, 0x40, 0x6a, 0x18, 0x0c, 0xe5, 0x02, 0x13, 0x24, 0x35, 0x46};

/* The existing API duplicates prefix fields in each in-memory array entry.
 * Project the standard's one shared prefix into each entry; on build all
 * entries agree. This tests a wire rule, not unequal-prefix error policy.
 */
#define PREFIX .req_offset_us = 2500, .req_max_len = 64, .rsp_offset_us = 6250, .gt = 0, .count = 3
static const sle_access_resource_t single_units[] = {{PREFIX, .req_type = 1, .carry_info = 1}};
static const sle_access_resource_t two_no_id_units[] = {{PREFIX, .req_type = 0, .carry_info = 0},
                                                        {PREFIX, .req_type = 1, .carry_info = 1}};
static const sle_access_resource_t mixed_id_units[] = {
    {PREFIX,
     .req_type = 1,
     .carry_info = 1,
     .peer_id_type = 6,
     .id_present = 1,
     .peer_id = {0x02, 0x13, 0x24, 0x35, 0x46, 0x57}},
    {PREFIX, .req_type = 0, .carry_info = 0}};
static const sle_access_resource_t two_id_units[] = {
    {PREFIX,
     .req_type = 0,
     .carry_info = 0,
     .peer_id_type = 6,
     .id_present = 1,
     .peer_id = {0x02, 0x13, 0x24, 0x35, 0x46, 0x57}},
    {PREFIX,
     .req_type = 1,
     .carry_info = 1,
     .peer_id_type = 6,
     .id_present = 1,
     .peer_id = {0x68, 0x79, 0x2a, 0x3b, 0x4c, 0x5d}}};
#undef PREFIX

struct list_fixture {
    const uint8_t *bytes;
    size_t len;
    const sle_access_resource_t *units;
    size_t count;
};
static const struct list_fixture lists[] = {
    {single_bytes, sizeof single_bytes, single_units, 1},
    {two_no_id_bytes, sizeof two_no_id_bytes, two_no_id_units, 2},
    {mixed_id_bytes, sizeof mixed_id_bytes, mixed_id_units, 2},
    {two_id_bytes, sizeof two_id_bytes, two_id_units, 2},
};

enum probe {
    WORD_ENCODE,
    WORD_DECODE,
    LIST_PARSE,
    LIST_BUILD,
    SHORT_ID,
    SMALL_CAP
};
struct test_case {
    const char *id;
    enum probe probe;
    unsigned fixture;
};
static const struct test_case cases[] = {
    {"LINK-STANDARD-WORD-STD-U0-ENC", WORD_ENCODE, 0},
    {"LINK-STANDARD-WORD-STD-U0-DEC", WORD_DECODE, 0},
    {"LINK-STANDARD-WORD-STD-U1-ENC", WORD_ENCODE, 1},
    {"LINK-STANDARD-WORD-STD-U1-DEC", WORD_DECODE, 1},
    {"LINK-STANDARD-LIST-SINGLE-PARSE", LIST_PARSE, 0},
    {"LINK-STANDARD-LIST-SINGLE-BUILD", LIST_BUILD, 0},
    {"LINK-STANDARD-LIST-TWO-NOID-PARSE", LIST_PARSE, 1},
    {"LINK-STANDARD-LIST-TWO-NOID-BUILD", LIST_BUILD, 1},
    {"LINK-STANDARD-LIST-MIXED-ID-PARSE", LIST_PARSE, 2},
    {"LINK-STANDARD-LIST-MIXED-ID-BUILD", LIST_BUILD, 2},
    {"LINK-STANDARD-LIST-TWO-ID-PARSE", LIST_PARSE, 3},
    {"LINK-STANDARD-LIST-TWO-ID-BUILD", LIST_BUILD, 3},
    {"LINK-STANDARD-LIST-SHORT-ID-CONTROL", SHORT_ID, 0},
    {"LINK-STANDARD-LIST-SMALL-CAP-CONTROL", SMALL_CAP, 0},
};

static int same_word(const sle_resource_word_t *a, const sle_resource_word_t *b) {
    return (a->channel == b->channel) & (a->unit == b->unit) & (a->offset == b->offset)
           & (a->frame_type == b->frame_type) & (a->bandwidth == b->bandwidth)
           & (a->pilot == b->pilot) & (a->clock_accuracy == b->clock_accuracy);
}

static int same_unit(const sle_access_resource_t *a, const sle_access_resource_t *b) {
    return (a->req_offset_us == b->req_offset_us) & (a->req_max_len == b->req_max_len)
           & (a->rsp_offset_us == b->rsp_offset_us) & (a->gt == b->gt) & (a->count == b->count)
           & (a->req_type == b->req_type) & (a->carry_info == b->carry_info)
           & (a->peer_id_type == b->peer_id_type) & (a->id_present == b->id_present)
           & (!b->id_present || memcmp(a->peer_id, b->peer_id, 6) == 0);
}

static void observe_bytes(const char *name, const uint8_t *p, size_t n) {
    printf("  %s=", name);
    for (size_t i = 0; i < n; ++i)
        printf("%02x", p[i]);
    putchar('\n');
}

static void observe_unit(size_t index, const sle_access_resource_t *u) {
    printf("  unit[%zu] req_offset=%u req_max_len=%u rsp_offset=%u gt=%u count=%u"
           " req_type=%u carry_info=%u peer_id_type=%u id_present=%u\n",
           index,
           u->req_offset_us,
           u->req_max_len,
           u->rsp_offset_us,
           u->gt,
           u->count,
           u->req_type,
           u->carry_info,
           u->peer_id_type,
           u->id_present);
    observe_bytes("peer_id", u->peer_id, sizeof u->peer_id);
}

static int word_probe(const struct test_case *t) {
    uint32_t expected = standard_words[t->fixture];
    const sle_resource_word_t *want = &words[t->fixture];
    int rc, pass;
    if (t->probe == WORD_ENCODE) {
        uint32_t got = UINT32_C(0xdeadbeef);
        rc = sle_resource_word_encode(want, &got);
        pass = (rc == SLE_ACC_OK) & (got == expected);
        printf("%s %s rc=%d expected=0x%08" PRIx32 " actual=0x%08" PRIx32 "\n",
               t->id,
               pass ? "PASS" : "FAIL",
               rc,
               expected,
               got);
    } else {
        sle_resource_word_t got = {0};
        sle_resource_word_decode(expected, &got);
        rc = SLE_ACC_OK;
        pass = (rc == SLE_ACC_OK) & same_word(&got, want);
        printf("%s %s rc=%d wire=0x%08" PRIx32
               " expected_unit=%u actual_unit=%u expected_offset=%u actual_offset=%u"
               " actual_channel=%u actual_frame=%u actual_bw=%u actual_pilot=%u actual_clock=%u\n",
               t->id,
               pass ? "PASS" : "FAIL",
               rc,
               expected,
               want->unit,
               got.unit,
               want->offset,
               got.offset,
               got.channel,
               got.frame_type,
               got.bandwidth,
               got.pilot,
               got.clock_accuracy);
    }
    return pass;
}

static int list_probe(const struct test_case *t) {
    const struct list_fixture *f = &lists[t->fixture];
    sle_access_resource_t got[2] = {{0}};
    size_t n = 0;
    int pass;
    if (t->probe == LIST_PARSE || t->probe == SHORT_ID) {
        int truncated = t->probe == SHORT_ID;
        int rc = sle_access_resource_parse(truncated ? short_id_bytes : f->bytes,
                                           truncated ? sizeof short_id_bytes : f->len,
                                           got,
                                           2,
                                           &n);
        int fields = 1;
        /* Compare expected slots even after a status/count failure. Both slots
         * were initialized; never index using a possibly corrupt returned n. */
        for (size_t i = 0; i < f->count; ++i)
            fields &= same_unit(&got[i], &f->units[i]);
        pass = truncated ? rc == SLE_ACC_TRUNCATED : (rc == SLE_ACC_OK) & (n == f->count) & fields;
        printf(
            "%s %s expected_rc=%d actual_rc=%d count_out=%zu expected_count=%zu fields_match=%d\n",
            t->id,
            pass ? "PASS" : "FAIL",
            truncated ? SLE_ACC_TRUNCATED : SLE_ACC_OK,
            rc,
            n,
            f->count,
            fields);
        for (size_t i = 0; i < 2; ++i)
            observe_unit(i, &got[i]);
    } else {
        uint8_t out[64];
        memset(out, 0xa5, sizeof out);
        int small = t->probe == SMALL_CAP;
        size_t cap = small ? sizeof single_bytes - 1 : sizeof out;
        n = sle_access_resource_build(f->units, f->count, out, cap);
        int bytes_match = memcmp(out, f->bytes, f->len) == 0;
        pass = small ? n == 0 : (n == f->len) & bytes_match;
        /* A bad length must not hide changed bytes. A complete successful
         * result consists of the expected bytes and untouched remaining storage;
         * on capacity failure only writes beyond capacity are forbidden here. */
        size_t guard_start = small ? cap : f->len;
        for (size_t i = guard_start; i < sizeof out; ++i)
            pass &= out[i] == 0xa5;
        printf("%s %s expected_len=%zu actual_len=%zu bytes_match=%d\n",
               t->id,
               pass ? "PASS" : "FAIL",
               small ? (size_t)0 : f->len,
               n,
               bytes_match);
        observe_bytes("actual_storage", out, sizeof out);
        observe_bytes("expected_bytes", f->bytes, f->len);
    }
    return pass;
}

int main(int argc, char **argv) {
    const size_t count = sizeof cases / sizeof cases[0];
    if (argc == 2 && strcmp(argv[1], "--list") == 0) {
        for (size_t i = 0; i < count; ++i)
            puts(cases[i].id);
        return 0;
    }
    if (argc > 2) {
        fprintf(stderr, "usage: %s [--list|CASE_ID]\n", argv[0]);
        return 2;
    }
    unsigned passed = 0, failed = 0;
    for (size_t i = 0; i < count; ++i) {
        const struct test_case *t = &cases[i];
        if (argc == 2 && strcmp(argv[1], t->id) != 0)
            continue;
        int ok = t->probe == WORD_ENCODE || t->probe == WORD_DECODE ? word_probe(t) : list_probe(t);
        if (ok)
            ++passed;
        else
            ++failed;
    }
    if (!passed && !failed) {
        fprintf(stderr, "unknown case: %s\n", argv[1]);
        return 2;
    }
    printf("LINK-STANDARD-SUMMARY PASS=%u FAIL=%u SKIP=0\n", passed, failed);
    return failed ? 1 : 0;
}
