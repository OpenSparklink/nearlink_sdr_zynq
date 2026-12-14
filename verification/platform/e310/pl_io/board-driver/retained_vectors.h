/* SPDX-License-Identifier: GPL-2.0-only */
/* Driver-only host tests. No kernel module, bus access or runtime library. */
#include <assert.h>
#include <endian.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "sle_io_uapi.h"

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int64_t s64;
#define le16_to_cpu le16toh
#define le32_to_cpu le32toh
#define le64_to_cpu le64toh
#define cpu_to_le16 htole16
#define cpu_to_le32 htole32
#define cpu_to_le64 htole64
#define U32_MAX UINT32_MAX
#define BIT(n) (1U << (n))

static const void *memchr_inv(const void *p, int value, size_t len) {
    const unsigned char *b = p;
    for (size_t i = 0; i < len; i++)
        if (b[i] != (unsigned char)value)
            return b + i;
    return NULL;
}

#include "driver-functions.h"

#define SLIO_CONTEXT_DESC_WORDS 8U
#define SLIO_FRAME_DESC_WORDS 4U
#define SLIO_EVENT_DESC_WORDS 10U

static inline int slio_retained_result_copy(struct slio_retained_ledger *l, u64 id, bool acquire) {
    struct slio_retained_result_entry *e = slio_retained_result_find(l, id);
    if (!e)
        return -ESTALE;
    if (acquire) {
        if (e->state != SLIO_RETAINED_HELD)
            return -EAGAIN;
        if (e->copy_refs == U32_MAX)
            return -EOVERFLOW;
        e->copy_refs++;
    } else {
        if (!e->copy_refs)
            return -EINVAL;
        e->copy_refs--;
    }
    return 0;
}

static inline int slio_retained_result_drained(struct slio_retained_ledger *l, u64 id, u32 token) {
    struct slio_retained_result_entry *e = slio_retained_result_find(l, id);
    if (!e || e->token != token)
        return -ESTALE;
    e->producer_drained = true;
    return 0;
}

/* First fault immutable, even after ACK. Additional fault transitions are
 * counted separately; the caller detects transitions, not asserted cycles. */
static inline int slio_retained_fault(struct slio_retained_ledger *l,
                                      const struct slio_retained_facts *observed) {
    struct slio_retained_facts f = *observed;
    struct slio_result terminal;
    int ret;
    if (l->results[0].state != SLIO_RETAINED_RESERVED) {
        if (l->subsequent_faults != U32_MAX)
            l->subsequent_faults++;
        return 0;
    }
    f.identity = l->results[0].identity;
    f.result_id = 1;
    f.result_kind = SLIO_RESULT_FAULT;
    ret = slio_retained_result_encode(&terminal, &f);
    return ret ?: slio_retained_result_settle(l, &terminal, 0);
}

/* Three retained identities: ordinary, EVENT and latest rejection. Request
 * storage belongs to the caller and stays immutable until explicit retirement.
 * A terminal is fetched through result_id; replay returns its original voucher.
 */
enum {
    SLIO_RETAINED_ATTEMPTED,
    SLIO_RETAINED_ACCEPTED,
    SLIO_RETAINED_REJECTED
};
struct slio_retained_disposition {
    u32 state, ack;
    u64 result_id;
    struct slio_reject rejection;
};
struct slio_retained_command_entry {
    u64 id;
    const void *request;
    u32 bytes;
    struct slio_retained_disposition disposition;
};
struct slio_retained_commands {
    u64 attempted_high;
    struct slio_retained_command_entry entries[3];
};

/* 1 = new trusted attempt, 0 = exact replay, negatives never execute. */
static inline int slio_retained_command_check(const struct slio_retained_commands *c,
                                              u64 id,
                                              const void *request,
                                              u32 bytes,
                                              struct slio_retained_disposition *original) {
    unsigned int i;
    if (!id || !request || bytes < sizeof(struct slio_header))
        return -EINVAL;
    for (i = 0; i < 3; i++) {
        const struct slio_retained_command_entry *e = &c->entries[i];
        if (e->id != id)
            continue;
        if (e->bytes != bytes || memcmp(e->request, request, bytes))
            return -EEXIST; /* SLIO_REASON_ID_CONFLICT */
        *original = e->disposition;
        return 0;
    }
    return id <= c->attempted_high ? -ESTALE : 1;
}

