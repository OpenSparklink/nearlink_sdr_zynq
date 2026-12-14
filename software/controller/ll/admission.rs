// SPDX-License-Identifier: AGPL-3.0-only

//! Standard fields, backend capability and event budget, in that order.
use super::clock::{BASE_SLOT_NS, SLOT_MASK, frame_air_ns, hop_map_used};
use super::profile::{TxIndication, sched_slot_us};

pub const OK: i32 = 0;
pub const STATE: i32 = 1;
pub const PHY: i32 = 2;
pub const SCHEDULE: i32 = 3;
pub const PDU: i32 = 4;
pub const BUDGET: i32 = 5;
pub const PIPELINE: i32 = 6;
pub const RANGE: i32 = 7;
pub const CONFLICT: i32 = 8;
pub const ORDER: i32 = 9;
pub const PILOT: i32 = 10;
pub const FEEDBACK: i32 = 11;
pub const GAP: i32 = 12;
#[repr(C)]
pub struct Capability {
    pub order_mask: u8,
    pub pdu_max: u16,
    pub min_gap_us: u16,
    pub max_gap_us: u16,
    pub tail_ns: u16,
}
const PL: Capability = Capability {
    order_mask: 3,
    pdu_max: 255,
    min_gap_us: 0,
    max_gap_us: 1024,
    tail_ns: 2000,
};
pub fn capabilities(backend: u32) -> Option<&'static Capability> {
    (backend == 1).then_some(&PL)
}
pub fn name(result: i32) -> &'static core::ffi::CStr {
    match result {
        OK => c"ok",
        STATE => c"local_state",
        PHY => c"unsupported_phy",
        SCHEDULE => c"unsupported_schedule",
        PDU => c"unsupported_pdu",
        BUDGET => c"event_budget",
        PIPELINE => c"pipeline_gap",
        RANGE => c"range",
        CONFLICT => c"configuration_conflict",
        ORDER => c"unsupported_order",
        PILOT => c"unsupported_pilot",
        FEEDBACK => c"unsupported_feedback",
        GAP => c"unsupported_gap",
        _ => c"unknown",
    }
}
pub fn reason(result: i32) -> i32 {
    match result {
        OK => 0,
        RANGE | CONFLICT => 3,
        PHY | SCHEDULE | PDU | BUDGET | PIPELINE | ORDER | PILOT | FEEDBACK | GAP => 2,
        _ => -1,
    }
}
pub fn standard(p: &TxIndication) -> i32 {
    if p.base_slot > SLOT_MASK
        || p.start_offset_us > 0xffffff
        || p.peer_id_type > 6
        || p.peer_id_type == 1
        || p.sleep_clock_accuracy > 7
        || p.first_second > 1
        || p.rsv0 != 0
        || p.rsv1 != 0
        || p.first_frame_type > 13
        || p.second_frame_type > 13
        || p.first_crc_type > 1
        || p.second_crc_type > 1
        || p.first_feedback > 34
        || p.second_feedback > 7
        || p.sched_slot > 4
        || p.first_lid > 0xffffff
        || p.second_lid > 0xffffff
        || p.first_bw > 2
        || p.second_bw > 2
        || p.first_pilot > 3
        || p.second_pilot > 3
        || p.first_pdu_max > 2047
        || p.second_pdu_max > 2047
        || p.first_max_time_offset > 511
        || p.second_max_time_offset > 511
        || !matches!(p.hop_map_len, 10 | 25)
    {
        return RANGE;
    }
    let event = (i64::from(p.first_max_time_offset) + i64::from(p.second_max_time_offset) + 2)
        * BASE_SLOT_NS;
    if p.event_period_slots != 0
        && event > i64::from(p.event_period_slots) * i64::from(sched_slot_us(p.sched_slot)) * 1000
    {
        return CONFLICT;
    }
    OK
}
pub fn capability(p: &TxIndication, backend: u32) -> i32 {
    let e = standard(p);
    if e != OK {
        return e;
    }
    let Some(c) = capabilities(backend) else {
        return RANGE;
    };
    if c.order_mask & (1 << p.first_second) == 0 {
        return ORDER;
    }
    let ft2 = p.first_frame_type == 1;
    if p.first_frame_type != p.second_frame_type
        || p.first_frame_type > 1
        || p.first_crc_type != 0
        || p.second_crc_type != 0
        || p.first_bw != p.second_bw
    {
        return PHY;
    }
    let rx_no_pilot = ft2 && p.first_second == 1 && p.first_pilot == 3 && p.second_pilot == 2;
    if !rx_no_pilot
        && (p.first_pilot != p.second_pilot
            || (if ft2 {
                !matches!(p.first_pilot, 0 | 2)
            } else {
                p.first_pilot != 3
            }))
    {
        return PILOT;
    }
    if p.first_feedback != 26 || p.second_feedback != 7 {
        return FEEDBACK;
    }
    if p.event_count != 1
        || p.sched_slot != 4
        || p.group_period_slots == 0
        || p.event_period_slots == 0
        || p.hop_map_len != 10
        || hop_map_used(&p.hop_map[..10], &mut [0; 76]) < 2
        || p.first_lid == 0
        || p.first_lid == 0xffffff
        || p.first_lid != p.second_lid
        || p.first_crc_init != p.second_crc_init
        || p.latency_groups != 0
        || p.timeout_10ms == 0
    {
        return SCHEDULE;
    }
    if p.first_pdu_max == 0
        || p.second_pdu_max == 0
        || p.first_pdu_max > c.pdu_max
        || p.second_pdu_max > c.pdu_max
    {
        return PDU;
    }
    if p.intra_event_gap_us > c.max_gap_us || (ft2 && p.intra_event_gap_us != 125) {
        return GAP;
    }
    OK
}
/// Frame type 1 keeps a 10 us preamble at every GFSK symbol rate.
pub fn air_ns(len: u32, empty: bool, bandwidth: u8) -> i64 {
    let pre = super::clock::PREAMBLE_NS;
    pre + ((frame_air_ns(len, empty) - pre) >> bandwidth)
}

