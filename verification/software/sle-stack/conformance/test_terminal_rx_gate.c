/* SPDX-License-Identifier: AGPL-3.0-only
 * Feed authenticated PL result facts into the terminal/LL adapter. */
#include "terminal_runtime.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static unsigned checks;
static const char *test_case;
#define CHECK(expr)                                                                                \
    do {                                                                                           \
        ++checks;                                                                                  \
        if (!(expr)) {                                                                             \
            fprintf(stderr, "FAIL %s %s:%d: %s\n", test_case, __FILE__, __LINE__, #expr);          \
            exit(1);                                                                               \
        }                                                                                          \
    } while (0)


typedef struct {
    terminal_runtime runtime;
    sle_link_t link;
    sle_link_rx_out_t out;
    pairing_rx scratch;
} fixture;

static void init(fixture *f) {
    memset(f, 0, sizeof *f);
    f->runtime.bound = 1;
    f->runtime.pair.state = TERMINAL_T_ENCRYPTED;
    f->runtime.pair.external_cipher = 1;
    f->runtime.pair.rx_secure = f->runtime.pair.tx_secure = 1;
    f->link.have_event = 1;
    f->link.arq.has_cur = 1;
    f->runtime.tx_cached = f->runtime.tx_business = f->runtime.tx_secure = f->runtime.tx_submitted =
        1;
}

static const uint8_t message[] = {0x91, 0x42, 0x73, 0x24, 0x55};

static sle_link_rx_t received(void) {
    return (sle_link_rx_t){.kind = SLE_RX_OK,
                           .lmac_valid = 1,
                           .lmac_acked = 1,
                           .lmac_bits = 7,
                           .ptype = SLE_PTYPE_DATA,
                           .data = message,
                           .len = sizeof(message)};
}

static int deliver(fixture *f, const sle_link_rx_t *rx, int mic, uint64_t rx_count) {
    return terminal_runtime_pl_rx(&f->runtime,
                                  &f->link,
                                  rx,
                                  mic,
                                  1,
                                  rx_count,
                                  &f->out,
                                  &f->scratch,
                                  1);
}

int main(void) {
    fixture f;
    test_case = "authenticated LMAC receipt required before ARQ";
    for (unsigned i = 0; i < 4; i++) {
        init(&f);
        sle_link_rx_t rx = received();
        if (i == 1)
            rx.lmac_valid = 0;
        if (i == 2)
            rx.kind = SLE_RX_BODYFAIL;
        if (i == 3)
            f.runtime.pair.external_cipher = 0;
        sle_link_t before = f.link;
        CHECK(deliver(&f, &rx, i != 0, 1) == (i == 0 ? SLE_PAIR_ERR_MIC : SLE_PAIR_ERR_STATE));
        CHECK(!memcmp(&f.link, &before, sizeof before) && !f.out.acked && !f.out.deliver);
        CHECK(!f.runtime.protected_tx_acked && !f.runtime.protected_rx);
        CHECK(f.runtime.mic_failed == (i == 0));
    }

    test_case = "valid PL receipt, duplicate, stale counter";
    init(&f);
    sle_link_rx_t rx = received();
    CHECK(!deliver(&f, &rx, 1, 1));
    CHECK(f.out.acked && f.out.deliver && f.out.len == sizeof message
          && !memcmp(f.out.data, message, sizeof message));
    CHECK(f.runtime.protected_tx_acked == 1 && f.runtime.protected_rx == 1
          && f.runtime.mic_ok == 1);
    rx.lmac_acked = 0;
    rx.lmac_bits = 11;
    rx.data = NULL;
    rx.len = 0;
    CHECK(!deliver(&f, &rx, 1, 1));
    CHECK(f.out.dup && !f.out.deliver && !f.out.acked && f.runtime.protected_rx == 1);
    sle_link_t before = f.link;
    CHECK(deliver(&f, &rx, 1, 0) == SLE_PAIR_ERR_COUNTER);
    CHECK(!memcmp(&f.link, &before, sizeof before) && !f.out.deliver && !f.out.acked);
    printf("PASS test_terminal_rx_gate: %u receipt and ARQ checks\n", checks);
    return 0;
}