/* Retire on trusted attempt, including a rejection, before any doorbell. */
static inline int
slio_retained_command_record(struct slio_retained_commands *c,
                             unsigned int slot,
                             u64 id,
                             const void *request,
                             u32 bytes,
                             const struct slio_retained_disposition *disposition) {
    struct slio_retained_disposition original;
    int ret = slio_retained_command_check(c, id, request, bytes, &original);
    if (ret != 1)
        return ret < 0 ? ret : -EALREADY;
    if (slot >= 3 || disposition->state > SLIO_RETAINED_REJECTED)
        return -EINVAL;
    if (le64_to_cpu(((const struct slio_header *)request)->command_id) != id)
        return -EINVAL;
    if (c->entries[slot].id)
        return -EAGAIN;
    c->attempted_high = id;
    c->entries[slot] = (struct slio_retained_command_entry){.id = id,
                                                            .request = request,
                                                            .bytes = bytes,
                                                            .disposition = *disposition};
    return 0;
}

static inline int
slio_retained_command_complete(struct slio_retained_commands *c,
                               u64 id,
                               const struct slio_retained_disposition *disposition) {
    unsigned int i;
    if (disposition->state != SLIO_RETAINED_ACCEPTED
        && disposition->state != SLIO_RETAINED_REJECTED)
        return -EINVAL;
    for (i = 0; i < 3; i++)
        if (c->entries[i].id == id && id) {
            if (c->entries[i].disposition.state != SLIO_RETAINED_ATTEMPTED)
                return -EALREADY;
            c->entries[i].disposition = *disposition;
            return 0;
        }
    return -ESTALE;
}

static inline int slio_retained_command_retire(struct slio_retained_commands *c, u64 id) {
    unsigned int i;
    for (i = 0; i < 3; i++)
        if (c->entries[i].id == id && id) {
            if (c->entries[i].disposition.state == SLIO_RETAINED_ATTEMPTED)
                return -EAGAIN;
            memset(&c->entries[i], 0, sizeof(c->entries[i]));
            return 0;
        }
    return id && id <= c->attempted_high ? 0 : -ESTALE;
}

struct slio_retained_rx_slot {
    struct slio_ref frame;
    u64 results[SLIO_RETAINED_RESULT_SLOTS];
    u32 result_count, acked_mask, copy_refs;
    bool occupied, release_requested, producer_accesses_drained;
};

static inline bool slio_retained_rx_reclaim(struct slio_retained_rx_slot *s) {
    if (s->occupied && s->release_requested && s->acked_mask == (1U << s->result_count) - 1
        && !s->copy_refs && s->producer_accesses_drained)
        s->occupied = false;
    return !s->occupied;
}

/* Establish every referencing result before publication. No late attachment. */
static inline int slio_retained_rx_reserve(struct slio_retained_rx_slot *s,
                                           const struct slio_ref *frame,
                                           const u64 *results,
                                           u32 count) {
    u32 i, j;
    if (s->occupied)
        return -EAGAIN;
    if (!frame->id || !slio_retained_ref_valid(frame, SLIO_FRAME) || !count
        || count > SLIO_RETAINED_RESULT_SLOTS)
        return -EINVAL;
    if (le64_to_cpu(frame->id) < le64_to_cpu(s->frame.id)
        || (s->frame.id == frame->id
            && le32_to_cpu(frame->generation) <= le32_to_cpu(s->frame.generation)))
        return -ESTALE;
    for (i = 0; i < count; i++) {
        if (!results[i])
            return -EINVAL;
        for (j = 0; j < i; j++)
            if (results[j] == results[i])
                return -EINVAL;
    }
    memset(s, 0, sizeof(*s));
    s->frame = *frame;
    memcpy(s->results, results, count * sizeof(*results));
    s->result_count = count;
    s->occupied = true;
    return 0;
}

