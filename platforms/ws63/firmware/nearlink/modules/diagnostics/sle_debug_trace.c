/* SPDX-License-Identifier: AGPL-3.0-only */
/* Bounded startup trace. No allocation, printf, task, or polling in this path. */
#include "sle_debug_trace.h"
#if defined(CONFIG_WS63_UNIFIED_APP) || defined(CONFIG_SAMPLE_SLE_PROBE_DEBUG_TRACE)               \
    || defined(SLE_TRACE_HOST_TEST)
#ifdef SLE_TRACE_HOST_TEST
extern unsigned int osal_irq_lock(void);
extern void osal_irq_restore(unsigned int flags);
extern uint64_t uapi_tcxo_get_us(void);
#else
#include "soc_osal.h"
#include "tcxo.h"
#endif

_Static_assert(sizeof(sle_trace_record_t) == 40, "trace record ABI");
_Static_assert(offsetof(sle_trace_buffer_t, records) == 32, "trace header ABI");
_Static_assert(sizeof(sle_trace_buffer_t) == 10272, "trace buffer ABI");
#if defined(CONFIG_WS63_UNIFIED_APP)
static uint16_t runtime_role;
void sle_trace_set_role(uint16_t role) {
    runtime_role = role;
}
#define TRACE_ROLE runtime_role
#elif defined(CONFIG_SAMPLE_SLE_PROBE_CLIENT)
#define TRACE_ROLE 1U
#elif defined(CONFIG_SAMPLE_SLE_PROBE_SERVER)
#define TRACE_ROLE 2U
#else
#define TRACE_ROLE 0U
#endif

/* Data initializer intentionally resets capture on each app boot. The debugger
 * may clear enabled while halted to freeze capture. Never rearm a running buffer.
 * Full buffer preserves early startup events and counts subsequent dropped events.
 * Single-core WS63: IRQ lock serializes callbacks/tasks. Not an SMP trace facility.
 */
volatile sle_trace_buffer_t g_sle_debug_trace = {.magic = SLE_TRACE_MAGIC,
                                                 .version = SLE_TRACE_VERSION,
                                                 .header_bytes = 32,
                                                 .record_bytes = sizeof(sle_trace_record_t),
                                                 .capacity = SLE_TRACE_CAPACITY,
                                                 .enabled = 1,
                                                 .clock_id = 1};

void sle_trace_emit(uint16_t event,
                    uint32_t a,
                    uint32_t b,
                    uint32_t c,
                    uint32_t d,
                    uint32_t e,
                    uint32_t f) {
    unsigned int flags = osal_irq_lock();
    if (g_sle_debug_trace.enabled == 0) {
        osal_irq_restore(flags);
        return;
    }
    uint32_t sequence = g_sle_debug_trace.next_sequence;
    if (sequence == UINT32_MAX) {
        g_sle_debug_trace.enabled = 0; /* Saturate rather than hide counter wrap. */
        osal_irq_restore(flags);
        return;
    }
    g_sle_debug_trace.next_sequence = sequence + 1;
    uint32_t index = g_sle_debug_trace.count;
    if (index == SLE_TRACE_CAPACITY) {
        ++g_sle_debug_trace.dropped;
        osal_irq_restore(flags);
        return;
    }
    volatile sle_trace_record_t *record = &g_sle_debug_trace.records[index];
    record->time_us = uapi_tcxo_get_us();
    record->sequence = sequence;
    record->event = event;
    record->role = TRACE_ROLE;
    record->arg[0] = a;
    record->arg[1] = b;
    record->arg[2] = c;
    record->arg[3] = d;
    record->arg[4] = e;
    record->arg[5] = f;
    g_sle_debug_trace.count = index + 1; /* Publish only after all fields. */
    osal_irq_restore(flags);
}
#endif