/// FT2 QPSK, MCS6 and CRC24; the control group always uses 16:1 pilots.
/// The length includes an optional four-octet MIC. A physical empty frame ends
/// immediately after its second 16-symbol control group.
pub fn ft2_symbols(wire_octets: u32, bandwidth: u8, pilot4: bool) -> i64 {
    let prefix = 65 + (10u64 << bandwidth);
    if wire_octets == 0 {
        return prefix as i64;
    }
    let b = u64::from(wire_octets) * 8 + 24;
    let n1024 = b.saturating_sub(1440).div_ceil(768);
    let remaining = b - n1024 * 768;
    let table = [
        (0, 0, 0),
        (0, 0, 1),
        (0, 0, 2),
        (0, 1, 1),
        (0, 1, 2),
        (0, 2, 1),
        (0, 2, 2),
        (1, 1, 1),
        (1, 1, 2),
        (1, 2, 1),
        (1, 2, 2),
        (2, 1, 1),
        (2, 1, 2),
        (2, 2, 1),
        (2, 2, 2),
    ];
    let (n512, n256, n128) = table[((remaining - 1) / 96) as usize];
    let n64 = (remaining - n512 * 382 - n256 * 189 - n128 * 90).div_ceil(45);
    let coded = n1024 * 1024 + n512 * 512 + n256 * 256 + n128 * 128 + n64 * 64;
    (prefix + coded / 2 + coded / if pilot4 { 8 } else { 32 }) as i64
}
pub(super) fn ft2_tx_us(wire: u16) -> u16 {
    ((connection_air_ns(wire.into(), false, 2, 1, false) + 999) / 1000).clamp(346, 65535) as u16
}