static inline int slio_retained_rx_ack(struct slio_retained_rx_slot *s, u64 result_id) {
    u32 i;
    for (i = 0; i < s->result_count; i++)
        if (s->results[i] == result_id) {
            s->acked_mask |= 1U << i;
            slio_retained_rx_reclaim(s);
            return 0;
        }
    return -ESTALE;
}

static inline int slio_retained_rx_release(struct slio_retained_rx_slot *s,
                                           const struct slio_ref *frame) {
    if (!s->frame.id || memcmp(&s->frame, frame, sizeof(*frame)))
        return -ESTALE;
    s->release_requested = true;
    return slio_retained_rx_reclaim(s) ? 0 : -EAGAIN; /* NOT_READY, with intent retained */
}

/* Caller first validates immutable publication. RELEASE prevents new copies;
 * a copy already pinned can finish after ACK. */
static inline int
slio_retained_rx_copy(struct slio_retained_rx_slot *s, const struct slio_ref *frame, bool acquire) {
    if (!s->occupied || memcmp(&s->frame, frame, sizeof(*frame)))
        return -ESTALE;
    if (acquire) {
        if (s->release_requested)
            return -EAGAIN;
        if (s->copy_refs == U32_MAX)
            return -EOVERFLOW;
        s->copy_refs++;
    } else {
        if (!s->copy_refs)
            return -EINVAL;
        s->copy_refs--;
        slio_retained_rx_reclaim(s);
    }
    return 0;
}

static inline int slio_retained_rx_drained(struct slio_retained_rx_slot *s,
                                           const struct slio_ref *frame) {
    if (!s->frame.id || memcmp(&s->frame, frame, sizeof(*frame)))
        return -ESTALE;
    s->producer_accesses_drained = true;
    slio_retained_rx_reclaim(s);
    return 0;
}

/* Oldest (target 0) or exact settled, unacknowledged identity. */
static inline struct slio_retained_result_entry *slio_retained_held(struct slio_retained_ledger *l,
                                                                    u64 target) {
    struct slio_retained_result_entry *best = NULL;
    unsigned int i;
    for (i = 0; i < SLIO_RETAINED_RESULT_SLOTS; i++) {
        struct slio_retained_result_entry *e = &l->results[i];
        if (e->state != SLIO_RETAINED_HELD || (target && e->id != target))
            continue;
        if (!best || e->id < best->id)
            best = e;
    }
    return best;
}

static inline unsigned int slio_retained_rx_settled(const struct slio_retained_ledger *l) {
    return (l->results[SLIO_RETAINED_PEER_SLOT].state == SLIO_RETAINED_HELD)
           + (l->results[SLIO_RETAINED_SELF_SLOT].state == SLIO_RETAINED_HELD);
}

/* Which open identities one collector pass asks the PL for, oldest first.
 * irq = 0x078 (bit 0 PL holds a result, bit 2 fault record pending);
 * commands = 0x0a0 bit 0; rx_held = 0x0a4; terminal = 0x12c bit 1. Only
 * RESERVED, accepted entries qualify: a settled identity is never asked for
 * again (settle once), so a FETCH that finds it serves the kernel copy. */
static inline unsigned int slio_retained_collect_plan(const struct slio_retained_ledger *l,
                                                      u32 irq,
                                                      u32 commands,
                                                      u32 rx_held,
                                                      bool terminal,
                                                      u64 *ids) {
    unsigned int i, j, n = 0, settled_rx = slio_retained_rx_settled(l);
    const struct slio_retained_result_entry *e;
    if ((irq & 4) && l->results[SLIO_RETAINED_FAULT_SLOT].state == SLIO_RETAINED_RESERVED)
        ids[n++] = 1;
    for (i = SLIO_RETAINED_COMMAND_SLOT; (irq & 1) && i < SLIO_RETAINED_RESULT_SLOTS; i++) {
        e = &l->results[i];
        if (!e->id || e->state != SLIO_RETAINED_RESERVED || !e->accepted)
            continue;
        if (i == SLIO_RETAINED_COMMAND_SLOT ? !(commands & 1)
            : i == SLIO_RETAINED_EVENT_SLOT ? !terminal && ((commands & 1) || rx_held)
                                            : rx_held <= settled_rx)
            continue;
        for (j = n; j && ids[j - 1] > e->id; j--)
            ids[j] = ids[j - 1];
        ids[j] = e->id;
        n++;
    }
    return n;
}

