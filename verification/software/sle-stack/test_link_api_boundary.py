#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Check that the syntax gate rejects field access through aliases as well."""

import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3] / "software"
TOOLS = Path(__file__).resolve().parent / "tools"
spec = importlib.util.spec_from_file_location("boundary", TOOLS / "check_link_api_boundary.py")
boundary = importlib.util.module_from_spec(spec)
spec.loader.exec_module(boundary)


class BoundaryTests(unittest.TestCase):
    def test_missing_definition_fails_closed(self):
        with self.assertRaises(ValueError):
            boundary.hidden_header("typedef int sle_link_t;")

    def test_duplicate_definition_fails_closed(self):
        text = (ROOT / "controller/ll/sle_link.h").read_text()
        with self.assertRaises(ValueError):
            boundary.hidden_header(text + text)

    def test_caller_inventory(self):
        with tempfile.TemporaryDirectory(prefix="sle-link-sources-") as td:
            root = Path(td) / "software"
            sources = ["compatibility/app.c", "../platforms/e310/runtime/radio.c"]
            for name in [*sources, "controller/ll/link.c", "../verification/test.c"]:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            self.assertCountEqual(boundary.sources(root), [root / name for name in sources])

    def test_compiler_boundary(self):
        with tempfile.TemporaryDirectory(prefix="sle-link-api-test-") as td:
            h = Path(td) / "hidden.h"
            h.write_text(boundary.hidden_header((ROOT / "controller/ll/sle_link.h").read_text()))
            c = Path(td) / "caller.c"
            for code, ok in (
                ('int f(sle_link_t *p) { return sle_link_idle(p); }', True),
                ('unsigned long f(void) { return sizeof(sle_link_t); }', True),
                ('int f(sle_link_t *p) { return p->down; }', False),
                ('int f(sle_link_t *p) { sle_link_t *alias=p; return alias->q_len; }', False),
                ('void f(sle_link_t *p) { p->s.t0_ns += 1; }', False),
                ('int f(void) { sle_link_t p; return p.arq.has_cur; }', False),
                ('int f(sle_link_t *p) { return p->reply_gate.taken; }', False),
            ):
                with self.subTest(code=code):
                    c.write_text('#include "sle_link.h"\n' + code + '\n')
                    result = subprocess.run(
                        boundary.compile_command(
                            "cc", ROOT, ROOT.parent / "dependencies/third-party/mbedtls-3.6.7", h, c
                        ),
                        capture_output=True,
                    )
                    self.assertEqual(result.returncode == 0, ok, result.stderr.decode())


if __name__ == "__main__":
    unittest.main()
