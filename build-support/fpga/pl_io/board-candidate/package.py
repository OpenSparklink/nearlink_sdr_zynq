#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Assemble the current PL I/O candidate from a reviewed, board-matched FIT.

No network or board operations. Requires local python-libfdt and modinfo.
The acceptance manifest is a recorded engineering review, not an authenticity
signature or a replacement for the referenced reports.
"""

import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import zlib

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'build-support/fpga/pl_io/ant'))
sys.path.insert(0, str(ROOT / 'build-support/fpga/pl_io/board-driver'))
import board as ant_board
from build_module import KERNEL_RELEASE as KERNEL, KERNEL_VERMAGIC as VERMAGIC, module_source_paths

FIT_KERNEL = '/images/linux_kernel@1'
FIT_KERNEL_CHANGES = [FIT_KERNEL + '/data', FIT_KERNEL + '/hash@1/value']


def verify_module_sources(built):
    """Require exactly the driver's build inputs, matching both disk and HEAD."""
    paths = module_source_paths()
    recorded = built.get('source_sha256')
    if not isinstance(recorded, dict) or recorded.keys() != paths.keys():
        raise ValueError('module source list differs from driver build inputs')
    for name, path in paths.items():
        data = path.read_bytes()
        if sha(data) != recorded[name]:
            raise ValueError('module source changed ' + str(path))
        head = subprocess.check_output(['git', 'show', f'HEAD:{path.relative_to(ROOT)}'], cwd=ROOT)
        if data != head:
            raise ValueError('module not built from HEAD ' + str(path))


def sha(data):
    return hashlib.sha256(data).hexdigest()


def kernel_payload(build, module):
    """Bind the image release and its actual exported CRCs to the module."""
    if build is None:
        raise ValueError('FIT creation requires --kernel-build for ' + KERNEL)
    image = (build / 'arch/arm/boot/zImage').read_bytes()
    raw = zlib.decompress(image[image.index(b'\x1f\x8b\x08') :], 31)
    if f'Linux version {KERNEL} '.encode() not in raw:
        raise ValueError('kernel image release must be ' + KERNEL)
    system_map = (build / 'System.map').read_bytes()
    symbols = {
        row[2]: int(row[0], 16)
        for line in system_map.decode().splitlines()
        if len(row := line.split()) == 3
    }
    crcs = {}
    for suffix in ('', '_gpl'):
        names = sorted(
            (address, name.removeprefix('__ksymtab_'))
            for name, address in symbols.items()
            if name.startswith('__ksymtab_')
            and symbols['__start___ksymtab' + suffix]
            <= address
            < symbols['__stop___ksymtab' + suffix]
        )
        start = symbols['__start___kcrctab' + suffix] - symbols['_text']
        end = symbols['__stop___kcrctab' + suffix] - symbols['_text']
        if not (0 <= start <= end <= len(raw) and end - start == 4 * len(names)):
            raise ValueError('kernel CRC table layout mismatch')
        crcs.update(
            (name, struct.unpack_from('<I', raw, start + i * 4)[0])
            for i, (_, name) in enumerate(names)
        )
    versions = subprocess.check_output(
        ['modprobe', '--show-modversions', str(module.resolve())], text=True
    ).splitlines()
    if not any(line.split()[1] == 'module_layout' for line in versions):
        raise ValueError('module symbol versions absent')
    for line in versions:
        crc, name = line.split()
        if crcs.get(name) != int(crc, 16):
            raise ValueError('kernel module symbol ABI mismatch: ' + name)
    return image, {
        'release': KERNEL,
        'image_sha256': sha(image),
        'system_map_sha256': sha(system_map),
        'checked_module_symbols': len(versions),
    }


def set_fit_kernel(tree, before, image):
    if before[FIT_KERNEL + '/hash@1/algo'] != b'md5\0':
        raise ValueError('unexpected kernel FIT hash type')
    tree.setprop(tree.path_offset(FIT_KERNEL), 'data', image)
    tree.setprop(tree.path_offset(FIT_KERNEL + '/hash@1'), 'value', hashlib.md5(image).digest())


def fclk0_boot_commands(period_ns):
    """Set the generated PS divider before bootm programs the candidate PL.

    The finite board baseline uses IO PLL /5/2. SLCR writes are volatile;
    fallback restores that baseline before loading the original image.
    """
    if period_ns == 10:
        return None
    if period_ns != 12:
        raise ValueError('unsupported candidate CPU clock period')

    def write(value):
        return (
            'mw.l 0xf8000008 0xdf0d && '
            f'mw.l 0xf8000170 {value} && '
            'mw.l 0xf8000004 0x767b && '
            'md.l 0xf8000170 1 && '
            f'itest.l *0xf8000170 == {value}'
        )

    return {
        'preload': 'itest.l *0xf8000170 == 0x00200500 && ' + write('0x00300400'),
        'restore': write('0x00200500'),
    }


