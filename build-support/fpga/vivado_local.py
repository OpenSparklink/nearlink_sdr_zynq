#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Run the pinned Vivado 2025.2 on this host inside its distrobox container.

Runners invoke Vivado or xsim in an isolated tree under local/build.
The timeout runs inside the container so it can stop the tool itself.

CLI: vivado_local.py DIR reads optional DIR/vivado-run.json
{"script": "run.tcl", "require": [...], "timeout": s} and writes
DIR/completed.json.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

BIN = Path(os.environ.get("SLE_VIVADO_BIN", "/opt/Xilinx/2025.2/Vivado/bin"))
CONTAINER = os.environ.get("SLE_VIVADO_CONTAINER", "vivado")
THREADS = int(os.environ.get("SLE_VIVADO_THREADS", min(os.cpu_count() or 4, 4)))
OOC_JOBS = int(os.environ.get("SLE_VIVADO_OOC_JOBS", 1))
THREADS_TCL = (
    "set_param general.maxThreads [expr {[info exists ::env(SLE_VIVADO_THREADS)]"
    " ? $::env(SLE_VIVADO_THREADS) : 4}]"
)
ABNORMAL = re.compile(
    r"Abnormal program termination|Segmentation fault|EXCEPTION_ACCESS_VIOLATION|^#\s*An unexpected error",
    re.M,
)


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def dump(path, value):
    Path(path).write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def settings():
    return {
        "executor": "local-distrobox",
        "container": CONTAINER,
        "bin": str(BIN),
        "threads": THREADS,
        "ooc_jobs": OOC_JOBS,
    }


def container(argv, timeout=None):
    """argv run inside the container with thread settings and Vivado on PATH."""
    inner = [
        "env",
        f"SLE_VIVADO_THREADS={THREADS}",
        f"SLE_VIVADO_OOC_JOBS={OOC_JOBS}",
        f"PATH={BIN}:/usr/local/bin:/usr/bin:/bin",
    ]
    if timeout:
        inner += ["timeout", "-k", "60", str(int(timeout))]
    inner += [str(a) for a in argv]
    if os.environ.get("CONTAINER_ID") == CONTAINER:
        return inner
    return ["distrobox", "enter", "-n", CONTAINER, "--", *inner]


def batch(script, log="vivado.log", timeout=None, mode="batch"):
    return container(
        [BIN / "vivado", "-mode", mode, "-nojournal", "-log", log, "-source", script], timeout
    )


def shell(script, timeout=None):
    return container(["bash", "-euo", "pipefail", script], timeout)


def tool_hashes():
    tools = [BIN / "vivado", BIN / "unwrapped/lnx64.o/vivado"]
    return [{"path": str(p), "sha256": sha(p)} for p in tools if p.is_file()]


def abnormal(log):
    log = Path(log)
    return log.is_file() and bool(ABNORMAL.search(log.read_text(errors="replace")))


def call(out, commands, label, argv, timeout, cwd=None):
    """One logged process; rc None means the host-side wait itself timed out."""
    entry = {"label": label, "argv": [str(item) for item in argv], "cwd": str(cwd or out)}
    try:
        result = subprocess.run(entry["argv"], cwd=cwd or out, capture_output=True, timeout=timeout)
        entry["rc"] = result.returncode
        stdout, stderr = result.stdout, result.stderr
    except subprocess.TimeoutExpired as exc:
        entry["timeout_seconds"] = timeout
        entry["rc"] = None
        stdout, stderr = exc.stdout or b"", exc.stderr or b""
    (out / (label + ".stdout")).write_bytes(stdout)
    (out / (label + ".stderr")).write_bytes(stderr)
    commands.append(entry)
    dump(out / "commands.json", commands)
    print(label, "rc", entry["rc"], flush=True)
    return entry["rc"]


def source_table(src):
    return "".join(f"{p.name}\t{sha(p)}\n" for p in sorted(src.iterdir()) if p.is_file())


def run_bundle(out, commands, bundle, script, timeout, receipt):
    """Vivado batch in bundle/work against bundle/src; then work -> out/results.

    Record tool hashes, source hashes before and after execution, and a
    completion receipt. Return 98 if the bundled sources changed.
    Returns the exit code, or None if the run state is unknown.
    """
    work, src = bundle / "work", bundle / "src"
    dump(work / "tool-hashes.json", tool_hashes())
    (work / "source-before.tsv").write_text(source_table(src))
    rc = call(out, commands, "vivado", batch(script, timeout=timeout), timeout + 180, cwd=work)
    (work / "source-after.tsv").write_text(source_table(src))
    if rc is None:
        return None
    if (work / "source-before.tsv").read_bytes() != (work / "source-after.tsv").read_bytes():
        rc = 98
    elif rc == 0 and abnormal(work / "vivado.log"):
        rc = 97
    dump(work / "completed.json", {"state": "finished", "exit_code": rc, **receipt})
    os.replace(work, out / "results")
    return rc


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("dir", type=Path)
    a = parser.parse_args()
    target = a.dir.resolve(strict=True)
    spec_path = target / "vivado-run.json"
    spec = json.loads(spec_path.read_text()) if spec_path.is_file() else {}
    script = spec.get("script", "run.tcl")
    if (target / "completed.json").exists() or (target / "vivado.log").exists():
        parser.error("tree already ran; prepare a fresh one")
    commands = []
    timeout = int(spec.get("timeout", 7200))
    rc = call(target, commands, "vivado", batch(script, timeout=timeout), timeout + 180, cwd=target)
    missing = [r for r in spec.get("require", []) if not (target / r).is_file()]
    failure = None
    if rc is None:
        failure = "host wait timed out; check the container for a running Vivado"
    elif rc:
        failure = f"Vivado exited {rc}"
    elif missing:
        failure = "Vivado missing report: " + ", ".join(missing)
    elif abnormal(target / "vivado.log"):
        failure = "Vivado terminated abnormally"
    dump(
        target / "completed.json",
        {
            "state": "finished" if rc is not None else "unknown",
            "exit_code": rc,
            "failure": failure,
            "script": script,
            "tool": tool_hashes(),
            **settings(),
        },
    )
    if failure:
        print(failure, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
