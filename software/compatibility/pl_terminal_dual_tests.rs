// SPDX-License-Identifier: AGPL-3.0-only

//! Offline dual-link access scheduling and SSAP payload isolation.
//! TODO(HIL): gap admission requires A1 TX/RX under a retained LMAC binding.
use sle_controller::{
    clock::PREAMBLE_NS,
    profile::TxIndication,
    schedule::{Calendar, Connection, Gap, Overhead, Refusal},
};
use sle_crypto::pairing_abi::terminal_pair_t_state_TERMINAL_T_ENCRYPTED as ENCRYPTED;
use sle_host::{
    dtap,
    pair_target::{self, Frame, Target},
    ssap::{Codec, Write, client},
    terminal::Server,
};

const PERIOD: i64 = 50_000_000;
const SWITCH: i64 = 1_000_000;
const WINDOW: i64 = 2_250_000;
const FIRST: i64 = SWITCH + PREAMBLE_NS;

#[test]
fn confirmed_slot_switch_keeps_pairing_handle_and_lookahead_together() {
    use super::{Pairing, PeerSlot, pl_security::SecHandle};
    use sle_crypto::pl_abi as pl;

    let peer = |slot, token, frame, byte| {
        let mut pairing = Pairing {
            slot,
            handle: Some(SecHandle::for_test(slot, token)),
            ..Default::default()
        };
        pairing.app.context_slot = slot;
        pairing.app.pairing.pair.tx_next = token;
        pairing.app.pair_tx.data[0][0] = byte;
        let mut objects = pl::sle_io_backend {
            lmac_next: frame,
            lmac_next_length: u32::from(byte),
            ..Default::default()
        };
        objects.security.id = token.to_le();
        objects.lmac_next_payload[0] = byte;
        (pairing, objects)
    };
    let (mut first, mut b) = peer(0, 31, 41, 1);
    let (mut second, objects) = peer(1, 32, 42, 2);
    let tx_addresses = [
        first.app.pair_tx.data.as_ptr(),
        second.app.pair_tx.data.as_ptr(),
    ];
    let mut pairing = &mut first;
    let mut saved = PeerSlot {
        pairing: &mut second,
        objects,
    };
    let status =
        pl::SLIO_SCHEDULE_SUPPORTED | pl::SLIO_SCHEDULE_BOUND | pl::SLIO_SCHEDULE_RESIDENT_SECURITY;
    let target = status | (1 << 4) | (1 << 12);
    saved.pairing.handle = Some(SecHandle::for_test(0, 32));
    assert_eq!(
        saved.select(-1, &mut b, &mut pairing),
        Err(-(pl::ESTALE as i32))
    );
    saved.pairing.handle = Some(SecHandle::for_test(1, 31));
    assert_eq!(
        saved.select(-1, &mut b, &mut pairing),
        Err(-(pl::ESTALE as i32))
    );
    saved.pairing.handle = Some(SecHandle::for_test(1, 32));
    assert_eq!(
        saved.exchange_confirmed(&mut b, &mut pairing, status),
        Err(-(pl::ESTALE as i32))
    );
    assert_eq!(
        saved.exchange_confirmed(&mut b, &mut pairing, target | pl::SLIO_SCHEDULE_PENDING),
        Err(-(pl::EBUSY as i32))
    );
    assert_eq!((pairing.slot, b.lmac_next), (0, 41));
    for (confirmed, slot, token, frame, byte) in [(target, 1, 32, 42, 2), (status, 0, 31, 41, 1)] {
        saved
            .exchange_confirmed(&mut b, &mut pairing, confirmed)
            .unwrap();
        assert_eq!(pairing.handle, Some(SecHandle::for_test(slot, token)));
        assert_eq!(u64::from_le(b.security.id), token);
        assert_eq!(pairing.app.pairing.pair.tx_next, token);
        assert_eq!(
            pairing.app.pair_tx.data.as_ptr(),
            tx_addresses[slot as usize]
        );
        assert_eq!(pairing.app.pair_tx.data[0][0], byte);
        assert_eq!(
            (b.lmac_next, b.lmac_next_length, b.lmac_next_payload[0]),
            (frame, u32::from(byte), byte)
        );
    }
}