def properties(tree):
    """Compare every property by path/value, independent of DTB layout/padding."""
    import libfdt

    values = {}

    def visit(node, path):
        off = tree.first_property_offset(node, quiet=(libfdt.NOTFOUND,))
        while off >= 0:
            prop = tree.get_property_by_offset(off)
            values[path + '/' + prop.name] = bytes(prop)
            off = tree.next_property_offset(off, quiet=(libfdt.NOTFOUND,))
        child = tree.first_subnode(node, quiet=(libfdt.NOTFOUND,))
        while child >= 0:
            visit(child, path + '/' + tree.get_name(child))
            child = tree.next_subnode(child, quiet=(libfdt.NOTFOUND,))

    visit(0, '')
    return values


def bit_header(data):
    """Check the native Xilinx .bit container and the physical target part."""
    pos = 0

    def take(n):
        nonlocal pos
        if pos + n > len(data):
            raise ValueError('truncated native bitstream')
        value = data[pos : pos + n]
        pos += n
        return value

    def u16():
        return int.from_bytes(take(2), 'big')

    if take(u16()) != bytes.fromhex('0ff00ff00ff00ff000'):
        raise ValueError('not a native Xilinx bitstream header')
    if u16() != 1:
        raise ValueError('invalid bitstream key prefix')
    fields = {}
    for key in (b'a', b'b', b'c', b'd'):
        if take(1) != key:
            raise ValueError('unexpected bitstream field order')
        fields[key.decode()] = take(u16()).rstrip(b'\0').decode('ascii')
    if take(1) != b'e':
        raise ValueError('missing bitstream payload')
    length = int.from_bytes(take(4), 'big')
    payload = take(length)
    if pos != len(data) or bytes.fromhex('aa995566') not in payload[:256]:
        raise ValueError('invalid native bitstream payload/length')
    if fields['b'] not in ('7z020clg400', '7z020clg400-2', 'xc7z020clg400-2'):
        raise ValueError('wrong FPGA physical target: ' + fields['b'])
    if fields['a'].split(';')[0] != 'system_top':
        raise ValueError('unexpected top-level design')
    return {'design': fields['a'], 'part': fields['b'], 'payload_bytes': length}


def check_elf(data, executable):
    """Reject wrong ABI and dynamically linked board tools before packaging."""
    if len(data) < 52 or data[:7] != b'\x7fELF\x01\x01\x01':
        raise ValueError('expected ELF32 little-endian version 1')
    kind, machine = struct.unpack_from('<HH', data, 16)
    if machine != 40 or kind != (2 if executable else 1):
        raise ValueError('expected ARM executable or relocatable module')
    if executable:
        offset = struct.unpack_from('<I', data, 28)[0]
        size, count = struct.unpack_from('<HH', data, 42)
        if not count or size < 32 or offset + size * count > len(data):
            raise ValueError('invalid executable program headers')
        for i in range(count):
            if struct.unpack_from('<I', data, offset + i * size)[0] in (2, 3):
                raise ValueError('board executable must be static (no DYNAMIC/INTERP)')


def verify_proof_inputs(name, entry, proof):
    """Bind both test snapshots to the reviewed files before accepting a result."""
    inputs = entry.get("inputs")
    if not isinstance(inputs, dict) or not inputs:
        raise ValueError(f"{name}: missing proof input identities")
    for field in ("inputs", "inputs_after"):
        if proof.get(field) != inputs:
            raise ValueError(f"{name}: missing or mismatched proof {field}")
    for path, expected in inputs.items():
        if not path or not isinstance(path, str) or not Path(path).is_file():
            raise ValueError(f"{name}: invalid proof input {path!r}")
        if sha(Path(path).read_bytes()) != expected:
            raise ValueError(f"{name}: proof input changed {path}")


def secure_queue_proof_valid(proof):
    """Require the actual queue cases, not merely a count of output strings."""
    import re

    logs = "\n".join(proof.get("results", []))
    required = [r"PASS rx_auth_model cycles=\d+"]
    lengths = (1, 17, 115, 251)
    required += [rf"PASS sec_rx_queue length={n} cases=5 checks=\d+" for n in lengths]
    required += [
        r"PASS aes8_cdc KAT hold inflight_cancel stopped_clock physical_scrub reuse",
        r"PASS ccm_cdc_clear partial_LOAD no_AES stopped_clock stale_token actual_RAM",
        r"PASS secure_activation plain0006 preserved_owner plain_retry secure0007 secure_retry teardown",
        r"PASS secure_activation bad_counter preserves_link teardown",
        r"PASS secure_activation altered0006 rejected teardown",
        r"PASS secure_activation expired0006 rejected teardown",
    ]
    return proof.get("status") == "PASS" and all(re.search(p, logs) for p in required)