pub fn connection_air_ns(
    len: u32,
    empty: bool,
    bandwidth: u8,
    frame_type: u8,
    pilot4: bool,
) -> i64 {
    if frame_type == 1 {
        ft2_symbols(if empty { 0 } else { len }, bandwidth, pilot4) * (1000 >> bandwidth)
    } else {
        air_ns(len, empty, bandwidth)
    }
}

fn align_slot(n: i64, slot: i64) -> i64 {
    (n / slot + i64::from(n % slot != 0)) * slot
}
fn frame_budget(
    p: &TxIndication,
    first: u32,
    first_empty: i32,
    second: u32,
    second_empty: i32,
) -> Result<(i64, i64), i32> {
    if first > u32::from(p.first_pdu_max)
        || second > u32::from(p.second_pdu_max)
        || (first_empty != 0 && first != 0)
        || (second_empty != 0 && second != 0)
        || !matches!(first_empty, 0 | 1)
        || !matches!(second_empty, 0 | 1)
    {
        return Err(PDU);
    }
    if (first_empty == 0 && first == 0) || (second_empty == 0 && second == 0) {
        return Err(PDU);
    }
    let slot = i64::from(sched_slot_us(p.sched_slot)) * 1000;
    let fmax = (i64::from(p.first_max_time_offset) + 1) * BASE_SLOT_NS;
    let smax = (i64::from(p.second_max_time_offset) + 1) * BASE_SLOT_NS;
    if fmax + smax > i64::from(p.group_period_slots) * slot {
        return Err(BUDGET);
    }
    let f = connection_air_ns(
        first,
        first_empty != 0,
        p.first_bw,
        p.first_frame_type,
        p.first_pilot == 0,
    );
    let s = connection_air_ns(
        second,
        second_empty != 0,
        p.second_bw,
        p.second_frame_type,
        p.second_pilot == 0,
    );
    let minimum = f + i64::from(p.intra_event_gap_us) * 1000;
    let off = if p.first_frame_type == 1 {
        minimum
    } else {
        align_slot(minimum, slot)
    };
    let tail = off + s + i64::from(PL.tail_ns);
    let second_span = align_slot(s + i64::from(p.inter_event_gap_us) * 1000, slot);
    if off > fmax
        || second_span > smax
        || tail > fmax + smax
        || tail > i64::from(p.event_period_slots) * slot
        || tail + i64::from(p.inter_event_gap_us) * 1000 > i64::from(p.group_period_slots) * slot
    {
        return Err(BUDGET);
    }
    Ok((off, tail))
}
pub fn admit(p: &TxIndication, backend: u32) -> i32 {
    let e = capability(p, backend);
    if e != OK {
        return e;
    }
    frame_budget(p, p.first_pdu_max.into(), 0, p.second_pdu_max.into(), 0)
        .map_or_else(|e| e, |_| OK)
}
pub fn budget(
    p: &TxIndication,
    backend: u32,
    first: u32,
    first_empty: i32,
    second: u32,
    second_empty: i32,
) -> Result<(i64, i64), i32> {
    let e = admit(p, backend);
    if e != OK {
        return Err(e);
    }
    frame_budget(p, first, first_empty, second, second_empty)
}

/// Only an already bound T link can request the larger second-direction
/// envelope. Never use it for access, RX, control, or factory profiles.
pub(super) fn extended_budget(
    p: &TxIndication,
    backend: u32,
    first: u32,
    first_empty: i32,
    second: u32,
    second_empty: i32,
) -> Result<(i64, i64), i32> {
    if p.first_second != 1
        || p.first_frame_type != 1
        || p.first_bw != 2
        || p.second_pilot != 2
        || !(256..=1524).contains(&p.second_pdu_max)
    {
        return Err(PHY);
    }
    let mut short = *p;
    short.second_pdu_max = PL.pdu_max;
    let rc = capability(&short, backend);
    if rc != OK {
        return Err(rc);
    }
    frame_budget(p, first, first_empty, second, second_empty)
}
