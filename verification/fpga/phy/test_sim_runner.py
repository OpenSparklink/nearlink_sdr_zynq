# SPDX-License-Identifier: AGPL-3.0-only
"""Offline checks for cache identity, plusargs, output isolation and failures."""

from pathlib import Path
import shutil
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from sim_runner import ROMS, Runner, workspace


class RunnerTest(unittest.TestCase):
    def test_temporary_and_retained_output(self):
        with workspace() as tmp:
            with workspace(tmp / "retained") as retained:
                self.assertTrue(retained.is_dir())
            self.assertTrue(retained.is_dir())
            with self.assertRaises(FileExistsError), workspace(retained):
                pass
        self.assertFalse(tmp.exists())

    def test_failures(self):
        with workspace() as tmp:
            sim = Runner(tmp)
            with self.assertRaisesRegex(RuntimeError, "exit 7"):
                sim.run("failure", [sys.executable, "-c", "raise SystemExit(7)"])
            with self.assertRaises(subprocess.TimeoutExpired):
                sim.run("hang", [sys.executable, "-c", "import time; time.sleep(10)"], timeout=0.1)
            self.assertEqual(sim.commands[-1]["timeout_seconds"], 0.1)

    @unittest.skipUnless(shutil.which("iverilog") and shutil.which("vvp"), "Icarus required")
    def test_image_reuse(self):
        with workspace() as tmp:
            source = tmp / "tb.sv"
            source.write_text("""module tb #(parameter N=1);
                integer first;
                initial begin
                  if (!$value$plusargs("FIRST=%d", first)) $error("missing FIRST");
                  $display("result=%0d", first+N);
                end
                endmodule
                """)
            sim = Runner(tmp)
            a = sim.compile("tb", [source], roms=True)
            for rom in ROMS:
                self.assertEqual((tmp / rom.name).read_bytes(), rom.read_bytes())
            for n in (7, 18):
                self.assertEqual(a, sim.compile("tb", [source]))
                sim.simulate(a, f"+FIRST={n}", marker=f"result={n+1}")
            self.assertEqual(len(sim.commands), 3)
            with self.assertRaisesRegex(RuntimeError, "missing FIRST"):
                sim.simulate(a)
            self.assertNotEqual(a, sim.compile("tb", [source], parameters={"N": 2}))
            source.write_text(source.read_text().replace("first+N", "first-N"))
            b = sim.compile("tb", [source])
            self.assertNotEqual(a, b)
            sim.simulate(b, "+FIRST=11", marker="result=10")


if __name__ == "__main__":
    unittest.main()