/* Exercise the actual serialized DMA operations over host-owned words.
 * The barriers here make no assertions about device memory ordering. */
typedef u32 dma_addr_t;
#define U16_MAX UINT16_MAX
#define __ffs(x) __builtin_ctzl(x)
#define max(a, b) ((a) > (b) ? (a) : (b))
#define dma_rmb() ((void)0)
#define dma_wmb() ((void)0)
#define mb() ((void)0)
#define PL_IO_QUARANTINED 3
struct slio_retained_state {
    struct slio_retained_ledger ledger;
};
struct pl_io_rx {
#include "dma-fields.h"
    struct {
        int owner;
    } info;
    struct slio_retained_state *io_retained_state;
    u64 io_retained_ids[3];
    u32 io_command_token;
    void *io;
};

static u32 readl(const void *p) {
    return *(const u32 *)p;
}
static void writel(u32 v, void *p) {
    *(u32 *)p = v;
}
static int slio_dma_fail(struct pl_io_rx *rx, int err) {
    rx->io_retained_state->ledger.quarantined = true;
    return err;
}
static int slio_transport_fetch(struct pl_io_rx *rx, const __le32 *cq) {
    (void)rx;
    (void)cq;
    return -EOPNOTSUPP; /* Only command receipts are used here. */
}
#include "dma-functions.h"

static void dma_checks(const u32 *desc) {
    static __le32 pool[SLIO_DMA_BYTES / sizeof(__le32)];
    u32 regs[SLIO_APERTURE / 4] = {0};
    struct slio_retained_state retained = {0};
    struct pl_io_rx rx = {.io = regs,
                          .io_retained_state = &retained,
                          .dma_cpu = pool,
                          .dma_active = true};
    const __le32 data[] = {htole32(0x12345678)};
    assert(slio_dma_enqueue(&rx, SLIO_DMA_OP_CMD, desc, 4, data, 3) == -EINVAL);
    regs[SLIO_REG_DMA_SQ_HEAD / 4] = SLIO_DMA_RING_DEPTH;
    assert(slio_dma_enqueue(&rx, SLIO_DMA_OP_CMD, desc, 4, data, sizeof(data)) == -EBUSY);
    for (unsigned i = 0; i < 2 * SLIO_DMA_RING_DEPTH + 1; i++) {
        unsigned slot = i % SLIO_DMA_RING_DEPTH;
        regs[SLIO_REG_DMA_SQ_HEAD / 4] = rx.dma_sq_tail;
        assert(!slio_dma_enqueue(&rx, SLIO_DMA_OP_CMD, desc, 4, data, sizeof(data)));
        assert(rx.dma_waiting && !rx.dma_wait_done && rx.dma_tx_slot_bitmap == 1);
        const __le32 *sq = pool + slot * 16;
        assert(le32toh(sq[0]) == i + 1 && le32toh(sq[2]) == 16);
        for (unsigned j = 0; j < 4; j++)
            assert(le32toh(sq[4 + j]) == desc[j]);
        assert(pool[SLIO_DMA_TX_OFFSET / 4] == data[0]);
        __le32 *cq = pool + SLIO_DMA_CQ_OFFSET / 4 + slot * 16;
        cq[0] = htole32(SLIO_DMA_CQ_CMD_ACK);
        cq[1] = sq[0];
        cq[15] = htole32(SLIO_DMA_CQ_MAGIC | ((i / SLIO_DMA_RING_DEPTH) & 1));
        regs[SLIO_REG_DMA_CQ_HEAD / 4] = (i + 1) & SLIO_DMA_RING_MASK;
        assert(slio_dma_pending(&rx));
        assert(!slio_dma_drain_cq(&rx));
        assert(rx.dma_wait_done && !rx.dma_tx_slot_bitmap && !slio_dma_pending(&rx));
        assert(regs[SLIO_REG_DMA_CQ_TAIL / 4] == rx.dma_cq_tail);
        rx.dma_waiting = false;
    }
    /* An old completion cannot retire the next command or its pool slot. */
    assert(!slio_dma_enqueue(&rx, SLIO_DMA_OP_CMD, desc, 4, data, sizeof(data)));
    regs[SLIO_REG_DMA_CQ_HEAD / 4]++;
    assert(slio_dma_drain_cq(&rx) == -EPROTO);
    assert(slio_retained_quarantined(&rx) && !rx.dma_wait_done && rx.dma_tx_slot_bitmap == 1);
}

