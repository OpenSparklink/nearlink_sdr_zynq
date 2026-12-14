// SPDX-License-Identifier: AGPL-3.0-only

//! Exercise the 1M access exchange with a symmetric PHY selection for the first A2 event.
use sle_controller::{
    access::{ResponseInfo, response_build},
    access_policy::{self, Peer, Profile, Status},
    admission,
    clock::AccessPlan,
    frame::FoundFrame,
    profile::TxIndication,
};

fn observed(packet: u8, payload: &[u8]) -> FoundFrame {
    let mut f = FoundFrame {
        channel_mhz: 2426,
        ..Default::default()
    };
    let a = &mut f.frame;
    a.broadcast_type = 1;
    a.packet_type = packet;
    a.seed = 22;
    a.length = payload.len() as u16;
    a.payload_len = a.length;
    a.has_crc24 = 1;
    a.crc24_ok = 1;
    a.crc12_ok = 1;
    a.payload[..payload.len()].copy_from_slice(payload);
    f
}

#[test]
fn compact_request_checks_the_target_in_the_tx_indication() {
    let terminal = [0xc2, 0x53, 0x4c, 0x45, 0, 0x20];
    let request = [
        0x11, 0x00, 0x00, 0x00, 0x00, 0x19, 0xea, 0x3f, 0x01, 0x3c, 0x28, 0x52, 0x26, 0x00, 0x59,
        0x35, 0x00, 0x64, 0x00, 0x64, 0x00, 0x7d, 0x00, 0x00, 0x00, 0x01, 0xc2, 0x53, 0x4c, 0x45,
        0x00, 0x20, 0x08, 0x00, 0x00, 0x20, 0xb7, 0x2c, 0x9f, 0xb7, 0x2c, 0x9f, 0x00, 0xff, 0xff,
        0x3f, 0x19, 0x32, 0x37, 0xa7, 0x00, 0x88, 0x37, 0xa7, 0x00, 0x88, 0x00, 0x00, 0xfc, 0x01,
        0xfe, 0xff, 0xbf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x3f, 0x03, 0x06, 0xff, 0xcd, 0x81,
        0x6a, 0x43, 0x18,
    ];
    let frame = observed(4, &request);
    let (parsed, error) = access_policy::request_validate(&terminal, &frame);
    assert!(error.is_none());
    assert_eq!(
        access_policy::request_validate(&[0; 6], &frame).1,
        Some(c"tx_indication_identity")
    );
    let parsed = parsed.unwrap();
    let (start, len) = parsed.find(1).unwrap();
    let mut indication = TxIndication::default();
    assert_eq!(indication.parse(&parsed.data[start..start + len]), 0);
    assert_eq!(admission::admit(&indication, 1), admission::CONFLICT);
    let local = access_policy::compact_terminal_profile(&indication).unwrap();
    assert_eq!((indication.first_second, local.first_second), (0, 1));
    assert_eq!(local.group_period_slots, indication.group_period_slots);
    assert_eq!(local.first_lid, indication.first_lid);
    assert_eq!(local.first_pdu_max, 255);
    assert_eq!(admission::admit(&local, 1), admission::OK);

    indication.group_period_slots = 200;
    indication.event_period_slots = 200;
    indication.first_max_time_offset = 200;
    indication.second_max_time_offset = 200;
    let longer = access_policy::compact_terminal_profile(&indication).unwrap();
    assert_eq!(longer.event_period_slots, 200);
    assert_eq!(admission::admit(&longer, 1), admission::OK);

    indication.group_period_slots = 400;
    indication.event_period_slots = 400;
    indication.first_max_time_offset = 400;
    indication.second_max_time_offset = 144;
    let longer = access_policy::compact_terminal_profile(&indication).unwrap();
    assert_eq!(longer.event_period_slots, 400);
    assert!(longer.second_max_time_offset <= 144);
    assert_eq!(admission::admit(&longer, 1), admission::OK);
    indication.second_max_time_offset = 143;
    assert!(access_policy::compact_terminal_profile(&indication).is_none());
}