def production_retained(args):
    """Package the retained PL image for one bounded experimental board entry.

    Reuses the proven production DT/FIT transform. Requires a reviewed,
    hash-bound admission plus fresh finite proofs; never approves a release or
    executes deployment.
    """
    import csv
    import importlib.util
    import re
    import tempfile

    import libfdt

    BUILD = ROOT / "local/build"

    def load(name, path):
        spec = importlib.util.spec_from_file_location(name, ROOT / path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    dt = load("prod_dt", "build-support/fpga/pl_io/board-driver/prepare_dt.py")

    def require(condition, message):
        if not condition:
            raise ValueError(message)

    def grown(blob, extra=8192):
        tree = libfdt.Fdt(blob)
        tree.resize(len(blob) + extra)
        return tree

    OWNER = {
        "compatible": b"sle,phy-frame\0".hex(),
        "reg-names": b"control\0io\0".hex(),
        "reg": struct.pack(">IIII", 0x43C10000, 0x1000, 0x43C40000, 0x4000).hex(),
        "clocks": struct.pack(">II", 1, 15).hex(),
        "sle,production-rx": "",
        "sle,production-tx": "",
    }

    def owner_properties(manifest):
        features = manifest['experimental_frame_interface']
        irq_props = (
            {
                "interrupts": struct.pack(">IIIIII", 0, 57, 4, 0, 56, 4).hex(),
                "interrupt-names": b"io\0control\0".hex(),
                "sle,irq-f2p": "",
            }
            if manifest.get("io_v1", {}).get("irq")
            else {}
        )
        fastlock_props = {"sle,timed-fastlock": ""} if manifest.get("timed_fastlock") else {}
        dma_props = {"sle,dma-hp1": ""} if manifest.get("io_v1", {}).get("dma") else {}
        return {
            **OWNER,
            **irq_props,
            **fastlock_props,
            **dma_props,
            **({'sle,ft2-link': ''} if 'ft2_link' in features else {}),
        }

    def transport_dt_from_base(manifest):
        base = args.kernel_build / "arch/arm/boot/dts/xilinx/zynq-ant.dtb"
        data = dt.production_tree(base.read_bytes(), manifest)
        nodes = dt.inventory(libfdt.Fdt(data))
        require(nodes[dt.PRODUCTION] == owner_properties(manifest), "transport owner properties")
        require(dt.DMA not in nodes and dt.TX not in nodes, "DMA remains in transport DT")
        references(nodes)
        return data

    def references(inventory):
        """Check reference providers and paths in the fixed proven-tree bindings.

        remove_provider additionally rejects unknown properties containing either
        removed DMA phandle. All other properties must retain their original bytes.
        """
        providers = {}
        for path, props in inventory.items():
            for key in ("phandle", "linux,phandle"):
                if key in props:
                    handle = int(props[key], 16)
                    require(
                        handle not in providers or providers[handle] == props, "duplicate phandle"
                    )
                    providers[handle] = props
        arrays = {
            "clocks": "#clock-cells",
            "dmas": "#dma-cells",
            "resets": "#reset-cells",
            "phys": "#phy-cells",
            "power-domains": "#power-domain-cells",
            "iommus": "#iommu-cells",
            "interrupts-extended": "#interrupt-cells",
            "pwms": "#pwm-cells",
        }
        singles = {
            "interrupt-parent",
            "spibus-connected",
            "sle,radio-spi",
            "phy-handle",
            "usb-phy",
            "remote-endpoint",
        }
        for path, props in inventory.items():
            for name, value in props.items():
                raw = bytes.fromhex(value)
                if path in ("/__symbols__", "/aliases") and name not in (
                    "phandle",
                    "linux,phandle",
                ):
                    target = raw.rstrip(b"\0").decode()
                    require(target in inventory, "dangling path " + path + "/" + name)
                kind = arrays.get(name)
                if name == "gpios" or name.endswith(("-gpios", "-gpio")):
                    kind = "#gpio-cells"
                fixed = 1 if name == "adi,band-ctl-post" else 0 if name in singles else None
                if not kind and fixed is None:
                    continue
                require(len(raw) % 4 == 0, "unaligned reference " + path + "/" + name)
                cells = list(struct.unpack(">" + "I" * (len(raw) // 4), raw))
                pos = 0
                while pos < len(cells):
                    handle = cells[pos]
                    if not handle and kind:
                        pos += 1
                        continue
                    require(handle in providers, "dangling phandle " + path + "/" + name)
                    if kind:
                        require(kind in providers[handle], "wrong provider " + path + "/" + name)
                    pos += 1 + (int(providers[handle][kind], 16) if kind else fixed)
                require(pos == len(cells), "malformed reference " + path + "/" + name)

    def bitstream(board, build_id, bit_sha):
        build = args.integration.resolve().parent
        results = build / "results"
        manifest = dt.production_binding(build / "candidate-integration.json")
        require(
            manifest == json.loads((results / "candidate-integration.json").read_text()),
            "staged/result manifest mismatch",
        )
        require(manifest.get("board") == board, "wrong board")
        summary = json.loads((build / "summary.json").read_text())
        require(
            summary["vivado_rc"] == 0 and summary["inputs_unchanged"] is True,
            "failed or drifted build",
        )
        recorded = (build / "results-manifest.json").read_bytes()
        require(sha(recorded) == summary["results_manifest_sha256"], "results manifest hash")
        recorded = json.loads(recorded)
        bit_path = "projects/ant/ant.runs/impl_1/system_top.bit"
        source_results = results
        checkpoint_lineage = build / "checkpoint-input.json"
        if checkpoint_lineage.is_file():
            lineage_bytes = checkpoint_lineage.read_bytes()
            require(
                minimal
                and lineage_bytes == (results / checkpoint_lineage.name).read_bytes()
                and sha(lineage_bytes) == recorded[checkpoint_lineage.name],
                "checkpoint lineage differs",
            )
            lineage = json.loads(lineage_bytes)
            source_results = Path(lineage["source_results"]).resolve(strict=True)
            require(source_results.is_relative_to(BUILD), "checkpoint outside project builds")
            checkpoint = Path(lineage["source"]).resolve(strict=True)
            runner = load(
                "retained_checkpoint_runner", "build-support/fpga/pl_io/board-build/run.py"
            )
            runner.checked_checkpoint(source_results, checkpoint, board)
            require(
                sha(checkpoint.read_bytes())
                == lineage["sha256"]
                == recorded["system-routed-input.dcp"]
                and (source_results / "candidate-integration.json").read_bytes()
                == (build / "candidate-integration.json").read_bytes(),
                "checkpoint ancestry differs",
            )
        ant_board.require_board(source_results, board)
        source_recorded = (
            json.loads((source_results.parent / "results-manifest.json").read_text())
            if source_results != results
            else recorded
        )
        for name in (
            "production-rx.tag",
            "production-tx.tag",
            "candidate-integration.json",
            bit_path,
        ):
            require((results / name).is_file(), "missing build output " + name)
            require(
                sha((results / name).read_bytes()) == recorded[name], "build output hash " + name
            )
        require(
            (results / "production-rx.tag").read_text()
            == "RECORD_CAPTURE=0; DT sle,production-rx required.\n",
            "RX tag",
        )
        require(
            (results / "production-tx.tag").read_text()
            == "TX_DMA_PRESENT=0; DT sle,production-tx required.\n",
            "TX tag",
        )
        require(
            sha((source_results / "cpu-address-map.tsv").read_bytes())
            == source_recorded["cpu-address-map.tsv"],
            "CPU map identity differs",
        )
        with (source_results / "cpu-address-map.tsv").open() as stream:
            rows = list(csv.DictReader(stream, delimiter="\t"))
        addresses = {
            r["segment"].rsplit("/", 1)[1]: (int(r["offset"], 0), int(r["range"], 0)) for r in rows
        }
        resources = ("sle_pl_io_rx_control", "sle_io_transport")
        require(
            not any(
                "sle_phy_tx_mmio" in str(r)
                or "sle_io_v1_mmio" in str(r)
                or int(r["offset"], 0) == 0x43C20000
                for r in rows
            ),
            "legacy TX or IO remains in production map",
        )
        reg = b"".join(struct.pack(">II", *addresses["SEG_data_" + n]) for n in resources)
        require(
            reg.hex() == OWNER["reg"],
            "production DT differs from actual CPU address map",
        )
        require(
            not any(
                "dma" in r["segment"].lower() or int(r["offset"], 0) in (0x7C400000, 0x7C420000)
                for r in rows
            ),
            "DMA remains in CPU map",
        )
        io = manifest["io_v1"]
        require(io["build_id"] == build_id, "wrong RETAINED build_id")
        require(
            manifest.get("lmac_rx_owner") is True and manifest.get("sec_subsystem") is True,
            "candidate lacks the integrated LMAC and SEC subsystem",
        )
        require(
            sha(json.dumps(io["manifest"], sort_keys=True).encode()) == build_id,
            "build_id manifest binding",
        )
        require(io["manifest"]["board"] == board, "build_id board mismatch")
        diagnostic = manifest.get("retained_diagnostics", False)
        require(
            type(diagnostic) is bool
            and io["manifest"].get("retained_diagnostics", False) == diagnostic
            and admission.get("retained_diagnostics", False) == diagnostic,
            "diagnostic variant differs from reviewed build",
        )
        # Inputs precede BUILD_ID installation; check that transform explicitly.
        integrate = load("retained_integrate", "build-support/fpga/pl_io/board-build/integrate.py")
        preparation_only = {
            "pl_io-ant/board_stage.tcl",
            "pl_io-ant/io_transport_bd.tcl",
        }
        prepared = source_results if source_results != results else build
        lineage_path = build / "postroute-input.json"
        if lineage_path.is_file():
            lineage_bytes = lineage_path.read_bytes()
            require(
                lineage_bytes == (results / lineage_path.name).read_bytes()
                and sha(lineage_bytes) == recorded[lineage_path.name],
                "postroute lineage changed",
            )
            lineage = json.loads(lineage_bytes)
            prepared = Path(lineage["previous_results"]).resolve(strict=True)
            require(prepared.is_relative_to(BUILD), "postroute ancestor outside project builds")
            require(
                sha((prepared / "candidate-integration.json").read_bytes())
                == lineage["candidate_integration_sha256"]
                == sha((build / "candidate-integration.json").read_bytes())
                and sha((prepared / "source-inputs.json").read_bytes())
                == lineage["previous_source_inputs_sha256"],
                "postroute ancestor integration differs",
            )
            checkpoint = next(
                (
                    prepared / name
                    for name in (
                        "reports/system-routed.dcp",
                        "reports/system-routed-early.dcp",
                        "projects/ant/ant.runs/impl_1/system_top_routed.dcp",
                    )
                    if (prepared / name).is_file()
                ),
                None,
            )
            require(checkpoint is not None, "postroute ancestor lacks routed checkpoint")
            require(
                sha(checkpoint.read_bytes())
                == lineage["routed_checkpoint_sha256"]
                == sha((build / "system-routed-input.dcp").read_bytes())
                == recorded["system-routed-input.dcp"],
                "postroute checkpoint lineage differs",
            )
            runner = load("retained_board_runner", "build-support/fpga/pl_io/board-build/run.py")
            runner.checked_checkpoint(prepared, checkpoint, board)
            require(
                json.loads((prepared.parent / "summary.json").read_text())["inputs_unchanged"],
                "postroute ancestor inputs changed",
            )
            script = "pl_io-ant/board_postroute_opt.tcl"
            require(
                (build / script).read_bytes()
                == (results / script).read_bytes()
                == (ROOT / "platforms/e310/fpga/ant/board_postroute_opt.tcl").read_bytes()
                and sha((results / script).read_bytes()) == recorded[script],
                "postroute execution script changed",
            )
        staged_path, io_source, transform = integrate.io_build_target()
        require(staged_path in io["manifest"]["inputs"], "missing IO RTL in BUILD_ID")
        for name, expected in io["manifest"]["inputs"].items():
            data = (source_results / name).read_bytes()
            if lineage_path.is_file() and name in preparation_only:
                # The runner overlays these unused BD-generation scripts while
                # implementing the authenticated parent DCP. Bind their original
                # instantiated meaning to that parent, and verify the overlay.
                require(
                    data
                    == (results / name).read_bytes()
                    == (ROOT / "platforms/e310/fpga/ant" / Path(name).name).read_bytes()
                    and sha(data) == recorded[name],
                    "postroute preparation overlay changed " + name,
                )
                data = (prepared / name).read_bytes()
            if name == staged_path:
                original = io_source.read_text()
                require(
                    data == transform(original, bytes.fromhex(build_id)).encode(),
                    "installed IO transform differs",
                )
                data = original.encode()
            require(sha(data) == expected, "staged input changed " + name)
        for name, digest in io["manifest"]["tool_contracts"].items():
            actual = sha((ROOT / name).read_bytes())
            override = admission.get("report_tool_overrides", {}).get(name)
            require(
                actual == digest
                or (
                    minimal
                    and name
                    in (
                        "build-support/fpga/pl_io/board-build/run.py",
                        "build-support/fpga/vivado_local.py",
                    )
                    and override == {"build_sha256": digest, "current_sha256": actual}
                ),
                "bound build tool changed " + name,
            )
        staged = (source_results / staged_path).read_text()
        require(staged == (prepared / staged_path).read_text(), "result IO RTL differs")
        literal = re.search(r"localparam \[255:0\] BUILD_ID = 256.h([0-9a-f]{64});", staged).group(
            1
        )
        require(bytes.fromhex(literal)[::-1].hex() == build_id, "installed build_id")
        bit = (results / bit_path).read_bytes()
        if not args.dry_run:
            require(
                Path(admission["artifacts"]["bit"]["path"]).resolve()
                == (results / bit_path).resolve(),
                "admission bit path differs from reviewed implementation",
            )
            require(sha(bit) == bit_sha, "wrong board/RETAINED bitstream")
        print(board, "bit", sha(bit), "header", bit_header(bit), "build_id", build_id)
        return bit, manifest

    def checked_kernel():
        module = args.module.resolve()
        module_dir = module.parent
        built = json.loads((module_dir / "build-manifest.json").read_text())
        require(built["exit_code"] == 0 and built["modinfo_exit_code"] == 0, "module build failed")
        require(sha(module.read_bytes()) == built["module_sha256"], "module hash")
        verify_module_sources(built)
        require(
            subprocess.check_output(["modinfo", "-F", "vermagic", str(module)], text=True).strip()
            == VERMAGIC,
            "module vermagic",
        )
        check_elf(module.read_bytes(), executable=False)
        return kernel_payload(args.kernel_build, module)

    def verified_fit():
        base = args.fit.read_bytes()
        require(sha(base) == args.fit_sha256, "source FIT hash")
        before = properties(libfdt.Fdt(base))
        require(sha(before["/images/fdt@1/data"]) == args.fit_dt_sha256, "source FIT DT hash")
        return base, before

    def assemble():
        integrated = dt.production_binding(args.integration)
        device_tree = transport_dt_from_base(integrated)
        module = args.module.resolve()
        module_dir = module.parent
        kernel, kernel_identity = checked_kernel()
        built = json.loads((module_dir / "build-manifest.json").read_text())
        files = {
            "sle_pl_io_rx.ko": module,
            "timeout": args.retained_timeout,
            "pl_io_configure_tx": args.tx_config,
            "configure.sh": args.retained_config,
        }
        for name in ("sle_io_probe", "sle_pl_io_tnode", "sle_pl_io_gnode"):
            files[name] = args.retained_runtime_dir / name
        board = args.board
        build_id = admission["build_id"]
        bit_sha = admission["artifacts"]["bit"]["sha256"]
        destination = args.out.resolve()
        require(not destination.exists(), "output already exists " + str(destination))
        base, before = verified_fit()
        bit, manifest = bitstream(board, build_id, bit_sha)
        require(
            built.get("retained_diagnostics", False) == manifest.get("retained_diagnostics", False),
            "module diagnostic option differs from PL",
        )
        tree = grown(base, len(bit) + len(device_tree) + len(kernel) + 8192)
        for path, value in (("/images/fdt@1", device_tree), ("/images/fpga@1", bit)):
            tree.setprop(tree.path_offset(path), "data", value)
        require(before["/images/fpga@1/hash@1/algo"] == b"md5\0", "FPGA FIT hash type")
        tree.setprop(tree.path_offset("/images/fpga@1/hash@1"), "value", hashlib.md5(bit).digest())
        set_fit_kernel(tree, before, kernel)
        tree.pack()
        output = bytes(tree.as_bytearray())
        after = properties(libfdt.Fdt(output))
        changes = sorted(k for k in before.keys() | after.keys() if before.get(k) != after.get(k))
        require(
            changes
            == [
                "/images/fdt@1/data",
                "/images/fpga@1/data",
                "/images/fpga@1/hash@1/value",
                *FIT_KERNEL_CHANGES,
            ],
            "FIT allow-list mismatch",
        )
        print(board, "FIT allow-list PASS", ", ".join(changes))
        payload = {
            "sle-io.itb": output,
            "build_id": (build_id + "\n").encode(),
            "admission.json": args.acceptance.read_bytes(),
            "module-build.json": (module_dir / "build-manifest.json").read_bytes(),
            "kernel-build.json": (json.dumps(kernel_identity, indent=2) + "\n").encode(),
        }
        clock = fclk0_boot_commands(manifest.get("cpu_clock", {}).get("period_ns", 10))
        if clock:
            payload["fclk0-boot.json"] = (json.dumps(clock, indent=2) + "\n").encode()
        # After verified boot/configuration only; failure retains the binding.
        payload["finite-check.sh"] = """#!/bin/sh
set -eu
cd "$(dirname "$0")"
sha256sum -c SHA256SUMS >/dev/null
test "$(uname -r)" = @KERNEL@
if [ -n "${SLE_BOARD_UID:-}" ]; then
    test "$(dmesg | sed -n 's/.*SPI-NOR-UniqueID //p')" = "$SLE_BOARD_UID"
fi
exec 9>/run/sle-pl-device.lock
flock -n 9
if pidof sle_pl_io_tnode sle_pl_io_gnode >/dev/null; then exit 71; fi
test "$(cat /sys/module/sle_pl_io_rx/refcnt)" = 0
./sle_io_probe --backend v1-probe --build @BUILD_ID@
for mode in recovery recovery-stop recovery-kill recovery-stop-kill; do
	./timeout -s TERM -k 1s 5s ./sle_io_probe --check "$mode" || {
		echo "STOP: $mode failed; retained binding requires explicit recovery" >&2
		exit 72
	}
	test "$(cat /sys/module/sle_pl_io_rx/refcnt)" = 0
done
if dmesg | grep -Ei 'Oops:|BUG:|Call Trace:|Kernel panic|Unhandled fault|imprecise'; then exit 73; fi
echo 'PASS: four finite no-EVENT recovery cases; G/T and RX stress still TODO(HIL)'
""".replace("@KERNEL@", KERNEL).replace("@BUILD_ID@", build_id).encode()
        if clock:
            payload["finite-check.sh"] = payload["finite-check.sh"].replace(
                b'set -eu\n',
                b'set -eu\ntest "$(devmem 0xf8000170)" = 0x00300400\n',
                1,
            )
        for name, path in {**files, "pl_io_configure_profile": args.profile}.items():
            payload[name] = path.read_bytes()
            if name == "pl_io_configure_profile":
                require(sha(payload[name]) == args.profile_sha256, "profile binary hash")
            require(
                admission["runtime"].get(str(path.resolve())) == sha(payload[name]),
                "runtime is not bound by admission " + name,
            )
            if name not in ("sle_pl_io_rx.ko", "configure.sh"):
                check_elf(payload[name], executable=True)
        payload["SHA256SUMS"] = "".join(
            f"{sha(data)}  {name}\n" for name, data in sorted(payload.items())
        ).encode()
        with tempfile.TemporaryDirectory(prefix="retained-package-", dir=BUILD) as tmp:
            staged = Path(tmp) / destination.name
            staged.mkdir()
            for name, data in payload.items():
                path = staged / name
                path.write_bytes(data)
                path.chmod(
                    0o755
                    if name in files
                    and name != "sle_pl_io_rx.ko"
                    or name in ("pl_io_configure_profile", "finite-check.sh")
                    else 0o644
                )
            subprocess.run(["sha256sum", "-c", "SHA256SUMS"], cwd=staged, check=True)
            staged.rename(destination)
        print(
            board,
            "package",
            destination,
            "FIT_SHA256",
            sha(payload["sle-io.itb"]),
            "build_id",
            payload["build_id"].decode().strip(),
        )
        print("PASS: offline package checks only; deployment and all board behavior TODO(HIL)")

    if args.dry_run:
        admission = {}
        minimal = False
        manifest = dt.production_binding(args.integration)
        build_id = manifest["io_v1"]["build_id"]
        _, manifest = bitstream(args.board, build_id, None)
        device_tree = transport_dt_from_base(manifest)
        if args.fit:
            verified_fit()
        if args.dtb:
            require(device_tree == args.dtb.read_bytes(), "packaged DT differs from supplied DT")
        print("PASS: build identity, routed address map and production DT")
        return
    require(args.out.resolve().parent == BUILD, "RETAINED output must be in local/build")
    require(not args.out.exists(), "RETAINED output already exists")
    admission = json.loads(args.acceptance.read_text())
    minimal = admission.get("physical_scope") == "minimal-authorized-hil"
    if minimal:
        require(
            admission.get("unverified_physical") == ["full_cdc", "bus_skew"]
            and admission.get("hil_authorization")
            and json.loads((args.integration.parent / "summary.json").read_text()).get(
                "minimal_artifacts"
            )
            is True,
            "minimal HIL scope must retain physical qualification gaps and authorization",
        )
    require(
        admission.get("schema") == 1 and admission.get("scope") == "secure-native-security",
        "wrong finite admission scope",
    )
    require(
        admission.get("board") == args.board
        and re.fullmatch(r"[0-9a-f]{64}", admission.get("build_id", ""))
        and admission["build_id"] == json.loads(args.integration.read_text())["io_v1"]["build_id"],
        "admission board/build mismatch",
    )
    require(
        admission.get("release_qualified") is False and admission.get("hil_passed") is False,
        "offline package cannot claim release or HIL",
    )
    require(
        admission.get("checks")
        == {
            name: (None if minimal and name == "stop_coordinator_cdc" else True)
            for name in (
                "source_identity",
                "sta_internal",
                "stop_coordinator_cdc",
                "pins_ps_unchanged",
                "tail_scope_retained",
                "recovery_plan",
            )
        },
        "finite admission review incomplete",
    )
    required = {
        "C",
        "SECURE-DATA",
        "SECURE-QUEUE",
        "SECURE-contract",
        "driver",
        "LMAC-BIDIR",
        "LMAC-contract",
        "LMAC-mirror",
        "SECURE-ACTIVATE",
        "SECURE-ACTIVATE-contract",
        "SECURE-NATIVE",
    }
    require(set(admission.get("proofs", {})) == required, "missing finite proof")
    for name, entry in admission["proofs"].items():
        data = Path(entry["path"]).read_bytes()
        require(sha(data) == entry["sha256"], "proof changed " + name)
        proof = json.loads(data)
        verify_proof_inputs(name, entry, proof)
        passed = proof.get("status", proof.get("result")) == "PASS"
        if name == "driver":
            passed = proof.get("exit_code") == 0 and (
                proof.get("source_unchanged") is True or (minimal and passed)
            )
        if name == "SECURE-DATA":
            passed = passed and proof.get("secure_data", {}).get("cases") == 7
            passed = (
                passed
                and proof.get("secure_secure_reply", {}).get("cases") == 2
                and proof["secure_secure_reply"].get("ifs_us") == 125
                and proof["secure_secure_reply"].get("cached_retransmission") is True
                and proof.get("secure_rx_lifecycle") == "PASS"
                and proof.get("secure_self")
                == dict(empty_self=True, protected_peer=True, counters=True, teardown=True)
            )
        if name == "SECURE-ACTIVATE":
            passed = passed and proof.get("secure_activation") == dict(
                cases=5,
                same_connection=True,
                preserve_owner=True,
                public_results=True,
                erasure=True,
            )
        if name == "SECURE-NATIVE":
            passed = (
                passed
                and proof.get("commands")
                and all(c.get("exit") == c.get("expected", 0) for c in proof["commands"])
            )
        if name == "SECURE-QUEUE":
            passed = passed and secure_queue_proof_valid(proof)
        if name == "LMAC-BIDIR":
            passed = passed and proof.get("lmac_bidirectional", {}).get("cases") == 5
            passed = passed and proof["lmac_bidirectional"].get("security_datapath") is True
        if name == "LMAC-mirror":
            passed = passed and proof.get("cases") == 13
        require(passed, "proof failed " + name)
    for name, entry in admission.get("artifacts", {}).items():
        require(
            sha(Path(entry["path"]).read_bytes()) == entry["sha256"],
            "admission artifact changed " + name,
        )
    require(
        {"runtime", "reports", "sources"} <= set(admission),
        "missing runtime/report/source identities",
    )
    for group in ("runtime", "reports", "sources"):
        require(admission[group], "empty identity group " + group)
        for path, expected in admission[group].items():
            require(sha(Path(path).read_bytes()) == expected, "admission identity changed " + path)
    assemble()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--board', choices=(ant_board.BOARD,), default=ant_board.BOARD)
    parser.add_argument('--integration', type=Path, required=True)
    parser.add_argument(
        '--dry-run',
        action='store_true',
        help='check the routed build and DT without creating a FIT',
    )
    parser.add_argument('--fit', type=Path, help='reviewed E310 FIT image')
    parser.add_argument('--fit-sha256', help='expected SHA-256 of the source FIT')
    parser.add_argument('--fit-dt-sha256', help='expected SHA-256 of the DTB in the source FIT')
    parser.add_argument('--dtb', type=Path, help='compare with the generated DT in a dry run')
    parser.add_argument('--kernel-build', type=Path, required=True)
    parser.add_argument('--module', type=Path)
    parser.add_argument('--profile', type=Path, help='static ARM profile executable')
    parser.add_argument('--profile-sha256', help='expected SHA-256 of the profile executable')
    parser.add_argument('--acceptance', type=Path)
    parser.add_argument('--out', type=Path)
    parser.add_argument('--tx-config', type=Path)
    parser.add_argument('--retained-runtime-dir', type=Path)
    parser.add_argument('--retained-timeout', type=Path)
    parser.add_argument('--retained-config', type=Path)
    args = parser.parse_args()
    if args.dtb and not args.dry_run:
        parser.error('--dtb is a dry-run comparison')
    fit_inputs = (args.fit, args.fit_sha256, args.fit_dt_sha256)
    if (not args.dry_run or any(fit_inputs)) and not all(fit_inputs):
        parser.error('supply --fit, --fit-sha256 and --fit-dt-sha256 together')
    if not args.dry_run:
        for name in (
            'module',
            'acceptance',
            'out',
            'tx_config',
            'profile',
            'profile_sha256',
            'retained_runtime_dir',
            'retained_timeout',
            'retained_config',
        ):
            if not getattr(args, name):
                parser.error('missing --' + name.replace('_', '-'))
    try:
        import libfdt
    except ImportError as exc:
        parser.error(f'python-libfdt is required: {exc}')
    try:
        production_retained(args)
    except (
        ValueError,
        RuntimeError,
        OSError,
        KeyError,
        TypeError,
        subprocess.CalledProcessError,
        libfdt.FdtException,
        zlib.error,
        struct.error,
    ) as exc:
        parser.error(str(exc))


if __name__ == '__main__':
    main()