static void descriptor_checks(FILE *out) {
    struct slio_transport_state v = {.ctx_tag16 = {[3] = 7}, .conn_tag16 = {[3] = 17}};
    struct slio_context c = {.rx_crc = SLIO_CRC32,
                             .rx_lid = htole32(0x66a275),
                             .rx_crc_init = htole32(0x551234),
                             .max_rx_wire = htole16(255),
                             .max_tx_wire = htole16(2047),
                             .slot_samples = htole32(40),
                             .ifs_samples = htole32(16)};
    struct slio_frame f = {.data_bytes = htole32(251), .packet_class = htole16(SLIO_LL_DATA)};
    struct slio_transport_event ev = {.tag = 9,
                                      .offer = 11,
                                      .event = {.action = htole16(SLIO_RX_THEN_REPLY),
                                                .rx_seed = htole16(77),
                                                .tx_seed = htole16(33),
                                                .rx_open_sample = htole64(123),
                                                .rx_close_sample = htole64(300),
                                                .submit_by_sample = htole64(100),
                                                .event_end_sample = htole64(600),
                                                .guard_samples = htole32(2)}};
    struct slio_event_metadata m = {.comp = -12, .pre = 15};
    u32 context[SLIO_CONTEXT_DESC_WORDS], frame[SLIO_FRAME_DESC_WORDS],
        event[SLIO_EVENT_DESC_WORDS];
    slio_transport_context_encode(context, &c, 3, &v);
    slio_transport_frame_encode(frame, &f, 1, 5, false);
    slio_transport_event_encode(event, &ev, &m, &c, 3);
    dma_checks(frame);
    for (unsigned i = 0; i < SLIO_CONTEXT_DESC_WORDS; i++)
        context[i] = htole32(context[i]);
    for (unsigned i = 0; i < SLIO_FRAME_DESC_WORDS; i++)
        frame[i] = htole32(frame[i]);
    for (unsigned i = 0; i < SLIO_EVENT_DESC_WORDS; i++)
        event[i] = htole32(event[i]);
    assert(fwrite(context, sizeof(context), 1, out) == 1);
    assert(fwrite(frame, sizeof(frame), 1, out) == 1);
    assert(fwrite(event, sizeof(event), 1, out) == 1);
    for (unsigned n = 1; n <= 2047; n++) {
        f.data_bytes = htole32(n);
        slio_transport_frame_encode(frame, &f, 0, 0xffff, true);
        assert(frame[2] == ((n << 16) | 0xffff) && frame[3] == ((n << 9) | 3));
    }
}

static void frame_checks(void) {
    struct slio_retained_rx_slot slot = {0};
    struct slio_ref frame = {.id = htole64(42),
                             .generation = htole32(1),
                             .kind = htole16(SLIO_FRAME)};
    u64 ids[] = {2, 3};
    assert(!slio_retained_rx_reserve(&slot, &frame, ids, 2));
    assert(!slio_retained_rx_copy(&slot, &frame, true));
    assert(slio_retained_rx_release(&slot, &frame) == -EAGAIN);
    assert(slio_retained_rx_copy(&slot, &frame, true) == -EAGAIN);
    assert(!slio_retained_rx_drained(&slot, &frame));
    assert(!slio_retained_rx_ack(&slot, 2));
    assert(!slio_retained_rx_ack(&slot, 3));
    assert(slot.occupied);
    assert(!slio_retained_rx_copy(&slot, &frame, false));
    assert(!slot.occupied);
    assert(slio_retained_rx_reserve(&slot, &frame, ids, 2) == -ESTALE);
}

