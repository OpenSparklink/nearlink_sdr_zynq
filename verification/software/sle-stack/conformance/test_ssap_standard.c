/* SPDX-License-Identifier: AGPL-3.0-only */
/* Independent SSAP receive conformance probes; no codec-generated oracle.
 * SSAP field references follow T/XS 20001-2025.
 * All bytes are hand-composed from the field definitions, not appendix vectors.
 * See README.md for clauses, caller limits and build instructions.
 * Run all cases, --list, or --case ID. A failed assertion ALWAYS exits nonzero;
 * expected-failure policy belongs to the integrating runner, never this file.
 */
#include "sle_ssap.h"

#include <stdio.h>
#include <string.h>

/* Checks accumulate failures: a known defect must not hide later observations.
 * Only named fields/bytes are logged (never padding or process addresses).
 * Failed parsers may leave partial output: observations are not new normative
 * expectations for that output or for inactive optional storage.
 */
#define CHECK_EQ(actual, expected)                                                                 \
    do {                                                                                           \
        long long a_ = (long long)(actual);                                                        \
        long long e_ = (long long)(expected);                                                      \
        fprintf(stderr,                                                                            \
                "  %s=%lld expected=%lld %s\n",                                                    \
                #actual,                                                                           \
                a_,                                                                                \
                e_,                                                                                \
                a_ == e_ ? "OK" : "FAIL");                                                         \
        pass &= a_ == e_;                                                                          \
    } while (0)
#define CHECK(condition) CHECK_EQ(!!(condition), 1)

static void bytes(const char *name, const uint8_t *p, size_t n) {
    fprintf(stderr, "  %s=", name);
    for (size_t i = 0; i < n; ++i)
        fprintf(stderr, "%02x", p[i]);
    fputc('\n', stderr);
}

/* Resolve a borrowed value pointer by equality, without dereferencing an
 * invalid pointer or comparing/subtracting unrelated C pointers. */
static size_t wire_offset(const uint8_t *wire, size_t n, const uint8_t *p) {
    for (size_t i = 0; i <= n; ++i)
        if (p == wire + i)
            return i;
    return n + 1;
}

static int value_matches(const uint8_t *wire,
                         size_t n,
                         const uint8_t *p,
                         size_t length,
                         const uint8_t *expected,
                         size_t expected_len) {
    size_t offset = wire_offset(wire, n, p);
    int valid = offset <= n && length <= n - offset;
    fprintf(stderr,
            "  value_span=%s offset=%zu length=%zu\n",
            valid ? "valid" : "invalid",
            offset,
            length);
    if (valid)
        bytes("value_actual", p, length);
    bytes("value_expected", expected, expected_len);
    return valid && length == expected_len && memcmp(p, expected, length) == 0;
}

static void observe_exchange(const sle_ssap_exchange_info_t *o) {
    fprintf(stderr,
            "  exchange mtu_present=%u version_present=%u ext=%u reliable=%u"
            " fragment_capable=%u multi_processing=%u mtu=%u version=%u\n",
            o->mtu_present,
            o->version_present,
            o->ext_msg_ctrl,
            o->reliable,
            o->fragment_capable,
            o->multi_processing,
            o->mtu,
            o->version);
}

static void observe_write(const sle_ssap_write_rsp_t *o, const uint8_t *wire, size_t n) {
    fprintf(stderr,
            "  write fragment=%u result=%u errors=%u count=%u echo=%u"
            " handle=%u type=%u length=%u pointer=%s offset=%zu\n",
            o->fragment,
            o->result,
            o->has_error_list,
            o->error_count,
            o->has_echo,
            o->echo.handle,
            o->echo.type,
            o->echo.value_len,
            o->echo.value ? "non-null" : "null",
            wire_offset(wire, n, o->echo.value));
    for (size_t i = 0; i < SLE_SSAP_WRITE_RSP_MAX_ERRORS; ++i)
        fprintf(stderr,
                "  error[%zu] handle=%u code=%u\n",
                i,
                o->error_handle[i],
                o->error_code[i]);
    size_t offset = wire_offset(wire, n, o->echo.value);
    if (offset <= n && o->echo.value_len <= n - offset)
        bytes("echo_actual", o->echo.value, o->echo.value_len);
}

