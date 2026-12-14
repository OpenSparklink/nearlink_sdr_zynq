#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Adversarial fixtures for the gnode_engine G LL source-boundary check."""

import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent / "tools"))
import check_g_engine_boundary as checker  # noqa: E402


class BoundaryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="gnode_engine-boundary-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.ll = self.root / "controller/ll"
        self.ll.mkdir(parents=True)
        self.rust = self.root / "compatibility"
        self.rust.mkdir(parents=True)
        for name in checker.ENGINES:
            (self.rust / name).write_text(
                'use super::g_engine::Context;\nfn engine(cx: &Context) {}\n'
            )
        (self.ll / "sle_ll_upper_ops.h").write_text(
            'typedef struct { void *ctx; int (*pre_event)(void *ctx); } sle_ll_upper_ops;\n'
        )

    def mutate(self, text, name="g_connection.rs"):
        root = self.rust if name.endswith(".rs") else self.ll
        with (root / name).open("a") as stream:
            stream.write(text)

    def errors(self):
        return "\n".join(checker.check(self.root)["violations"])

    def test_opaque_ctx_and_comments_are_allowed(self):
        self.mutate(
            '/* app->pairing and #include "staging/pl_gateway_bridge.h" */\n'
            'const char *message = "opt->ssap_state";\n'
        )
        self.assertEqual(self.errors(), "")

    def test_direct_upper_type_and_global_state_are_rejected(self):
        self.mutate('let p: *mut app = opt.pair; let q: *mut pairing_runtime;\n')
        err = self.errors()
        for word in ("app", "opt", "pairing_runtime"):
            self.assertIn(f"forbidden identifier {word}", err)

    def test_concrete_upper_members_are_rejected(self):
        self.mutate('unsafe fn f(ctx: *mut Fake) { (*ctx).pairing.ssap_state; }\n')
        err = self.errors()
        self.assertIn("forbidden concrete upper member pairing", err)
        self.assertIn("forbidden concrete upper member ssap_state", err)

    def test_bridge_and_relative_upper_include_are_rejected(self):
        self.mutate('#include "pl_gateway_bridge.h"\n' '#include "../../host/tm/sle_cmtc.h"\n')
        err = self.errors()
        self.assertIn("forbidden upper header pl_gateway_bridge.h", err)
        self.assertIn("forbidden upper include", err)

    def test_renamed_pair_and_ssap_calls_are_rejected(self):
        self.mutate('int e = pairing_runtime_queue(0,0,0) + sle_ssap_exchange_info_build(0,0,0);\n')
        err = self.errors()
        self.assertIn("forbidden upper identifier pairing_runtime_queue", err)
        self.assertIn("forbidden upper identifier sle_ssap_exchange_info_build", err)

    def test_ll_header_cannot_hide_direct_dependency(self):
        self.mutate('typedef app *bad;\n', "sle_ll_upper_ops.h")
        self.assertIn("sle_ll_upper_ops.h", self.errors())

    def test_rust_import_cannot_hide_upper_dependency(self):
        self.mutate('use crate::host::Something;\n')
        self.assertIn("forbidden identifier host", self.errors())

    def test_rust_trace_macro_allows_context_and_string(self):
        self.mutate('macro_rules! trace { ($cx:expr) => { log($cx, c"app.pairing"); }; }\n')
        self.assertEqual(self.errors(), "")

    def test_missing_engine_fails_closed(self):
        (self.rust / checker.ENGINES[0]).unlink()
        with self.assertRaisesRegex(checker.CheckError, "missing required"):
            checker.check(self.root)


if __name__ == "__main__":
    unittest.main()