static void ledger_checks(FILE *out) {
    struct slio_retained_ledger ledger;
    struct slio_header h = {.session_id = htole64(1),
                            .epoch = htole64(7),
                            .command_id = htole64(9),
                            .object_id = htole64(3),
                            .object_gen = htole32(1),
                            .profile_gen = htole32(1),
                            .domain_id = htole32(SLIO_DOMAIN_PREPACK)};
    slio_retained_header(&h, SLIO_CONTEXT, sizeof(struct slio_context));
    struct slio_ref ref = {.id = h.object_id, .generation = h.object_gen, .kind = h.kind};
    struct slio_retained_commands log = {0};
    struct slio_retained_disposition disposition = {.state = SLIO_RETAINED_ATTEMPTED};
    assert(!slio_retained_command_record(&log, 0, 9, &h, sizeof(h), &disposition));
    struct slio_header changed = h;
    changed.epoch = 0;
    assert(slio_retained_command_check(&log, 9, &changed, sizeof(h), &disposition) == -EEXIST);
    disposition.state = SLIO_RETAINED_ACCEPTED;
    assert(!slio_retained_command_complete(&log, 9, &disposition));
    assert(!slio_retained_command_retire(&log, 9));
    assert(slio_retained_command_check(&log, 9, &h, sizeof(h), &disposition) == -ESTALE);

    slio_retained_ledger_init(&ledger, &h);
    unsigned slot = SLIO_RETAINED_COMMAND_SLOT;
    assert(!slio_retained_result_track(&ledger, slot, &h, &ref, 2, 17));
    assert(slio_retained_result_ack(&ledger, 2) == -EAGAIN);
    assert(slio_retained_result_admission(&ledger, 2, 18, true) == -ESTALE);
    assert(!slio_retained_result_admission(&ledger, 2, 17, true));
    u64 ids[SLIO_RETAINED_RESULT_SLOTS];
    assert(slio_retained_collect_plan(&ledger, 1, 1, 0, false, ids) == 1 && ids[0] == 2);
    struct slio_result r = {.h = ledger.results[slot].identity,
                            .result_id = htole64(2),
                            .context_ref = ref,
                            .result_kind = htole16(SLIO_RESULT_COMMAND)};
    const struct slio_result *visible;
    assert(slio_retained_publish(&ledger, &r, &visible) == 1);
    assert(slio_retained_publish(&ledger, &r, &visible) == 0);
    assert(slio_retained_held(&ledger, 0) == &ledger.results[slot]);
    assert(fwrite(&h, sizeof(h), 1, out) == 1);
    assert(fwrite(visible, sizeof(*visible), 1, out) == 1);
    assert(!slio_retained_result_copy(&ledger, 2, true));
    assert(!slio_retained_result_ack(&ledger, 2));
    assert(slio_retained_result_track(&ledger, slot, &h, &ref, 3, 18) == -EAGAIN);
    assert(!slio_retained_result_copy(&ledger, 2, false));
    assert(!slio_retained_result_drained(&ledger, 2, 17));
    assert(!slio_retained_result_track(&ledger, slot, &h, &ref, 3, 18));
    assert(slio_retained_unknown_open(&ledger, SLIO_REASON_IO_FAULT) == 1);
    assert(ledger.quarantined);
    struct slio_retained_facts fault = {.status = SLIO_UNKNOWN, .reason = SLIO_REASON_CLOCK_FAULT};
    assert(slio_retained_fault(&ledger, &fault) == 1);
    fault.reason = SLIO_REASON_IO_FAULT;
    assert(!slio_retained_fault(&ledger, &fault));
    assert(ledger.subsequent_faults == 1);
    assert(le32toh(ledger.results[0].terminal.reason) == SLIO_REASON_CLOCK_FAULT);
    r.result_id = htole64(3);
    assert(!slio_retained_publish(&ledger, &r, &visible));
    assert(ledger.results[slot].late && le16toh(visible->status) == SLIO_UNKNOWN);
    assert(slio_retained_result_track(&ledger, slot, &h, &ref, 4, 19) == -ESHUTDOWN);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    FILE *out = fopen(argv[1], "wb");
    assert(out);
    descriptor_checks(out);
    frame_checks();
    ledger_checks(out);
    assert(!fclose(out));
    puts(
        "PASS driver DMA SQ/CQ wrap, compact descriptors, retained ledger, late result and frame ownership");
}