static void observe_read(const sle_ssap_read_rsp_t *o) {
    fprintf(stderr,
            "  read fragment=%u multi=%u error=%u count=%zu single_len=%u\n",
            o->fragment,
            o->multi,
            o->error,
            o->n_item,
            o->single_len);
    /* Fixed-size initialized arrays: safe even if counts/lengths are corrupt.
     * Observing inactive bytes does not assert an inactive-storage convention. */
    bytes("single_storage", o->single_value, sizeof o->single_value);
    for (size_t i = 0; i < SLE_SSAP_READ_RSP_MAX_ITEMS; ++i) {
        fprintf(stderr,
                "  item[%zu] success=%u length=%u\n",
                i,
                o->item[i].success,
                o->item[i].length);
        bytes("item_storage", o->item[i].value, sizeof o->item[i].value);
    }
}

/* DLI_TRANSPORT.4.4.3 table 52, printed 41 / PDF 45: bit0 alone carries MTU only.
 * No extended control and no absent-version storage convention are tested.
 */
static int exchange_mtu_only(void) {
    int pass = 1;
    static const uint8_t wire[] = {0x02, 0x01, 0x08, 0x02};
    sle_ssap_exchange_info_t out = {0};
    CHECK_EQ(sle_ssap_exchange_info_parse(wire, sizeof wire, &out), SLE_SSAP_OK);
    observe_exchange(&out);
    CHECK_EQ(out.mtu_present, 1);
    CHECK_EQ(out.version_present, 0);
    CHECK_EQ(out.ext_msg_ctrl, 0);
    CHECK_EQ(out.reliable, 0);
    CHECK_EQ(out.mtu, 520);
    return pass;
}

/* Same table: presence bits 0 and 1, MTU=520, major=1/minor=0. */
static int exchange_mtu_version(void) {
    int pass = 1;
    static const uint8_t wire[] = {0x02, 0x03, 0x08, 0x02, 0x01, 0x00};
    sle_ssap_exchange_info_t out = {0};
    CHECK_EQ(sle_ssap_exchange_info_parse(wire, sizeof wire, &out), SLE_SSAP_OK);
    observe_exchange(&out);
    CHECK_EQ(out.mtu_present, 1);
    CHECK_EQ(out.version_present, 1);
    CHECK_EQ(out.ext_msg_ctrl, 0);
    CHECK_EQ(out.reliable, 0);
    CHECK_EQ(out.mtu, 520);
    CHECK_EQ(out.version, 1);
    return pass;
}

/* Both two-byte parameters advertised, but minor version byte missing. */
static int exchange_truncated_version(void) {
    int pass = 1;
    static const uint8_t wire[] = {0x02, 0x03, 0x08, 0x02, 0x01};
    sle_ssap_exchange_info_t out = {0};
    CHECK_EQ(sle_ssap_exchange_info_parse(wire, sizeof wire, &out), SLE_SSAP_TRUNCATED);
    observe_exchange(&out);
    return pass;
}

/* DLI_TRANSPORT.4.4.6 tables 76/77, printed 57-59 / PDF 61-63.
 * Request context: one value, immediate write, verify=1, handle as supplied,
 * type=0, value=11 22 33 44. Successful response has NO error count/list.
 * The parser has no request-context argument; that does not permit inventing
 * errors when result=00. The two callers below supply fixed literal PDUs.
 */
