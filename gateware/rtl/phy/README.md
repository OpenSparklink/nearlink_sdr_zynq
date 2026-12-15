# PHY RTL

The E310 architecture submits an EVENT from the Linux driver and consumes the resulting observations. [RX commit](lmac/sle_lmac_rx_commit.v) and [TX cache](lmac/sle_lmac_tx_wire_cache.v) retain each slot’s receive history and outstanding ciphertext. [P-256](sec/sle_sec_ecdh_p256.v) and the [key vault](sec/sle_sec_key_vault.v) handle pairing material inside PL.

The E310 board build stages FT1/FT2 RX, shared TX, LMAC and CCM,
with the fixed ADI DAC boundary.
[Board integration](../../../build-support/fpga/pl_io/board-build/README.md)

| Directory | Contents |
|---|---|
| [ft1](ft1/) | FT1 receive and transmit chains, GFSK ROMs |
| [ft2](ft2/) | FT2 receive and transmit chains, Polar decoder and rank table |
| [rx_queue](rx_queue/) | Frame queue, slot ownership, observations and payload storage |
| [tx_dac](tx_dac/) | LMAC transmit path, timed replies, waveform selection and DAC output |
| [lmac](lmac/) | Slot contexts, RX/TX commit and retransmission cache |
| [sec](sec/) | Cryptographic engines, key storage and packet security |
| [model_generated](model_generated/) | Generated LMAC offer control |

From the repository root, check the GFSK ROMs and use Icarus Verilog to
elaborate the FT1 and FT2 transmitters and the FM discriminator.

```sh
.venv/bin/python -B verification/fpga/phy/gfsk_tx/gen_rom.py --check
iverilog -t null -s sle_phy_tx_frame_chain -s sle_phy_ft2_tx \
  -s sle_phy_fm_discriminator gateware/rtl/phy/ft1/*.v gateware/rtl/phy/ft2/*.v
```

The OOC runner binds the top, parameters, and RTL hashes to a passed
functional case. This example prepares the frame TX proof and then runs
standalone synthesis in the configured Vivado container.

```sh
.venv/bin/python -B verification/fpga/phy/tx_chain/check_frame_tx.py \
  --out build/phy-frame-tx-NEW
mkdir -p local/build
.venv/bin/python -B build-support/fpga/phy/ooc/run.py \
  --proof build/phy-frame-tx-NEW/result.json \
  --source gateware/rtl/phy/ft1/sle_phy_frame_tx_bits.v \
  --top sle_phy_frame_tx_bits --out local/build/phy-ooc-frame-tx-NEW
```

The runner uses a fresh output directory and records the synthesis inputs,
timing estimate, resources, and completion status. The board build performs
its own placement, routing, and timing checks.
