/* SPDX-License-Identifier: AGPL-3.0-only */
/* Temporary C ABI for Rust terminal input and bounded SDU queue.
 * Zero-initialize both objects before first use. State belongs to one owner;
 * data/output buffers must not overlap state. Input output has capacity512.
 * offer does not consume bytes; accept only after the link owns its copy.
 */
#ifndef TERMINAL_BUSINESS_H
#define TERMINAL_BUSINESS_H
#include <stddef.h>
#include <stdint.h>
#include "sle_sdu.h"
#include "terminal_ssap_server.h"
typedef struct {
    uint8_t data[SLE_SDU_MAX];
    size_t len, offset;
} terminal_sdu_entry;
typedef struct {
    terminal_sdu_entry entries[32];
    uint32_t head, count;
    size_t offered;
} terminal_sdu_queue;
typedef struct {
    uint8_t data[TERMINAL_SSAP_VALUE_MAX];
    size_t len;
    int32_t overflow;
} terminal_input;
enum {
    TERMINAL_INPUT_PENDING,
    TERMINAL_INPUT_LINE,
    TERMINAL_INPUT_QUIT,
    TERMINAL_INPUT_OVERFLOW
};
int terminal_sdu_queue_push(terminal_sdu_queue *q, const uint8_t *data, size_t n);
size_t terminal_sdu_queue_offer(terminal_sdu_queue *q, size_t max_data, uint8_t *out, size_t cap);
int terminal_sdu_queue_accept(terminal_sdu_queue *q);
size_t terminal_sdu_queue_count(const terminal_sdu_queue *q);
int terminal_input_feed(terminal_input *input, uint8_t byte, uint8_t *out, size_t *len);
#endif
