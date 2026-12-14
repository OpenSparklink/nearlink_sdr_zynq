/* SPDX-License-Identifier: AGPL-3.0-only */
/* RX-conditioned second-sender release, GB/T 46803.1-2025 6.4.1.3
 * unicast b (printed pp23-24). Pure state; no radio or host dependencies.
 * The caller supplies monotonically increasing group/event identities.
 * Multi-event scheduling is NOT provided by this primitive.
 */
#ifndef SLE_REPLY_GATE_H
#define SLE_REPLY_GATE_H
#include <stdint.h>
typedef struct {
    int64_t group, event;
    int active, closed, received, taken;
} sle_reply_gate;
void sle_reply_gate_init(sle_reply_gate *g);
int sle_reply_gate_begin(sle_reply_gate *g, int64_t group, int64_t event);
/* 0: observation accepted (bad control CRC closes the group);
 * -1: wrong context or already closed. Only take() grants transmission. */
int sle_reply_gate_receive(sle_reply_gate *g, int64_t group, int64_t event, int control_crc_ok);
void sle_reply_gate_fail(sle_reply_gate *g, int64_t group, int64_t event);
int sle_reply_gate_take(sle_reply_gate *g, int64_t group, int64_t event);
#endif
