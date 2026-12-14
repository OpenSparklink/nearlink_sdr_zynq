/* SPDX-License-Identifier: AGPL-3.0-only */
/* Exercise the PL event/service boundary and ordered upper-layer callbacks. */
#include "sle_ll_g.h"
#include "sle_access_profile.h"
#include "sle_radio_core.h"
#include "sle_wave.h"
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(x)                                                                                   \
    do {                                                                                           \
        checks++;                                                                                  \
        if (!(x)) {                                                                                \
            failures++;                                                                            \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x);                                \
        }                                                                                          \
    } while (0)
#define US(x) ((int64_t)(x) * 4)

static unsigned checks, failures;
enum {
    MAX_EVENTS = 8,
    MAX_STEPS = 64
};
enum fixture_mode {
    EMPTY_REPLY,
    DATA_REPLY,
    LONG_DATA_REPLY,
    NO_WITNESS,
    BAD_BODY,
    DUPLICATE_REPLY,
    QUEUE_ON_UP,
    PRE_EVENT_ERROR,
    QUEUE_ERROR
};

typedef struct fixture {
    sle_ll_g g;
    sle_link_t *link;
    enum fixture_mode mode;
    int64_t sample;
    unsigned submits, max_submits;
    unsigned begin, pre_event, up, deliver, peer, terminal;
    unsigned last_valid, trace_count;
    unsigned pre_valid[MAX_EVENTS];
    int stop, terminal_result, queue_result;
    unsigned accept_after_valid;
    unsigned seen_event_k[MAX_EVENTS];
    char order[MAX_STEPS];
    unsigned order_len;
    uint8_t delivered[300];
    size_t delivered_len;
    uint8_t response[3];
} fixture;

static void event(fixture *f, char code) {
    CHECK(f->order_len < sizeof f->order);
    if (f->order_len < sizeof f->order)
        f->order[f->order_len++] = code;
}

static int64_t radio_now(void *ctx) {
    return ((fixture *)ctx)->sample;
}
static const sle_radio_port_ops radio_ops = {.now = radio_now};
static int service_live(void *ctx) {
    return !((fixture *)ctx)->stop;
}
static int service_event(void *ctx,
                         const sle_link_t *link,
                         const sle_link_tx_t *tx,
                         sle_ll_g_event_result *out) {
    fixture *f = ctx;
    CHECK(link == f->link);
    f->submits++;
    f->stop = f->submits == f->max_submits;
    out->played = 1;
    out->lmac_valid = f->mode != NO_WITNESS;
    out->lmac_bits = f->mode == DUPLICATE_REPLY && f->submits > 1 ? 8 : 4;
    out->kind = f->mode == NO_WITNESS ? SLE_RX_NONE
                : f->mode == BAD_BODY ? SLE_RX_BODYFAIL
                                      : SLE_RX_OK;
    out->anchor_ns = tx->ev.t_ns;
    f->sample = sle_ns_to_samples(out->anchor_ns, RADIO_FS);
    sle_frame_t *v = &out->peer;
    v->conn_nesn = 1;
    v->conn_empty = 1;
    if (f->mode == DATA_REPLY || f->mode == LONG_DATA_REPLY || f->mode == DUPLICATE_REPLY) {
        v->conn_empty = 0;
        v->payload_len = f->mode == LONG_DATA_REPLY ? 257 : 3;
        for (size_t i = 0; i < v->payload_len; i++)
            v->payload[i] = (uint8_t)(i % 251);
        v->conn_sn = f->mode == DUPLICATE_REPLY ? 0 : ((f->submits - 1) & 1u);
    }
    return 0;
}
static int service_ok(void *ctx) {
    (void)ctx;
    return 0;
}
static int64_t service_mono(void *ctx) {
    return ((fixture *)ctx)->sample * 250;
}
static const sle_ll_g_services services = {
    .live = service_live,
    .mono_ns = service_mono,
    .pl_event = service_event,
    .stop_radio = service_ok,
};