#[test]
fn keygen_and_revoke_only_change_the_callback_owner() {
    use super::{Pairing, handle, pl_security::SecHandle};
    let mut a = Pairing::default();
    let mut b = Pairing {
        slot: 1,
        ..Default::default()
    };
    unsafe {
        let first = handle((&raw mut a).cast());
        let second = handle((&raw mut b).cast());
        first.write(Some(SecHandle::for_test(0, 51)));
        second.write(Some(SecHandle::for_test(1, 52)));
        assert_eq!(second.read(), Some(SecHandle::for_test(1, 52)));
    }
    let mut backend = sle_crypto::pl_abi::sle_io_backend {
        session: 7,
        next_id: 100,
        context: 21,
        lmac_current: 22,
        ..Default::default()
    };
    backend.security.id = 51u64.to_le();
    a.revoke(&mut backend, |h| {
        assert_eq!(h, SecHandle::for_test(0, 51));
        Ok(())
    })
    .unwrap();
    assert_eq!(
        (backend.context, backend.lmac_current, backend.security.id),
        (0, 0, 0)
    );
    assert_eq!((backend.session, backend.next_id), (7, 100));
    a.revoke(&mut backend, |_| panic!("double revoke")).unwrap();
    assert!(a.handle.is_none());
    assert_eq!(b.handle.unwrap().slot(), 1);
}

fn profile(slot: u8) -> TxIndication {
    let lid = 0x66a275 + u32::from(slot);
    let crc = 0x551234 + u32::from(slot);
    let mut hop_map = [0; 25];
    hop_map[0] = 6;
    TxIndication {
        group_period_slots: 400,
        event_period_slots: 400,
        event_count: 1,
        sched_slot: 4,
        intra_event_gap_us: 125,
        peer_id: [slot + 1; 6],
        first_frame_type: slot,
        second_frame_type: slot,
        first_bw: 1,
        second_bw: 1,
        first_pilot: 3 - slot,
        second_pilot: 3 - slot,
        first_feedback: 26,
        second_feedback: 7,
        first_lid: lid,
        second_lid: lid,
        first_crc_init: crc,
        second_crc_init: crc,
        first_pdu_max: 48,
        second_pdu_max: 48,
        first_max_time_offset: 8,
        second_max_time_offset: 8,
        timeout_10ms: 100,
        hop_map_len: 10,
        hop_map,
        ..Default::default()
    }
}

fn connection<'a>(slot: u8, id: u64, anchor: i64, profile: &'a TxIndication) -> Connection<'a> {
    Connection {
        id,
        slot,
        anchor_sync_ns: anchor,
        indication: profile,
        overhead: Overhead {
            handoff_ns: 250_000,
            retune_settle_ns: 500_000,
            submit_guard_ns: 250_000,
            retire_ns: 250_000,
        },
    }
}

#[test]
fn security_start_defers_cmtc_and_selects_control_across_fifo_wrap() {
    use sle_controller::{
        clock::Schedule,
        link::{Link, Tx},
    };
    let mut p = profile(0);
    p.first_second = 1;
    let mut schedule = Schedule::default();
    assert_eq!(schedule.init(100_000_000, &p), 0);
    // As in the C ABI, initialize the zeroed owner in place.
    let mut link: Link = unsafe { core::mem::zeroed() };
    link.initialize(1, &schedule, p.first_crc_init);
    assert_eq!(link.set_reply_profile(&p, 1), 0);
    link.q_head = 1023;
    let cmtc = [1; 18];
    let other = [2; 12];
    let response = [7, 0, 0];
    for bytes in [&cmtc[..], &other[..]] {
        assert_eq!(link.push(0, bytes.as_ptr(), bytes.len() as u16), 0);
    }
    link.proc.crypto_window = 1;
    let mut tx = Tx::default();
    assert_eq!(link.event_prepare(0, 0, &mut tx), 0);
    assert_eq!(link.lmac_second_prepare(&mut tx, |_, _| false), 0);
    assert_eq!((tx.empty, link.q_len, link.arq.has_cur), (1, 2, 0));
    assert_eq!(link.push(3, response.as_ptr(), 3), 0);
    assert_eq!(link.event_prepare(0, 0, &mut tx), 0);
    assert_eq!(link.lmac_second_prepare(&mut tx, |_, _| false), 0);
    assert_eq!((tx.ptype, tx.data), (3, response.as_ptr()));
    assert_eq!(link.q_len, 2);
    assert_eq!(
        (link.q[0].data, link.q[1].data),
        (cmtc.as_ptr(), other.as_ptr())
    );
}