static int check_write_echo(const uint8_t *wire, size_t size, uint16_t handle) {
    int pass = 1;
    static const uint8_t expected_value[] = {0x11, 0x22, 0x33, 0x44};
    sle_ssap_write_rsp_t out = {0};
    CHECK_EQ(sle_ssap_write_rsp_parse(wire, size, &out), SLE_SSAP_OK);
    observe_write(&out, wire, size);
    CHECK_EQ(out.fragment, 3);
    CHECK_EQ(out.result, 0);
    CHECK_EQ(out.has_error_list, 0);
    CHECK_EQ(out.has_echo, 1);
    CHECK_EQ(out.echo.handle, handle);
    CHECK_EQ(out.echo.type, 0);
    CHECK_EQ(out.echo.value_len, sizeof expected_value);
    CHECK(out.echo.value != NULL);
    CHECK(value_matches(wire,
                        size,
                        out.echo.value,
                        out.echo.value_len,
                        expected_value,
                        sizeof expected_value));
    return pass;
}

static int write_success_echo_collision(void) {
    /* Nine bytes: rest=7 accidentally equals 1+3*low_byte(handle). */
    static const uint8_t wire[] = {0x0e, 0x03, 0x02, 0x01, 0x00, 0x11, 0x22, 0x33, 0x44};
    return check_write_echo(wire, sizeof wire, 0x0102);
}

static int write_success_echo_control(void) {
    /* Same value and length, valid service handle without the collision. */
    static const uint8_t wire[] = {0x0e, 0x03, 0x03, 0x01, 0x00, 0x11, 0x22, 0x33, 0x44};
    return check_write_echo(wire, sizeof wire, 0x0103);
}

/* Table 77: failed result=01, count=1, invalid handle error 04 (table 51).
 * The requested 0x0102 is assumed absent on this hypothetical server.
 */
static int write_error_list(void) {
    int pass = 1;
    static const uint8_t wire[] = {0x0e, 0x07, 0x01, 0x02, 0x01, 0x04};
    sle_ssap_write_rsp_t out = {0};
    CHECK_EQ(sle_ssap_write_rsp_parse(wire, sizeof wire, &out), SLE_SSAP_OK);
    observe_write(&out, wire, sizeof wire);
    CHECK_EQ(out.fragment, 3);
    CHECK_EQ(out.result, 1);
    CHECK_EQ(out.has_error_list, 1);
    CHECK_EQ(out.error_count, 1);
    CHECK_EQ(out.error_handle[0], 0x0102);
    CHECK_EQ(out.error_code[0], 0x04);
    CHECK_EQ(out.has_echo, 0);
    return pass;
}

/* DLI_TRANSPORT.4.4.5 table 72, printed 53-54 / PDF 57-58:
 * first info=0004: failure/error=04, NO value bytes;
 * second info=8001: success/length=1, value=aa.
 */
static int read_multi_failure_then_success(void) {
    int pass = 1;
    static const uint8_t wire[] = {0x09, 0x0f, 0x04, 0x00, 0x01, 0x80, 0xaa};
    sle_ssap_read_rsp_t out = {0};
    CHECK_EQ(sle_ssap_read_rsp_parse(wire, sizeof wire, &out), SLE_SSAP_OK);
    observe_read(&out);
    CHECK_EQ(out.fragment, 3);
    CHECK_EQ(out.multi, 1);
    CHECK_EQ(out.error, 1);
    CHECK_EQ(out.n_item, 2);
    CHECK_EQ(out.item[0].success, 0);
    CHECK_EQ(out.item[0].error_code, 4);
    CHECK_EQ(out.item[0].length, 0);
    CHECK_EQ(out.item[1].success, 1);
    CHECK_EQ(out.item[1].length, 1);
    CHECK_EQ(out.item[1].value[0], 0xaa);
    return pass;
}

/* Same table, two successful one-byte values and no global error. */
static int read_multi_success(void) {
    int pass = 1;
    static const uint8_t wire[] = {0x09, 0x07, 0x01, 0x80, 0xbb, 0x01, 0x80, 0xaa};
    sle_ssap_read_rsp_t out = {0};
    CHECK_EQ(sle_ssap_read_rsp_parse(wire, sizeof wire, &out), SLE_SSAP_OK);
    observe_read(&out);
    CHECK_EQ(out.fragment, 3);
    CHECK_EQ(out.multi, 1);
    CHECK_EQ(out.error, 0);
    CHECK_EQ(out.n_item, 2);
    CHECK_EQ(out.item[0].success, 1);
    CHECK_EQ(out.item[0].length, 1);
    CHECK_EQ(out.item[0].value[0], 0xbb);
    CHECK_EQ(out.item[1].success, 1);
    CHECK_EQ(out.item[1].length, 1);
    CHECK_EQ(out.item[1].value[0], 0xaa);
    return pass;
}