#[test]
fn access_binds_both_directions_rate_and_address() {
    let g = [0xc2, 0x53, 0x4c, 0x45, 0, 0x10];
    let t = [0xc2, 0x53, 0x4c, 0x45, 0, 0x22];
    for (gateway, terminal) in [(g, t), (t, g)] {
        for bw in 0..=2 {
            let mut p = Peer::new(gateway, terminal, 0x66a275, 0x004c6e, 100)
                .ok()
                .unwrap();
            assert!(p.standard_profile(125) == Status::Ok);
            p.txi.first_bw = bw;
            p.txi.second_bw = bw;
            p.txi.start_offset_us = 120_000;
            let profile = Profile {
                indication: p.txi,
                backend: 1,
                g_to_t_max: 115,
                t_to_g_max: 115,
                response_delay_us: 10_000,
            };
            let (p, bytes) = p.profile_build(&profile).ok().unwrap();
            let request = observed(4, &bytes);
            let (parsed, error) = access_policy::request_validate(&terminal, &request);
            assert!(error.is_none());
            assert!(
                access_policy::request_validate(&gateway, &request)
                    .1
                    .is_some()
            );
            let parsed = parsed.unwrap();
            let (start, n) = parsed.find(1).unwrap();
            let mut tx = TxIndication::default();
            assert_eq!(tx.parse(&parsed.data[start..start + n]), 0);
            assert_eq!((tx.first_bw, tx.second_bw), (bw, bw));
            assert_eq!(admission::admit(&tx, 1), admission::OK);
            tx.second_bw = (bw + 1) % 3;
            assert_eq!(admission::admit(&tx, 1), admission::PHY);
            let plan = AccessPlan {
                aux_channel: 22,
                aux_mhz: 2426,
                ..Default::default()
            };
            let mut rsp = ResponseInfo {
                count: 1,
                ..Default::default()
            };
            rsp.unit[0].peer_id = gateway;
            rsp.unit[0].repeat = 1;
            rsp.unit[0].has_capability = 1;
            for advertised in 0..=2 {
                rsp.unit[0].capability = access_policy::rate_capability(true, advertised);
                let mut wire = [0; 64];
                let n = response_build(&terminal, &rsp, &mut wire);
                let f = observed(5, &wire[..n]);
                // The unchanged 1M baseline response advertises every bandwidth.
                assert_eq!(
                    access_policy::response(&p, &plan, &f, true) == Status::Ok,
                    advertised == bw || advertised == 0
                );
            }
            rsp.unit[0].peer_id = terminal;
            let mut wire = [0; 64];
            let n = response_build(&terminal, &rsp, &mut wire);
            assert!(
                access_policy::response(&p, &plan, &observed(5, &wire[..n]), true)
                    == Status::Identity
            );
        }
    }
}