static void upper_begin(void *ctx, sle_link_t *link) {
    fixture *f = ctx;
    f->link = link;
    f->begin++;
    event(f, 'B');
}
static int upper_pre_event(void *ctx, sle_link_t *link, unsigned valid_frames) {
    fixture *f = ctx;
    f->pre_event++;
    f->last_valid = valid_frames;
    event(f, 'P');
    if (f->pre_event <= MAX_EVENTS)
        f->pre_valid[f->pre_event - 1] = valid_frames;
    CHECK(link == f->link);
    if (f->mode == PRE_EVENT_ERROR)
        return -1;
    return 0;
}
static void upper_link_up(void *ctx, sle_link_t *link, int64_t peer_ns, int64_t event_k) {
    fixture *f = ctx;
    CHECK(link == f->link && peer_ns >= 0);
    f->up++;
    event(f, 'U');
    if (f->up <= MAX_EVENTS)
        f->seen_event_k[f->up - 1] = (unsigned)event_k;
    if (f->mode == QUEUE_ON_UP || f->mode == QUEUE_ERROR) {
        f->response[0] = 'r';
        f->response[1] = 's';
        f->response[2] = 'p';
        f->queue_result = sle_link_push(link, SLE_PTYPE_DATA, f->response, 3);
        if (f->mode == QUEUE_ERROR)
            CHECK(f->queue_result == 0);
    }
}
static void
upper_deliver(void *ctx, sle_link_t *link, uint8_t ptype, const uint8_t *data, size_t len) {
    fixture *f = ctx;
    CHECK(link == f->link && ptype == SLE_PTYPE_DATA);
    CHECK(len <= sizeof f->delivered);
    f->deliver++;
    event(f, 'D');
    if (len <= sizeof f->delivered) {
        memcpy(f->delivered, data, len);
        f->delivered_len = len;
    }
}
static void upper_peer(void *ctx, unsigned valid_frames) {
    fixture *f = ctx;
    f->peer++;
    f->last_valid = valid_frames;
    event(f, 'F');
}
static int upper_accepted(void *ctx,
                          int64_t first_ns,
                          int64_t last_ns,
                          int64_t now_ns,
                          int64_t supervision_ns,
                          unsigned valid_frames) {
    fixture *f = ctx;
    (void)first_ns;
    (void)last_ns;
    (void)now_ns;
    (void)supervision_ns;
    event(f, 'A');
    return f->accept_after_valid && valid_frames >= f->accept_after_valid;
}
static void upper_terminal(void *ctx, sle_link_t *link, int result) {
    fixture *f = ctx;
    CHECK(link == f->link);
    f->terminal++;
    f->terminal_result = result;
    event(f, 'T');
}
static void upper_trace(void *ctx, const char *kind, const char *fmt, va_list ap) {
    fixture *f = ctx;
    (void)kind;
    (void)fmt;
    (void)ap;
    f->trace_count++;
}

static void setup(fixture *f, enum fixture_mode mode, unsigned max_submits) {
    memset(f, 0, sizeof *f);
    f->mode = mode;
    f->max_submits = max_submits;
    f->g.cfg.backend = SLE_REPLY_BACKEND_PL;
    f->g.cfg.connect_seconds = 1;
    f->g.port = (sle_radio_port){.ops = &radio_ops, .ctx = f};
    f->g.services = &services;
    f->g.service_ctx = f;
    f->g.upper = (sle_ll_upper_ops){.ctx = f,
                                    .begin = upper_begin,
                                    .pre_event = upper_pre_event,
                                    .on_link_up = upper_link_up,
                                    .on_deliver = upper_deliver,
                                    .on_peer_frame = upper_peer,
                                    .accepted = upper_accepted,
                                    .terminal = upper_terminal,
                                    .trace = upper_trace};
    const uint8_t local[6] = {1, 2, 3, 4, 5, 6}, server[6] = {6, 5, 4, 3, 2, 1};
    CHECK(!radio_peer_init(&f->g.peer, local, server, 0x66a275, 0xe4004c6e, 0));
    CHECK(!sle_access_standard_profile(&f->g.peer, 125));
    sle_access_profile_config cfg = {.indication = f->g.peer.txi,
                                     .backend = SLE_REPLY_BACKEND_PL,
                                     .g_to_t_max = 115,
                                     .t_to_g_max = 115,
                                     .response_delay_us = 0};
    cfg.indication.inter_event_gap_us = 125;
    cfg.indication.start_offset_us = 40000;
    cfg.indication.event_period_slots = cfg.indication.group_period_slots = 100;
    CHECK(!sle_access_profile_build(&f->g.peer, &cfg, f->g.request, sizeof f->g.request));
}

