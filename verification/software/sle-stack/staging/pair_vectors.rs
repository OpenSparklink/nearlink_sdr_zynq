// SPDX-License-Identifier: AGPL-3.0-only
//! Exercise production G-side derivation from a synthetic post-ECDH checkpoint.
//! Run via gen_pair_vectors.py --check-rust BUILD_DIR after the host build.

use sle_crypto::pairing_abi::{SLE_PAIR_PROFILE_WS63, sle_pair_state_t_SLE_PAIR_WAIT_RB};
use sle_host::pair::{self, Config, Frame, Material, Pair, Pdu};
use std::io::{self, Read};

fn receive(p: &mut Pair, opcode: u16, body: &[u8], sn: u8) {
    let mut wire = opcode.to_le_bytes().to_vec();
    wire.push(body.len() as u8);
    wire.extend_from_slice(body);
    let frame = Frame {
        kind: 3,
        data: &wire,
        sn,
        duplicate: false,
    };
    let peer = p.cfg.t_addr;
    let rx = pair::control(p, &peer, frame, 1, &mut [0; 73]).unwrap();
    assert!(rx.pairing && !rx.duplicate);
}

fn main() {
    // The input contains only public, deterministic unit-test material.
    let mut bytes = [0; 88];
    io::stdin().read_exact(&mut bytes).unwrap();
    let (dh, lk, cmac, aes, iv) = (
        &bytes[..32],
        &bytes[32..48],
        &bytes[48..64],
        &bytes[64..80],
        &bytes[80..],
    );
    for (variant, key) in [(0, cmac), (SLE_PAIR_PROFILE_WS63, aes)] {
        let mut p = Pair {
            state: sle_pair_state_t_SLE_PAIR_WAIT_RB,
            cfg: Config {
                variant,
                g_addr: [0xee, 0xef, 0x33, 0x9b, 0x8d, 0x5c],
                t_addr: [1, 2, 3, 4, 5, 6],
                sync_low32: 0x1c4eac4a,
                ..Default::default()
            },
            dh_le: dh.try_into().unwrap(),
            ra: std::array::from_fn(|i| 0x20 + i as u8),
            giv_skd: std::array::from_fn(|i| 0x60 + i as u8),
            ..Default::default()
        };
        let mut outgoing = Pdu::default();
        receive(&mut p, 0x13a, &(0x40..0x50).collect::<Vec<_>>(), 0);
        assert_eq!(p.link_key, lk);
        assert!(pair::pop(&mut p, &mut outgoing));
        // Echo the expected confirmation to reach the session KDF. This
        // checkpoint tests key derivation, not peer authentication.
        let confirmation = p.expected_dh;
        receive(&mut p, 0x142, &confirmation, 1);
        assert!(pair::pop(&mut p, &mut outgoing));
        receive(&mut p, 5, &(0x70..0x7c).collect::<Vec<_>>(), 0);
        receive(&mut p, 6, &[], 1);
        if variant == SLE_PAIR_PROFILE_WS63 {
            pair::seed_counters(&mut p, 5, 7).unwrap();
        }
        let mut material = Material::default();
        pair::handoff(&mut p, &mut material).unwrap();
        assert_eq!(material.key, key);
        assert_eq!(material.iv, iv);
    }
    println!("production pairing derivation and handoff: CMAC and AES PASS");
}
