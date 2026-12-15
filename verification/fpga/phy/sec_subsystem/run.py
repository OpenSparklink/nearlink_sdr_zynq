#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Run selected SEC benches, or the full offline regression by default."""

import argparse
import os
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import (
    ROOT,
    RTL,
    CONTROL,
    Runner,
    aes8_sources,
    workspace,
    control_file,
    phy_file,
    require_icarus_break,
)

# Multiple tops share the queue and seal fixtures. Select each top explicitly.
BENCH = {
    "tb_sec_trng": "tb_sec_trng",
    "tb_reject_event": "tb_reject_event",
    "tb_sec_ccm": "tb_sec_ccm",
    "tb_sec_ccm_stream": "tb_sec_ccm_stream",
    "tb_aes8_cdc": "tb_sec_rx_queue",
    "tb_ccm_cdc_clear": "tb_sec_rx_queue",
    "tb_sec_rx_queue": "tb_sec_rx_queue",
    "tb_sec_tx_seal": "tb_sec_tx_seal",
    "tb_tx_wire_erase": "tb_sec_tx_seal",
    "tb_sec_kdf": "tb_sec_kdf",
    "tb_sec_ecdh": "tb_sec_ecdh",
    "tb_sec_subsystem": "tb_sec_subsystem",
}
MODELS = {"tb_tx_seal_model": "tb_sec_tx_seal", "tb_rx_auth_model": "tb_sec_rx_queue"}


