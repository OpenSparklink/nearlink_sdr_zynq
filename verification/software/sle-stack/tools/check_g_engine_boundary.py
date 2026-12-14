#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Reject upper-layer dependencies in the Rust G engines and C LL headers.

Checks imports, identifiers, members and quoted includes in the public sources.
"""

import argparse
import ast
import json
from pathlib import Path
import sys

from c_tokens import CheckError, lex

DEFAULT_ROOT = Path(__file__).resolve().parents[4] / "software"
ENGINES = ("g_engine.rs", "g_access.rs", "g_connection.rs")
FORBIDDEN_IDENTIFIERS = {
    "app",
    "opt",
    "pairing_runtime",
    "pairing_tx_store",
    "pl_gateway_bridge",
    "pl_g_app",
    "queue_ssap_probe",
    "ssap_on_deliver",
    "chat_pump",
    "connection_accepted",
}
FORBIDDEN_PREFIXES = ("pairing_", "ssap_", "sle_ssap_", "sle_cmtc_")
FORBIDDEN_HEADERS = {
    "pl_gateway_bridge.h",
    "pl_terminal_bridge.h",
    "pairing_runtime.h",
    "sle_ssap.h",
    "sle_cmtc.h",
    "sle_app_core.h",
}
FORBIDDEN_MEMBERS = {
    "pairing",
    "tx_store",
    "probe_queued",
    "ssap_state",
    "ssap_failed",
    "ssap_validated",
    "ssap_write_verified",
    "chat_ready",
    "chat_len",
    "chat_eof",
    "chat_dropping",
    "write_value",
    "write_len",
    "write_deadline_ms",
    "prop_handle",
    "peer_mtu",
    "sdu_rx",
}
FORBIDDEN_COMPONENTS = {"staging", "compatibility", "host", "app", "application"}


def files_to_check(root):
    ll = root / "controller/ll"
    paths = [root / "compatibility" / name for name in ENGINES]
    paths.extend(sorted(ll.glob("*.h")))
    for path in paths:
        if not path.is_file():
            raise CheckError(f"missing required G engine/header: {path}")
    return paths


def check(root):
    root = Path(root)
    violations = []
    paths = files_to_check(root)
    for path in paths:
        rel = path.relative_to(root).as_posix()
        source = path.read_text(encoding="utf-8")
        if path.suffix == ".rs":
            # The current adapters use ordinary strings and no lifetimes/raw
            # strings. Strip macro metavariable sigils; unsupported remaining
            # syntax still fails closed in this narrow token boundary check.
            source = source.replace("$", " ")
        tokens = lex(source, rel, directives=False)
        for i, token in enumerate(tokens):
            if token.kind == "id" and (
                token.text in FORBIDDEN_IDENTIFIERS
                or (path.suffix == ".rs" and token.text in FORBIDDEN_COMPONENTS)
            ):
                violations.append(f"{rel}:{token.line}: forbidden identifier {token.text}")
            elif token.kind == "id" and token.text.startswith(FORBIDDEN_PREFIXES):
                violations.append(f"{rel}:{token.line}: forbidden upper identifier {token.text}")
            if (
                token.text in {".", "->"}
                and i + 1 < len(tokens)
                and tokens[i + 1].kind == "id"
                and tokens[i + 1].text in FORBIDDEN_MEMBERS
            ):
                member = tokens[i + 1]
                violations.append(
                    f"{rel}:{member.line}: forbidden concrete upper member {member.text}"
                )
            if (
                token.text == "#"
                and i + 2 < len(tokens)
                and tokens[i + 1].text == "include"
                and tokens[i + 2].kind == "literal"
                and tokens[i + 1].line == token.line == tokens[i + 2].line
            ):
                try:
                    include = ast.literal_eval(tokens[i + 2].text)
                except (SyntaxError, ValueError):
                    raise CheckError(f"{rel}:{token.line}: invalid quoted include")
                if not isinstance(include, str):
                    raise CheckError(f"{rel}:{token.line}: invalid quoted include")
                target = (path.parent / include).resolve()
                if FORBIDDEN_COMPONENTS.intersection(target.parts):
                    violations.append(f"{rel}:{token.line}: forbidden upper include {include}")
                if Path(include).name in FORBIDDEN_HEADERS:
                    violations.append(f"{rel}:{token.line}: forbidden upper header {include}")
    return {
        "status": "PASS" if not violations else "FAIL",
        "files": [p.relative_to(root).as_posix() for p in paths],
        "violations": violations,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    args = parser.parse_args()
    try:
        result = check(args.root)
    except (CheckError, OSError, UnicodeError) as exc:
        print(f"G engine boundary input error: {exc}", file=sys.stderr)
        return 2
    print(json.dumps(result, indent=2))
    return 0 if result["status"] == "PASS" else 1


if __name__ == "__main__":
    raise SystemExit(main())