#[test]
fn access_gap_does_not_displace_active_events() {
    let (a, b) = (profile(0), profile(1));
    let mut calendar = Calendar::new();
    calendar.admit(connection(0, 1, FIRST, &a)).unwrap();
    assert_eq!(
        calendar.next_gap(0, 25_000_000, PERIOD).unwrap(),
        Some(Gap {
            start_ns: SWITCH + WINDOW + 250_000,
            end_ns: PERIOD,
        })
    );
    assert_eq!(
        calendar.can_admit(connection(1, 2, FIRST + WINDOW, &b)),
        Err(Refusal::Conflict)
    );
    assert_eq!(calendar.active_count(), 1);
    assert_eq!(calendar.next_ordinal(0), Some(0));

    calendar
        .admit(connection(1, 2, FIRST + PERIOD / 2, &b))
        .unwrap();
    let mut now = 0;
    for visit in 0..8 {
        let planned = calendar.next_event(now).unwrap().unwrap();
        assert_eq!(planned.context_slot, visit % 2);
        assert_eq!(planned.connection, 1 + u64::from(visit % 2));
        assert_eq!(planned.event.k, u32::from(visit / 2));
        calendar
            .commit(planned.context_slot, planned.event.k)
            .unwrap();
        now = planned.released_ns;
    }
    assert_eq!(calendar.next_gap(now, 25_000_000, 5 * PERIOD), Ok(None));
}

fn ssap_ready() -> Server {
    let mut server = Server::new(64).unwrap();
    let (mut sdu, mut reply) = ([0; 68], [0; 68]);
    for request in [
        |pdu: &mut [u8]| client::exchange_request(64, pdu),
        client::discover_properties,
    ] {
        let n = request(&mut sdu[4..]).unwrap();
        dtap::frame_mut(dtap::SSAP, n, &mut sdu).unwrap();
        server.receive(true, &sdu[..n + 4], &mut reply).unwrap();
    }
    server
}

fn pair(incarnation: u8) -> [Target; 2] {
    core::array::from_fn(|side| {
        let mut target = Target {
            key: [incarnation; 16],
            iv: [incarnation; 8],
            tx_secure: 1,
            rx_secure: 1,
            state: ENCRYPTED,
            ..Default::default()
        };
        target.cfg.t_first = side as u8;
        target.cfg.g_addr = if side == 0 { [incarnation; 6] } else { [8; 6] };
        target
    })
}

fn deliver(tx: &mut Target, rx: &mut Target, data: &[u8], out: &mut [u8]) -> usize {
    let mut wire = [0; 72];
    let sn = (tx.tx_next & 1) as u8;
    let tx_before = tx.tx_next;
    let rx_before = rx.rx_next;
    let frame = |data, duplicate| Frame {
        kind: 0,
        data,
        sn,
        duplicate,
    };
    let n = pair_target::transmit(tx, frame(data, false), &mut wire).unwrap();
    pair_target::submitted(tx, sn).unwrap();
    let peer = rx.cfg.g_addr;
    let result = pair_target::receive(rx, &peer, frame(&wire[..n], false), 0, out).unwrap();
    assert_eq!(result.length, data.len());
    assert_eq!(tx.tx_next, tx_before + 1);
    assert_eq!(rx.rx_next, rx_before + 1);
    assert!(
        pair_target::receive(rx, &peer, frame(&wire[..n], true), 0, &mut [])
            .unwrap()
            .duplicate
    );
    assert_eq!(rx.rx_next, rx_before + 1);
    result.length
}

fn exchange(pair: &mut [Target; 2], server: &mut Server, write: &[u8], notify: &[u8]) {
    let (mut sdu, mut response) = ([0; 68], [0; 68]);
    let mut received = [0; 68];
    let [client, terminal] = pair;
    let mut request = Write {
        fragment: 3,
        ..Default::default()
    };
    request.item.handle = 2;
    request.item.value_len = write.len() as u16;
    let size = request.encode(13, write, &mut sdu[4..]).unwrap();
    dtap::frame_mut(dtap::SSAP, size, &mut sdu).unwrap();
    assert!(
        server
            .receive(false, &sdu[..size + 4], &mut response)
            .is_err()
    );
    let n = deliver(client, terminal, &sdu[..size + 4], &mut received);
    let n = server.receive(true, &received[..n], &mut response).unwrap();
    let n = deliver(terminal, client, &response[..n], &mut received);
    assert_eq!(
        client::write_reply(dtap::payload(dtap::SSAP, &received[..n]).unwrap(), 2, write),
        Some(client::WriteReply::Echo)
    );
    let n = server.notify(true, notify, &mut response).unwrap();
    let n = deliver(terminal, client, &response[..n], &mut received);
    let pdu = dtap::payload(dtap::SSAP, &received[..n]).unwrap();
    assert_eq!(&pdu[..4], &[15, 3, 2, 0]);
    assert_eq!(&pdu[6..], notify);
}