#[test]
fn ft2_negotiate_mcs6_pilot16_and_budget_the_wire_length() {
    use sle_controller::access::RequestInfo;
    use sle_controller::clock::{Schedule, connection_sync32};

    let (g, t) = ([1; 6], [2; 6]);
    let mut peer = Peer::new(g, t, 0x27415d, 0x1256ba, 23).ok().unwrap();
    assert!(peer.standard_profile(125) == Status::Ok);
    let mut tx = peer.txi;
    tx.first_frame_type = 1;
    tx.second_frame_type = 1;
    tx.first_bw = 1;
    tx.second_bw = 1;
    tx.first_pilot = 2;
    tx.second_pilot = 2;
    tx.start_offset_us = 120000;
    let cfg = Profile {
        indication: tx,
        backend: 1,
        g_to_t_max: 255,
        t_to_g_max: 255,
        response_delay_us: 10_000,
    };
    let (p, request) = peer.profile_build(&cfg).ok().unwrap();
    let (body, why) = access_policy::request_validate(&t, &observed(4, &request));
    assert!(why.is_none());
    let body = body.unwrap();
    let (start, n) = body.find(1).unwrap();
    assert_eq!(tx.parse(&body.data[start..start + n]), 0);
    assert_eq!(
        (
            tx.first_frame_type,
            tx.second_frame_type,
            tx.first_bw,
            tx.second_bw,
            tx.first_pilot,
            tx.second_pilot
        ),
        (1, 1, 1, 1, 2, 2)
    );
    assert_eq!(connection_sync32(tx.first_lid, 1), 0x16fadbe2);
    let mut schedule = Schedule::default();
    assert_eq!(schedule.init(1000000, &tx), 0);
    assert_eq!(schedule.sync32, 0x16fadbe2);
    assert_eq!(schedule.event(0).white_seed, 0x57);
    for (octets, duration) in [(0, 42500), (13, 93500), (255, 790500)] {
        assert_eq!(
            admission::connection_air_ns(octets, octets == 0, 1, 1, false),
            duration
        );
        assert_eq!(
            schedule.second_offset(octets, octets == 0),
            duration + 125000
        );
        assert_eq!(
            admission::budget(&tx, 1, octets, i32::from(octets == 0), 0, 1)
                .unwrap()
                .0,
            duration + 125000
        );
    }
    let mut response = ResponseInfo {
        count: 1,
        ..Default::default()
    };
    response.unit[0].peer_id = g;
    response.unit[0].repeat = 1;
    response.unit[0].has_capability = 1;
    let mut full = RequestInfo::default();
    assert_eq!(full.parse(&access_policy::rate_capability(true, 0)), 0);
    for field in 0..5 {
        let mut cap = full;
        match field {
            1 => cap.frame_struct &= !2,
            2 => cap.bandwidth &= !2,
            3 => cap.mcs &= !(1 << 6),
            4 => cap.pilot &= !4,
            _ => {}
        }
        cap.build(&mut response.unit[0].capability);
        let mut buf = [0; 64];
        let n = response_build(&t, &response, &mut buf);
        let plan = AccessPlan {
            aux_channel: 22,
            aux_mhz: 2426,
            ..Default::default()
        };
        assert_eq!(
            access_policy::response(&p, &plan, &observed(5, &buf[..n]), true) == Status::Ok,
            field == 0
        );
    }
}

#[test]
fn ft2_rate_and_pilots_survive_access_and_set_event_duration() {
    use sle_controller::clock::Schedule;
    let mut peer = Peer::new([1; 6], [2; 6], 0x27415d, 0x1256ba, 23)
        .ok()
        .unwrap();
    assert!(peer.standard_profile(125) == Status::Ok);
    for bw in 0..=2 {
        for pilot in [0, 2] {
            let mut tx = peer.txi;
            tx.first_frame_type = 1;
            tx.second_frame_type = 1;
            tx.first_bw = bw;
            tx.second_bw = bw;
            tx.first_pilot = pilot;
            tx.second_pilot = pilot;
            tx.start_offset_us = 120000;
            let cfg = Profile {
                indication: tx,
                backend: 1,
                g_to_t_max: 255,
                t_to_g_max: 255,
                response_delay_us: 10000,
            };
            let (p, wire) = peer.profile_build(&cfg).ok().unwrap();
            let (body, why) = access_policy::request_validate(&[2; 6], &observed(4, &wire));
            assert!(why.is_none());
            let body = body.unwrap();
            let (start, n) = body.find(1).unwrap();
            let mut decoded = TxIndication::default();
            assert_eq!(decoded.parse(&body.data[start..start + n]), 0);
            assert_eq!(
                (
                    decoded.first_bw,
                    decoded.second_bw,
                    decoded.first_pilot,
                    decoded.second_pilot
                ),
                (bw, bw, pilot, pilot)
            );
            let mut schedule = Schedule::default();
            assert_eq!(schedule.init(1000000, &p.txi), 0);
            // 255-byte MCS6 body has 2,816 coded bits, hence 1,408 QPSK symbols.
            let rate = 1i64 << bw;
            let symbols = 10 * rate + 32 + 32 + 2 + 1408 + 1407 / if pilot == 0 { 4 } else { 16 };
            assert_eq!(
                schedule.second_offset(255, false),
                symbols * 1000 / rate + 125000
            );
        }
    }
}