def check(sim, top, args):
    def run(sources, *opts, params=None, marker="PASS", roms=False):
        bench = BENCH.get(top) or MODELS[top]
        image = sim.compile(top, [*sources, HERE / f"{bench}.sv"], parameters=params, roms=roms)
        print(sim.simulate(image, *opts, marker=marker).strip(), flush=True)

    if top in MODELS:
        import vectors

        trace = (
            args.vectors.resolve(strict=True)
            if args.vectors
            else vectors.write_transition(sim.out, top)
        )
        return run(
            sorted((CONTROL / "model_generated").glob("*.v")),
            f"+VECTORS={trace}",
        )
    if top == "tb_sec_trng":
        return run([phy_file("sle_sec_trng.v")], marker="PASS startup and continuous APT")
    if top == "tb_reject_event":
        return run(
            [
                phy_file(f"sle_phy_{name}.v")
                for name in ("gfsk_tx", "frame_tx_bits", "tx_frame_chain")
            ],
            roms=True,
        )
    if top == "tb_tx_wire_erase":
        return run([phy_file("sle_lmac_tx_wire_cache.v")])

    import vectors

    sources = [*aes8_sources(args.aes8_source), phy_file("sle_sec_aes8.v")]
    ecdh = [phy_file(f"sle_sec_{name}.v") for name in ("p256_field", "ecdh_p256", "drbg")]
    if top == "tb_sec_ecdh":
        vectors.write_ecdh(sim.out)
        return run(
            [*sources, *ecdh],
            marker="PASS P-256 ECDH",
        )
    if top in ("tb_sec_kdf", "tb_sec_subsystem"):
        sources.extend([phy_file("sle_sec_cmac.v"), phy_file("sle_sec_kdf.v")])
        if top == "tb_sec_kdf":
            vectors.write_kdf(sim.out)
            return run(sources, marker="PASS command rejection")
        sources.extend([phy_file("sle_sec_key_vault.v"), *ecdh])
        sources.extend(
            control_file(f"sle_sec_{name}.v")
            for name in ("regs", "dispatch", "aes_arbiter", "staging", "subsystem")
        )
        vectors.write_vectors(sim.out)
        sim.lint(sources)
        run(sources, params={"TWO_PEERS": 1}, marker="bidirectional ECDH")
        return run(
            sources, params={"TWO_PEERS": 0}, marker="PASS: SEC subsystem standalone regression"
        )

    sources.extend(
        [
            phy_file("sle_sec_aes8_cdc.v"),
            phy_file("sle_sec_ccm_word_ram.v"),
            phy_file("sle_sec_ccm.v"),
        ]
    )
    if top in ("tb_aes8_cdc", "tb_ccm_cdc_clear"):
        for reset in (0, 1):
            run(sources, params={"RESET_RELEASE": reset})
        return
    if top in ("tb_sec_tx_seal", "tb_sec_rx_queue"):
        sources.extend(
            phy_file(f"sle_sec_{name}.v")
            for name in ("shared_ccm", "tx_seal", "rx_packet", "queue_crypto")
        )
        sources.extend(sorted(RTL.rglob("sle_lmac_*.v")))
        sources.extend(sorted((CONTROL / "model_generated").glob("*.v")))
        sources.extend(
            control_file(f"sle_io_{name}.v") for name in ("security", "rx_owner", "sec_tx")
        )
        sources.extend(
            phy_file(f"sle_phy_rx_{name}.v")
            for name in ("slot_owner", "observation", "payload_store", "frame_queue")
        )

    lengths = {"tb_sec_ccm": (1, 17, 251), "tb_sec_rx_queue": (1, 17, 115, 251)}
    for n in lengths.get(top, (17,)):
        vector = vectors.write_ccm(sim.out, n, 1, 1)
        opts = (f"+vector={vector}", f"+length={n}")
        if top == "tb_sec_ccm":
            run(sources, *opts, marker="CCM_PASS")
        elif top == "tb_sec_ccm_stream":
            run(sources, *opts, "+period=200", "+crc=3", marker="CCM_STREAM_PASS")
        elif top == "tb_sec_tx_seal":
            run(sources, *opts, f"+next={vectors.write_ccm(sim.out,n,1,2)}")
            long = vectors.write_ccm(sim.out, 1520, 1, 1)
            successor = vectors.write_ccm(sim.out, 1520, 1, 2)
            run(
                sources,
                "+length=1520",
                f"+vector={long}",
                f"+next={successor}",
                params={"CAPACITY": 1520},
                marker="PASS long TX seal",
            )
        elif top == "tb_sec_rx_queue":
            tx = vectors.write_ccm(sim.out, n, 0, 1)
            for resident in (0, 1):
                run(
                    sources,
                    *opts,
                    f"+tx_vector={tx}",
                    params={"RESIDENT_CACHE": 1, "FAST_AES": 1} if resident else None,
                    marker="PASS sec_rx_queue",
                )

    if top == "tb_sec_rx_queue":
        rx = vectors.write_ccm(sim.out, 3, 1, 1, activation=True)
        tx = vectors.write_ccm(sim.out, 3, 0, 0)
        for variant in (
            "ACTIVATE",
            "ACTIVATE_ALTERED",
            "ACTIVATE_EXPIRED",
            "ACTIVATE_BAD_COUNTER",
        ):
            run(
                sources,
                "+length=3",
                f"+vector={rx}",
                f"+tx_vector={tx}",
                "+" + variant,
                marker="PASS secure_activation",
            )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--top", action="append", choices=[*BENCH, *MODELS])
    parser.add_argument(
        "--aes8-source",
        type=Path,
        default=os.environ.get("SLE_AES8_SOURCE", ROOT / "local/build/pl-context-inputs/aes8"),
    )
    parser.add_argument(
        "--vectors", type=Path, help="27-row external transition trace for one model top"
    )
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    selected = args.top or [*MODELS, *BENCH]
    if args.vectors and (len(selected) != 1 or selected[0] not in MODELS):
        parser.error("--vectors requires one model top")
    if "tb_sec_ecdh" in selected:
        require_icarus_break(parser)
    with workspace(args.out) as out:
        sim = Runner(out, timeout=1800)
        for top in selected:
            print(top, flush=True)
            check(sim, top, args)


if __name__ == "__main__":
    main()