/* Same table, second successful value advertised but missing. */
static int read_multi_truncated_value(void) {
    int pass = 1;
    static const uint8_t wire[] = {0x09, 0x07, 0x01, 0x80, 0xbb, 0x01, 0x80};
    sle_ssap_read_rsp_t out = {0};
    CHECK_EQ(sle_ssap_read_rsp_parse(wire, sizeof wire, &out), SLE_SSAP_TRUNCATED);
    observe_read(&out);
    return pass;
}

/* Single failure legitimately uses a two-byte info field. Current API is
 * raw in single-value mode: preserve 04 00 plus error=1, without pretending
 * it must use the multi-item representation. Table 72 and API raw contract.
 */
static int read_single_failure_raw(void) {
    int pass = 1;
    static const uint8_t wire[] = {0x09, 0x0b, 0x04, 0x00};
    static const uint8_t expected_info[] = {0x04, 0x00};
    sle_ssap_read_rsp_t out = {0};
    CHECK_EQ(sle_ssap_read_rsp_parse(wire, sizeof wire, &out), SLE_SSAP_OK);
    observe_read(&out);
    CHECK_EQ(out.fragment, 3);
    CHECK_EQ(out.multi, 0);
    CHECK_EQ(out.error, 1);
    CHECK_EQ(out.single_error_code, 4);
    CHECK_EQ(out.single_len, sizeof expected_info);
    CHECK(memcmp(out.single_value, expected_info, sizeof expected_info) == 0);
    return pass;
}

static const struct {
    const char *id;
    int (*run)(void);
} cases[] = {
    {"SSAP-EXCHANGE-MTU-ONLY", exchange_mtu_only},
    {"SSAP-EXCHANGE-MTU-VERSION", exchange_mtu_version},
    {"SSAP-EXCHANGE-TRUNCATED-VERSION", exchange_truncated_version},
    {"SSAP-WRITE-SUCCESS-ECHO-COLLISION", write_success_echo_collision},
    {"SSAP-WRITE-SUCCESS-ECHO-CONTROL", write_success_echo_control},
    {"SSAP-WRITE-ERROR-LIST", write_error_list},
    {"SSAP-READ-MULTI-FAILURE-THEN-SUCCESS", read_multi_failure_then_success},
    {"SSAP-READ-MULTI-SUCCESS", read_multi_success},
    {"SSAP-READ-MULTI-TRUNCATED-VALUE", read_multi_truncated_value},
    {"SSAP-READ-SINGLE-FAILURE-RAW", read_single_failure_raw},
};

int main(int argc, char **argv) {
    const char *selected = NULL;
    size_t ran = 0, failed = 0;
    if (argc == 2 && strcmp(argv[1], "--list") == 0) {
        for (size_t i = 0; i < sizeof cases / sizeof cases[0]; ++i)
            puts(cases[i].id);
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "--case") == 0)
        selected = argv[2];
    else if (argc != 1) {
        fprintf(stderr, "usage: %s [--list | --case ID]\n", argv[0]);
        return 2;
    }
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; ++i) {
        if (selected && strcmp(selected, cases[i].id) != 0)
            continue;
        int passed = cases[i].run();
        printf("%s %s\n", cases[i].id, passed ? "PASS" : "FAIL");
        if (!passed)
            fprintf(stderr, "%s: assertion failed\n", cases[i].id);
        ++ran;
        failed += !passed;
    }
    if (!ran) {
        fprintf(stderr, "unknown case ID: %s\n", selected);
        return 2;
    }
    printf("SUMMARY total=%zu pass=%zu fail=%zu\n", ran, ran - failed, failed);
    return failed ? 1 : 0;
}