static void run_case(enum fixture_mode mode, unsigned max_submits) {
    fixture *f = calloc(1, sizeof *f);
    if (!f)
        abort();
    setup(f, mode, max_submits);
    sle_access_plan_t plan = {.req_sync_ns = 0};
    int rc = sle_ll_g_connection(&f->g, &plan);
    CHECK(rc == -1 && f->begin == 1 && f->terminal == 1 && f->terminal_result == -1);
    CHECK(f->order_len && f->order[0] == 'B' && f->order[f->order_len - 1] == 'T');
    if (mode == EMPTY_REPLY) {
        CHECK(f->up == 1 && f->deliver == 0 && f->peer == 1);
        CHECK(f->last_valid == 1 && f->submits == 1);
    } else if (mode == NO_WITNESS || mode == BAD_BODY) {
        CHECK(f->up == 0 && f->deliver == 0);
    } else if (mode == DATA_REPLY || mode == LONG_DATA_REPLY) {
        CHECK(f->up == 1 && f->deliver == 1);
        CHECK(f->delivered_len == (mode == LONG_DATA_REPLY ? 257u : 3u));
        for (size_t i = 0; i < f->delivered_len; i++)
            CHECK(f->delivered[i] == (uint8_t)(i % 251));
        const char *u = memchr(f->order, 'U', f->order_len);
        const char *d = memchr(f->order, 'D', f->order_len);
        CHECK(u && d && u < d);
    } else if (mode == PRE_EVENT_ERROR) {
        CHECK(f->pre_event == 1 && f->submits == 0 && f->up == 0);
    } else if (mode == QUEUE_ON_UP) {
        CHECK(f->up == 1 && f->queue_result == 0 && f->submits == 2);
        CHECK(f->pre_event >= 2 && f->pre_valid[0] == 0 && f->pre_valid[1] == 1);
    } else if (mode == DUPLICATE_REPLY) {
        CHECK(f->submits == 2 && f->up == 1 && f->deliver == 1);
        CHECK(f->g.valid_received == 2 && f->peer == 2);
    }
    free(f);
}

static void reconnect_and_accept(void) {
    fixture *f = calloc(1, sizeof *f);
    if (!f)
        abort();
    setup(f, EMPTY_REPLY, 1);
    sle_access_plan_t plan = {.req_sync_ns = 0};
    CHECK(sle_ll_g_connection(&f->g, &plan) == -1);
    CHECK(f->begin == 1 && f->up == 1 && f->terminal == 1);
    f->stop = 0;
    f->sample = 0;
    f->submits = 0;
    CHECK(sle_ll_g_connection(&f->g, &plan) == -1);
    CHECK(f->begin == 2 && f->up == 2 && f->terminal == 2);
    free(f);

    f = calloc(1, sizeof *f);
    if (!f)
        abort();
    setup(f, EMPTY_REPLY, 2);
    f->accept_after_valid = 2;
    CHECK(sle_ll_g_connection(&f->g, &plan) == 0);
    CHECK(f->begin == 1 && f->up == 1 && f->peer == 2);
    CHECK(f->terminal == 1 && f->terminal_result == 0);
    free(f);
}

int main(void) {
    run_case(EMPTY_REPLY, 1);
    run_case(DATA_REPLY, 1);
    run_case(LONG_DATA_REPLY, 1);
    run_case(NO_WITNESS, 1);
    run_case(BAD_BODY, 1);
    run_case(PRE_EVENT_ERROR, 1);
    run_case(QUEUE_ON_UP, 2);
    run_case(DUPLICATE_REPLY, 2);
    reconnect_and_accept();
    printf("gnode_engine LL upper ops: %u checks, %u failures\n", checks, failures);
    return failures ? 1 : 0;
}
