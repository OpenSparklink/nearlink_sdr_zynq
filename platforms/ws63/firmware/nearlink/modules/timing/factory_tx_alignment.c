/* SPDX-License-Identifier: AGPL-3.0-only */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Factory TX ABI of the pinned WS63 libbgtp.a, evt_task_gle_test_mode.c.obj. */
struct em_node {
    void *next;
    uint16_t location;
};
struct factory_tx {
    uint8_t reserved[56];
    uint16_t length;
    uint8_t pattern, phy, format, rate, pilots, polar;
    struct em_node *txpd, *buffer;
};
_Static_assert(offsetof(struct factory_tx, buffer) == 68, "WS63 factory TX ABI");
_Static_assert(offsetof(struct em_node, location) == 4, "WS63 EM allocator ABI");

extern struct factory_tx *evt_task_gle_test_mode_tx_get_env(void);
extern struct em_node *em_alloc_gle_pri_tx_buff(void);
extern void em_free_gle_pri_tx_buff(struct em_node *);
extern void em_wr(const void *src, uint16_t src_size, uint16_t em_offset, uint16_t length);
extern uint16_t g_em_comm_txpd_desc_offset, g_em_gle_tx_buff_data_offset,
    g_em_gle_tx_buff_data_size;
extern uint8_t g_em_gle_tx_buff_data_count;
extern int __real_evt_task_single_task_start(void *, void *, uint32_t);

#define EM_BASE ((uintptr_t)0x49010000u)
#define FRAME_BYTES 255u
#define TXPD_BYTES 28u

/* Diagnostics are published before returning to the SDK, including on rejection. */
volatile struct {
    uint32_t stage, starts, checked, old_offset, new_offset, pool_base, stride, count;
    uint32_t format, rate, polar, first_mismatch;
} factory_tx_alignment;

static bool
fit_slot(uint16_t original, uint32_t chosen, uint16_t base, uint16_t stride, uint8_t count) {
    if (original < base || !stride) {
        return false;
    }
    uint32_t slot = (original - base) / stride;
    uint32_t end = base + (slot + 1u) * stride;
    return slot < count && chosen >= original && chosen + FRAME_BYTES <= end && end <= 65536u;
}

static uint8_t prbs9_next(uint16_t *state) {
    uint8_t byte = 0;
    for (unsigned bit = 0; bit < 8; ++bit) {
        byte |= (uint8_t)((*state & 1u) << bit);
        *state = (*state >> 1) | (((*state ^ (*state >> 4)) & 1u) << 8);
    }
    return byte;
}

int __wrap_evt_task_single_task_start(void *task, void *schedule, uint32_t flags) {
    struct factory_tx *tx = evt_task_gle_test_mode_tx_get_env();
    if (tx == NULL || task != tx || tx->length != FRAME_BYTES || tx->pattern != 0
        || tx->polar != 2) {
        return __real_evt_task_single_task_start(task, schedule, flags);
    }
    ++factory_tx_alignment.starts;
    factory_tx_alignment.format = tx->format;
    factory_tx_alignment.rate = tx->rate;
    factory_tx_alignment.polar = tx->polar;
    factory_tx_alignment.stage = 1;
    if (!tx->txpd || !tx->buffer) {
        return -1;
    }
    uint32_t desc_offset = g_em_comm_txpd_desc_offset + (uint32_t)tx->txpd->location * TXPD_BYTES;
    if (desc_offset + TXPD_BYTES > 65536u) {
        return -1;
    }
    volatile uint16_t *desc = (volatile uint16_t *)(EM_BASE + desc_offset);
    uint16_t old = tx->buffer->location;
    uint16_t base = g_em_gle_tx_buff_data_offset, stride = g_em_gle_tx_buff_data_size;
    uint8_t count = g_em_gle_tx_buff_data_count;
    factory_tx_alignment.old_offset = old;
    factory_tx_alignment.pool_base = base;
    factory_tx_alignment.stride = stride;
    factory_tx_alignment.count = count;
    factory_tx_alignment.stage = 2;
    if (desc[0] != desc_offset || desc[2] != old || (desc[12] & 0x7ffu) != FRAME_BYTES
        || !fit_slot(old, old, base, stride, count)) {
        return -1;
    }
    volatile const uint8_t *src = (volatile const uint8_t *)(EM_BASE + old);
    uint8_t original[FRAME_BYTES];
    uint16_t state = 0x1ff;
    factory_tx_alignment.stage = 3;
    for (unsigned i = 0; i < FRAME_BYTES; ++i) {
        original[i] = src[i];
        if (original[i] != prbs9_next(&state)) {
            factory_tx_alignment.first_mismatch = i;
            return -1;
        }
    }
    if (old & 3u) {
        factory_tx_alignment.stage = 4;
        struct em_node *replacement = em_alloc_gle_pri_tx_buff();
        if (!replacement) {
            return -1;
        }
        uint16_t raw = replacement->location;
        uint32_t aligned = ((uint32_t)raw + 3u) & ~3u;
        factory_tx_alignment.new_offset = aligned;
        factory_tx_alignment.stage = 5;
        if (!fit_slot(raw, aligned, base, stride, count)
            || (raw - base) / stride == (old - base) / stride) {
            em_free_gle_pri_tx_buff(replacement);
            return -1;
        }
        volatile const uint8_t *dst = (volatile const uint8_t *)(EM_BASE + aligned);
        uint32_t slot_base = base + ((raw - base) / stride) * stride;
        bool has_before = aligned > slot_base;
        bool has_after = aligned + FRAME_BYTES < slot_base + stride;
        uint8_t before = has_before ? dst[-1] : 0;
        uint8_t after = has_after ? dst[FRAME_BYTES] : 0;
        em_wr(original, sizeof(original), (uint16_t)aligned, FRAME_BYTES);
        __asm__ volatile("fence iorw, iorw" ::: "memory");
        if ((has_before && dst[-1] != before) || (has_after && dst[FRAME_BYTES] != after)) {
            factory_tx_alignment.stage = 8;
            em_free_gle_pri_tx_buff(replacement);
            return -1;
        }
        factory_tx_alignment.stage = 6;
        for (unsigned i = 0; i < FRAME_BYTES; ++i) {
            if (dst[i] != original[i] || src[i] != original[i]) {
                factory_tx_alignment.first_mismatch = i;
                em_free_gle_pri_tx_buff(replacement);
                return -1;
            }
        }
        struct em_node *previous = tx->buffer;
        desc[2] = (uint16_t)aligned;
        __asm__ volatile("fence iorw, iorw" ::: "memory");
        tx->buffer = replacement;
        em_free_gle_pri_tx_buff(previous);
    } else {
        factory_tx_alignment.new_offset = old;
    }
    ++factory_tx_alignment.checked;
    factory_tx_alignment.stage = 7;
    return __real_evt_task_single_task_start(task, schedule, flags);
}
