# SPDX-License-Identifier: AGPL-3.0-only
"""Shared, bounded offline simulation. Images are reused only inside one run."""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RX_HEADERS = tuple(
    Path(__file__).with_name(name) for name in ("rx_tb_ports.svh", "axi_tb_tasks.svh")
)
sys.path.insert(0, str(ROOT / "build-support/fpga"))
from rtl_paths import CONTROL, PHY_RTL as RTL, control_file, phy_file, rtl_dirs

PHY = ROOT / "software/controller/phy"
ROMS = tuple(phy_file(f"gfsk_{table}.mem") for table in ("dphase", "sine", "envelope"))


def require_icarus_break(parser):
    """The transport and ECDH benches use SystemVerilog break."""
    for tool in ("iverilog", "vvp"):
        path = shutil.which(tool)
        if not path:
            parser.error(f"missing {tool}; put Icarus Verilog 13 or newer on PATH")
        result = subprocess.run(
            [path, "-V"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
        )
        version = re.search(r"Icarus Verilog (?:runtime )?version (\d+)", result.stdout)
        if result.returncode or not version or int(version[1]) < 13:
            parser.error(
                f"{path}: SystemVerilog break requires Icarus Verilog 13 or newer; "
                "use matching iverilog and vvp on PATH"
            )


def rtl_sources(folders):
    """Reject ambiguous -y lookups before the simulator can pick the first match."""
    seen = {}
    for folder in folders:
        for source in sorted(folder.glob("*.v")):
            if source.name in seen:
                raise ValueError(f"Duplicate RTL file: {seen[source.name]}, {source}")
            seen[source.name] = source
            yield source


def aes8_sources(directory):
    pin = json.loads((ROOT / "build-support/fpga/sec/aes8-source.json").read_text())
    sources = []
    for name, digest in pin["files_sha256"].items():
        source = (Path(directory) / name).resolve()
        if hashlib.sha256(source.read_bytes()).hexdigest() != digest:
            raise ValueError(f"AES8 source mismatch: {source}")
        if source.suffix == ".v":
            sources.append(source)
    return sources


def oracle_inputs():
    sys.path.insert(0, str(ROOT / "build-support/software/sle-stack"))
    from rust_support import phy_inputs

    return [Path(__file__), ROOT / "build-support/fpga/rtl_paths.py", *phy_inputs(ROOT)]


def hashes(paths):
    return {
        str(path.relative_to(ROOT)): hashlib.sha256(path.read_bytes()).hexdigest() for path in paths
    }


@contextmanager
def workspace(out=None):
    """Keep logs in a fresh requested directory, or remove all temporary files."""
    if out is None:
        with tempfile.TemporaryDirectory(prefix="phy-sim-") as tmp:
            yield Path(tmp)
    else:
        out = Path(out).absolute()
        out.mkdir(parents=True)
        yield out


class Runner:
    def __init__(self, out, *, timeout=120):
        self.out = Path(out).resolve()
        self.timeout = timeout
        self.commands = []
        self._images = {}

    def run(self, label, argv, input_text=None, *, timeout=None):
        """Retain stdout, stderr and command metadata, including failed runs."""
        limit = timeout or self.timeout
        row = dict(label=label, argv=list(map(str, argv)), cwd=str(self.out), exit_code=None)
        self.commands.append(row)
        env = dict(os.environ, TMPDIR=str(self.out), PYTHONDONTWRITEBYTECODE="1")
        stdout = self.out / f"{label}.stdout"
        stderr = self.out / f"{label}.stderr"
        try:
            with stdout.open("x") as so, stderr.open("x") as se:
                proc = subprocess.run(
                    row["argv"],
                    cwd=self.out,
                    env=env,
                    text=True,
                    input=input_text,
                    stdout=so,
                    stderr=se,
                    timeout=limit,
                )
            row["exit_code"] = proc.returncode
        except subprocess.TimeoutExpired:
            row["timeout_seconds"] = limit
            raise
        finally:
            (self.out / "commands.json").write_text(json.dumps(self.commands, indent=2) + "\n")
        text = stdout.read_text()
        if proc.returncode or (argv[0] == "vvp" and re.search(r"^(?:FATAL|ERROR):", text, re.M)):
            raise RuntimeError(
                f"{label} exit {proc.returncode} in {self.out}\n"
                f"{text[-1500:]}{stderr.read_text()[-1500:]}"
            )
        return text

    def compile(
        self, top, sources, *, headers=(), parameters=None, flags=(), roms=False, strict=False
    ):
        """Key on ordered sources and elaboration options. Plusargs belong to simulate()."""
        if roms:
            for rom in ROMS:
                shutil.copyfile(rom, self.out / rom.name)
        params = [f"-P{top}.{k}={v}" for k, v in sorted((parameters or {}).items())]
        sources = [Path(p).resolve() for p in sources]
        headers = [Path(p).resolve() for p in headers]
        folders = tuple(rtl_dirs())
        flags = [
            *flags,
            *(arg for folder in folders for arg in ("-y", str(folder))),
            *(f"-I{folder}" for folder in dict.fromkeys(p.parent for p in headers)),
        ]
        # Modules loaded through -y can change without changing any explicit source.
        inputs = [*sources, *headers, *rtl_sources(folders)]
        key = (
            top,
            tuple(params),
            tuple(flags),
            strict,
            tuple((p, hashlib.sha256(p.read_bytes()).digest()) for p in inputs),
        )
        if key not in self._images:
            label = f"compile-{top}-{len(self._images)}"
            image = self.out / (label + ".vvp")
            self.run(
                label,
                ["iverilog", "-g2012", "-Wall", "-s", top, *flags, *params, "-o", image, *sources],
            )
            if strict and (self.out / f"{label}.stderr").stat().st_size:
                raise RuntimeError((self.out / f"{label}.stderr").read_text())
            self._images[key] = image
        return self._images[key]

    def simulate(self, image, *plusargs, label=None, marker=None, timeout=None):
        label = label or f"simulate-{len(self.commands)}"
        log = self.run(label, ["vvp", image, *plusargs], timeout=timeout)
        if marker and marker not in log:
            raise RuntimeError(f"{label} missing {marker!r}\n{log[-1500:]}")
        return log

    def lint(self, sources):
        self.run("lint", ["iverilog", "-g2001", "-Wall", "-tnull", *sources])
        diagnostics = (self.out / "lint.stderr").read_text()
        if diagnostics:
            raise RuntimeError(diagnostics)

    def oracle(self, source, *flags):
        """Link a finite C oracle against the production host PHY."""
        sys.path.insert(0, str(ROOT / "build-support/software/sle-stack"))
        from rust_support import phy_link

        binary = self.out / source.stem
        self.run(
            "compile-" + source.stem,
            [
                "cc",
                "-std=c99",
                "-O2",
                "-Wall",
                "-Wextra",
                "-Werror",
                *flags,
                "-I",
                PHY,
                source,
                *phy_link(ROOT),
                "-o",
                binary,
            ],
        )
        return binary