#[test]
fn other_link_retains_schedule_and_ssap_state_across_slot_reuse() {
    let (a, b) = (profile(0), profile(1));
    let mut calendar = Calendar::new();
    calendar.admit(connection(0, 1, FIRST, &a)).unwrap();
    calendar
        .admit(connection(1, 2, FIRST + PERIOD / 2, &b))
        .unwrap();
    let [mut a_app, mut b_app] = [ssap_ready(), ssap_ready()];
    let [mut a_ccm, mut b_ccm] = [pair(1), pair(2)];
    exchange(&mut a_ccm, &mut a_app, b"write-A", b"notify-A");
    calendar.commit(0, 0).unwrap();
    exchange(&mut b_ccm, &mut b_app, b"write-B", b"notify-B");
    calendar.commit(1, 0).unwrap();
    assert_eq!(&a_app.value[..a_app.value_len], b"write-A");
    assert_eq!(&b_app.value[..b_app.value_len], b"write-B");

    assert_eq!(calendar.remove_connection(2), Some(1));
    assert_eq!(calendar.slot_connection(0), Some(1));
    assert_eq!(calendar.next_ordinal(0), Some(1));
    assert_eq!(calendar.next_event(0).unwrap().unwrap().context_slot, 0);
    exchange(
        &mut a_ccm,
        &mut a_app,
        b"write-A-continued",
        b"notify-A-continued",
    );
    calendar.commit(0, 1).unwrap();
    assert_eq!((a_app.writes, a_app.notifications), (2, 2));
    assert_eq!((b_app.writes, b_app.notifications), (1, 1));
    assert_eq!((a_ccm[0].tx_next, a_ccm[0].rx_next), (2, 4));
    assert_eq!((b_ccm[0].tx_next, b_ccm[0].rx_next), (1, 2));
    assert_eq!(
        calendar
            .next_gap(PERIOD + SWITCH + WINDOW + 250_000, 25_000_000, 2 * PERIOD)
            .unwrap()
            .unwrap()
            .end_ns,
        2 * PERIOD
    );

    calendar
        .admit(connection(1, 3, FIRST + 3 * PERIOD / 2, &b))
        .unwrap();
    let event = calendar.next_event(PERIOD).unwrap().unwrap();
    assert_eq!(
        (event.context_slot, event.connection, event.event.k),
        (1, 3, 0)
    );
    assert_eq!(calendar.next_ordinal(0), Some(2));
    b_app = ssap_ready();
    b_ccm = pair(3);
    assert_eq!(b_app.writes, 0);
    exchange(&mut b_ccm, &mut b_app, b"write-B-fresh", b"notify-B-fresh");
    assert_eq!((a_ccm[0].tx_next, a_ccm[0].rx_next), (2, 4));
    assert_eq!((b_ccm[0].tx_next, b_ccm[0].rx_next), (1, 2));
    assert_eq!(&a_app.value[..a_app.value_len], b"write-A-continued");
    assert_eq!(&b_app.value[..b_app.value_len], b"write-B-fresh");
}

#[test]
fn foreign_and_replayed_ccm_payloads_do_not_advance_receive_counter() {
    let [mut a_tx, _] = pair(1);
    let [_, mut b_rx] = pair(2);
    let [_, mut fresh_b_rx] = pair(3);
    let mut wire = [0; 16];
    let n = pair_target::transmit(
        &mut a_tx,
        Frame {
            kind: 0,
            data: b"write-A",
            sn: 0,
            duplicate: false,
        },
        &mut wire,
    )
    .unwrap();
    let receive = |r: &mut Target, wire: &[u8]| {
        let addr = r.cfg.g_addr;
        let mut plaintext = [0; 16];
        assert!(
            pair_target::receive(
                r,
                &addr,
                Frame {
                    kind: 0,
                    data: wire,
                    sn: 0,
                    duplicate: false,
                },
                0,
                &mut plaintext,
            )
            .is_err()
        );
        assert_eq!(r.rx_next, 0);
        assert_eq!(plaintext, [0; 16]);
    };
    receive(&mut b_rx, &wire[..n]);
    let [mut old_b_tx, _] = pair(2);
    let n = pair_target::transmit(
        &mut old_b_tx,
        Frame {
            kind: 0,
            data: b"write-B",
            sn: 0,
            duplicate: false,
        },
        &mut wire,
    )
    .unwrap();
    receive(&mut fresh_b_rx, &wire[..n]);
}
