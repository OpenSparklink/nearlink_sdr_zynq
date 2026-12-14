# SPDX-License-Identifier: AGPL-3.0-only
"""Compile and exercise the actual SDK-independent trace storage implementation."""

import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[3]
PROBE = ROOT / 'platforms/ws63/firmware/nearlink/modules/diagnostics'


class TraceBufferTests(unittest.TestCase):
    def compile_run(self, source, enabled):
        with tempfile.TemporaryDirectory(prefix='ws63-trace-test-') as directory:
            work = pathlib.Path(directory)
            (work / 'test.c').write_text(source)
            command = [
                'cc',
                '-std=c11',
                '-Wall',
                '-Wextra',
                '-Werror',
                '-O2',
                '-I',
                str(PROBE),
                str(work / 'test.c'),
                '-o',
                str(work / 'test'),
            ]
            if enabled:
                command += ['-DSLE_TRACE_HOST_TEST', str(PROBE / 'sle_debug_trace.c')]
            subprocess.run(command, check=True, capture_output=True, text=True)
            return subprocess.run([str(work / 'test')], check=True, capture_output=True, text=True)

    def test_storage_irq_restore_drop_freeze_and_saturation(self):
        self.compile_run(
            r'''
#include "sle_debug_trace.h"
#include <assert.h>
#include <stdio.h>
static unsigned int irq_state = 17;
static unsigned int locks, restores;
static uint64_t clock_us = 100;
unsigned int osal_irq_lock(void) { unsigned int old = irq_state; irq_state = 0; ++locks; return old; }
void osal_irq_restore(unsigned int flags) { assert(irq_state == 0); irq_state = flags; ++restores; }
uint64_t uapi_tcxo_get_us(void) { assert(irq_state == 0); return clock_us++; }
int main(void) {
    assert(sizeof(sle_trace_buffer_t) == 10272);
    assert(g_sle_debug_trace.magic == SLE_TRACE_MAGIC);
    assert(g_sle_debug_trace.count == 0 && g_sle_debug_trace.enabled == 1);
    for (unsigned int i = 0; i < 300; ++i) {
        sle_trace_emit(SLE_T_CONN_CB, i, 2, 3, 4, 5, 6);
        assert(irq_state == 17);
    }
    assert(g_sle_debug_trace.count == 256);
    assert(g_sle_debug_trace.dropped == 44);
    assert(g_sle_debug_trace.next_sequence == 300);
    for (unsigned int i = 0; i < 256; ++i) {
        assert(g_sle_debug_trace.records[i].time_us == 100 + i);
        assert(g_sle_debug_trace.records[i].sequence == i);
        assert(g_sle_debug_trace.records[i].event == SLE_T_CONN_CB);
        assert(g_sle_debug_trace.records[i].arg[0] == i);
        assert(g_sle_debug_trace.records[i].arg[5] == 6);
    }
    g_sle_debug_trace.enabled = 0;
    sle_trace_emit(SLE_T_ENTRY, 0, 0, 0, 0, 0, 0);
    assert(g_sle_debug_trace.next_sequence == 300 && g_sle_debug_trace.dropped == 44);
    g_sle_debug_trace.enabled = 1;
    g_sle_debug_trace.next_sequence = UINT32_MAX;
    g_sle_debug_trace.dropped = UINT32_MAX - 256;
    sle_trace_emit(SLE_T_ENTRY, 0, 0, 0, 0, 0, 0);
    assert(g_sle_debug_trace.enabled == 0);
    assert(g_sle_debug_trace.next_sequence == UINT32_MAX);
    assert(g_sle_debug_trace.dropped == UINT32_MAX - 256);
    assert(irq_state == 17 && locks == restores);
    const uint8_t addr[6] = {0xc2, 1, 2, 3, 0, 0x20};
    assert(sle_trace_pack(addr, 4) == 0x030201c2);
    assert(sle_trace_pack(addr + 4, 2) == 0x2000);
    assert(sle_trace_pack(NULL, 4) == 0);
    puts("bounded storage, timestamps, IRQ restoration, overflow and address packing passed");
}
''',
            True,
        )

    def test_disabled_probes_have_no_argument_side_effects_or_link_dependency(self):
        self.compile_run(
            r'''
#include "sle_debug_trace.h"
#include <assert.h>
int main(void) {
    int value = 0;
    SLE_TRACE(SLE_T_ENTRY, ++value, ++value, ++value, ++value, ++value, ++value);
    SLE_TRACE_BEGIN(SLE_A_ENABLE, ++value, ++value, ++value, ++value, ++value);
    SLE_TRACE_END(SLE_A_ENABLE, ++value, ++value, ++value, ++value, ++value);
    assert(value == 0);
}
''',
            False,
        )


if __name__ == '__main__':
    unittest.main()
