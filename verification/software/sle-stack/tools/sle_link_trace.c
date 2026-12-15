/* SPDX-License-Identifier: AGPL-3.0-only */
/* Run a G-role scenario for comparison with sle_link_model.py. */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../ll/trace_receipt.h"

static sle_link_t link_state;

static int hexval(int c) {
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

/* Returns byte count or -1. */
static long parse_hex(const char *s, uint8_t *out, size_t cap) {
    size_t n = strlen(s);
    if (n % 2 || n / 2 > cap)
        return -1;
    for (size_t i = 0; i < n / 2; i++) {
        int hi = hexval(s[2 * i]), lo = hexval(s[2 * i + 1]);
        if (hi < 0 || lo < 0)
            return -1;
        out[i] = (uint8_t)(hi << 4 | lo);
    }
    return (long)(n / 2);
}

static void print_hex(const uint8_t *d, size_t n) {
    if (!n) {
        fputs("-", stdout);
        return;
    }
    for (size_t i = 0; i < n; i++)
        printf("%02x", d[i]);
}

static void print_applies(const sle_link_tx_t *tx) {
    for (int i = 0; i < tx->n_apply; i++)
        printf("APPLY %s k=%" PRId64 "\n",
               tx->apply[i].what == 1 ? "param" : "hopmap",
               tx->apply[i].k);
}

int main(int argc, char **argv) {
    int want_bits = 0;
    uint32_t crc_init = 0;
    if (argc == 4 && !strcmp(argv[2], "--bits")) {
        want_bits = 1;
        crc_init = (uint32_t)strtoul(argv[3], NULL, 16);
    } else if (argc != 2) {
        fprintf(stderr, "usage: %s SCENARIO.txt [--bits CRC_INIT_HEX]\n", argv[0]);
        return 2;
    }
    FILE *f = fopen(argv[1], "r");
    if (!f) {
        perror(argv[1]);
        return 2;
    }
    char line[8192];
    int lineno = 0, inited = 0;
    sle_link_t *l = &link_state;
    static uint8_t buf[SLE_MAX_CONNECT_PAYLOAD_BYTES];
    while (fgets(line, sizeof line, f)) {
        lineno++;
        char *nl = strchr(line, '\n');
        if (nl)
            *nl = 0;
        char *tok[16];
        int nt = 0;
        for (char *p = strtok(line, " \t\r"); p && nt < 16; p = strtok(NULL, " \t\r"))
            tok[nt++] = p;
        if (!nt || tok[0][0] == '#')
            continue;
        const char *c = tok[0];
        if (!strcmp(c, "init") && nt == 9) {
            sle_conn_sched_t s;
            uint8_t map[10];
            memset(&s, 0, sizeof s);
            s.t0_ns = strtoll(tok[1], NULL, 10);
            s.base_slot = (uint32_t)strtoul(tok[2], NULL, 10) & SLE_SLOT_MASK;
            s.period_slots = (uint32_t)strtoul(tok[3], NULL, 10);
            s.slot_ns = (int64_t)sle_sched_slot_us((uint8_t)atoi(tok[4])) * 1000;
            s.lid = (uint32_t)strtoul(tok[5], NULL, 16);
            s.sync32 = sle_sync32_from_lid(s.lid);
            if (parse_hex(tok[6], map, 10) != 10)
                goto bad;
            s.n_used = sle_hop_map_used(map, 10, s.used);
            s.timeout_ms = (uint32_t)strtoul(tok[7], NULL, 10) * 10u;
            s.intra_gap_ns = strtoll(tok[8], NULL, 10) * 1000;
            sle_link_init(l, SLE_LINK_ROLE_G, &s, crc_init);
            inited = 1;
            continue;
        }
        if (!inited)
            goto bad;
        if (!strcmp(c, "push") && nt == 3) {
            long n = parse_hex(tok[2], buf, sizeof buf);
            uint8_t *d = n > 0 ? malloc((size_t)n) : NULL;
            if (!d)
                goto bad;
            memcpy(d, buf, (size_t)n);
            if (sle_link_push(l, (uint8_t)atoi(tok[1]), d, (uint16_t)n))
                goto bad;
        } else if (!strcmp(c, "request") && nt == 2) {
            if (sle_link_ll_request(l, (uint16_t)strtoul(tok[1], NULL, 0)))
                goto bad;
        } else if (!strcmp(c, "request") && nt == 3
                   && strtoul(tok[1], NULL, 0) == SLE_CTRL_PARAM_REQ) {
            sle_param_req_t request;
            buf[0] = 0x20;
            buf[1] = 0;
            buf[2] = 27;
            if (parse_hex(tok[2], buf + 3, sizeof buf - 3) != 27
                || sle_ctrl_param_req_parse(SLE_CTRL_PARAM_REQ, buf, 30, &request)
                || sle_link_param_request(l, &request))
                goto bad;
        } else if (!strcmp(c, "hopmap") && nt == 3) {
            uint8_t map[10];
            if (parse_hex(tok[2], map, 10) != 10)
                goto bad;
            if (sle_link_hopmap_update(l, map, (uint32_t)strtoul(tok[1], NULL, 10)))
                puts("ERR hopmap");
            else
                puts("QUEUED 0x0013");
        } else if (!strcmp(c, "param") && nt == 10) {
            sle_param_update_t p = {(uint32_t)strtoul(tok[1], NULL, 10),
                                    (uint16_t)atoi(tok[2]),
                                    (uint16_t)atoi(tok[3]),
                                    (uint16_t)atoi(tok[4]),
                                    (uint16_t)atoi(tok[5]),
                                    (uint16_t)atoi(tok[6]),
                                    (uint16_t)atoi(tok[7]),
                                    (uint8_t)atoi(tok[8]),
                                    (uint8_t)atoi(tok[9])};
            if (sle_link_param_update(l, &p))
                puts("ERR param");
            else
                puts("QUEUED 0x003A");
        } else if (!strcmp(c, "disc") && nt == 2) {
            if (sle_link_disconnect(l, (uint8_t)atoi(tok[1])))
                goto bad;
            puts("QUEUED 0x001E");
        } else if (!strcmp(c, "tx") && nt == 3) {
            sle_link_tx_t tx;
            int was_down = sle_link_is_down(l);
            int r =
                sle_link_g_prepare(l, strtoll(tok[1], NULL, 10), strtoll(tok[2], NULL, 10), &tx);
            print_applies(&tx);
            if (r) {
                printf("DOWN reason=%u\n", sle_link_down_reason(l));
                (void)was_down;
                continue;
            }
            printf("TX k=%" PRId64 " t=%" PRId64 " slot=%" PRIu32
                   " phys=%u mhz=%d seed=%u ptype=%u "
                   "empty=%u sn=%u nesn=%u flow=%u len=%u data=",
                   tx.k,
                   (int64_t)tx.ev.t_ns,
                   tx.ev.slot,
                   tx.ev.phys,
                   tx.ev.mhz,
                   tx.ev.white_seed,
                   tx.ptype,
                   tx.empty,
                   tx.sn,
                   tx.nesn,
                   tx.flow,
                   tx.len);
            print_hex(tx.data, tx.len);
            putchar('\n');
            if (want_bits) {
                static uint8_t bits[SLE_MAX_FRAME_BITS];
                size_t nb = sle_link_encode(l, &tx, bits, sizeof bits);
                if (!nb)
                    goto bad;
                printf("BITS k=%" PRId64 " ", tx.k);
                for (size_t i = 0; i < nb; i++)
                    putchar('0' + bits[i]);
                putchar('\n');
            }
        } else if (!strcmp(c, "rx") && nt >= 2) {
            sle_link_rx_t rx;
            sle_link_rx_out_t o;
            memset(&rx, 0, sizeof rx);
            if (!strcmp(tok[1], "none"))
                rx.kind = SLE_RX_NONE;
            else if (!strcmp(tok[1], "hdrfail"))
                rx.kind = SLE_RX_HDRFAIL;
            else if ((!strcmp(tok[1], "bodyfail") || !strcmp(tok[1], "ok")) && nt == 8) {
                rx.kind = tok[1][0] == 'o' ? SLE_RX_OK : SLE_RX_BODYFAIL;
                rx.empty = (uint8_t)atoi(tok[2]);
                rx.sn = (uint8_t)atoi(tok[3]);
                rx.nesn = (uint8_t)atoi(tok[4]);
                rx.flow = (uint8_t)atoi(tok[5]);
                rx.ptype = (uint8_t)atoi(tok[6]);
                if (rx.kind == SLE_RX_OK) {
                    long n = strcmp(tok[7], "-") ? parse_hex(tok[7], buf, sizeof buf) : 0;
                    if (n < 0)
                        goto bad;
                    rx.data = buf;
                    rx.len = (uint16_t)n;
                } else {
                    rx.len = (uint16_t)atoi(tok[7]);
                }
            } else
                goto bad;
            trace_receive(l, &rx, &o);
            if (o.acked)
                printf("ACK sn=%u\n", o.acked_sn);
            if (o.went_down && !o.deliver) {
                printf("DOWN reason=%u\n", sle_link_down_reason(l));
                continue;
            }
            if (o.badbody)
                puts("BADBODY");
            if (o.dup)
                printf("DUP sn=%u\n", rx.sn);
            if (o.deliver) {
                printf("DELIVER ptype=%u data=", o.ptype);
                print_hex(o.data, o.len);
                putchar('\n');
                if (o.went_down)
                    printf("DOWN reason=%u\n", sle_link_down_reason(l));
            }
        } else {
            goto bad;
        }
        continue;
    bad:
        fprintf(stderr, "%s:%d: bad line\n", argv[1], lineno);
        return 2;
    }
    fclose(f);
    return 0;
}
