// SPDX-License-Identifier: AGPL-3.0-only

//! G/T access identity, timing and finite supported profile policy.
use super::{
    access::{self, Broadcast, RequestInfo, ResourceWord, ResponseInfo},
    admission,
    clock::{self, AccessInput, AccessPlan},
    frame::{FoundFrame, Frame},
    profile::{AccessResource, TxIndication, sched_slot_us},
};
use core::ffi::CStr;
pub const FS: u32 = 4_000_000;
pub const REPLY_TOL: i64 = 160;
pub const ACCESS_REQUEST_MAX: u8 = 84;
const REQUEST_CAP: [u8; 6] = [0xff, 0xcd, 0x81, 0x6a, 0x43, 0x18];
const RESPONSE_CAP: [u8; 6] = [0xff, 0xcc, 0x81, 0x6a, 0x43, 0x18];
/// Narrow the bandwidth capability on an explicit high-rate access exchange.
pub fn rate_capability(response: bool, bandwidth: u8) -> [u8; 6] {
    let mut bytes = if response { RESPONSE_CAP } else { REQUEST_CAP };
    if matches!(bandwidth, 1 | 2) {
        let mut info = RequestInfo::default();
        info.parse(&bytes);
        info.bandwidth = 1 << bandwidth;
        info.build(&mut bytes);
    }
    bytes
}
pub fn connection_capability(response: bool, bandwidth: u8, frame_type: u8, pilot: u8) -> [u8; 6] {
    let mut bytes = rate_capability(response, bandwidth);
    if frame_type == 1 {
        let mut info = RequestInfo::default();
        info.parse(&bytes);
        info.bandwidth = 1 << bandwidth;
        info.frame_struct = 1 << 1;
        info.mcs = 1 << 6;
        info.pilot = 1 << pilot;
        info.build(&mut bytes);
    }
    bytes
}
pub fn connection_response(
    peer: [u8; 6],
    bandwidth: u8,
    frame_type: u8,
    pilot: u8,
    reason: u8,
) -> access::ResponseInfo {
    let mut response = access::ResponseInfo {
        count: 1,
        ..Default::default()
    };
    let unit = &mut response.unit[0];
    unit.peer_id = peer;
    unit.rsp_type = reason;
    if reason == 0 {
        unit.repeat = 1;
        unit.has_capability = 1;
        unit.capability = connection_capability(true, bandwidth, frame_type, pilot);
    }
    response
}

fn accepts_rate(cap: &[u8], response: bool, bandwidth: u8, frame_type: u8, pilot: u8) -> bool {
    if frame_type == 1 {
        let mut f = RequestInfo::default();
        return bandwidth <= 2
            && f.parse(cap) == access::OK
            && f.present == 0xff
            && f.pad == 0
            && f.gt == u8::from(!response)
            && f.frame_struct & 2 != 0
            && f.bandwidth & (1 << bandwidth) != 0
            && f.mcs & (1 << 6) != 0
            && matches!(pilot, 0 | 2)
            && f.pilot & (1 << pilot) != 0
            && f.sched_slot & 0x10 != 0
            && f.crc & 1 != 0;
    }
    let expected = if response { RESPONSE_CAP } else { REQUEST_CAP };
    if bandwidth == 0 {
        return cap == expected;
    }
    let mut fields = RequestInfo::default();
    if bandwidth > 2 || fields.parse(cap) != access::OK || fields.bandwidth & (1 << bandwidth) == 0
    {
        return false;
    }
    // The peer may advertise a superset of the requested bandwidth.
    fields.bandwidth = 7;
    let mut wire = [0; 6];
    fields.build(&mut wire) == expected.len() && wire == expected
}
#[repr(i32)]
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Ok = 0,
    Ignore = 1,
    BadFrame = 2,
    Identity = 3,
    Rejected = 4,
    Late = 5,
    Range = 6,
}
#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct Peer {
    pub local: [u8; 6],
    pub server: [u8; 6],
    pub txi: TxIndication,
    pub req: RequestInfo,
}
#[repr(C)]
pub struct Profile {
    pub indication: TxIndication,
    pub backend: u32,
    pub g_to_t_max: u16,
    pub t_to_g_max: u16,
    pub response_delay_us: u32,
}
pub fn frame_ok(f: &Frame) -> bool {
    f.crc12_ok != 0
        && (f.has_crc24 == 0 || f.crc24_ok != 0)
        && f.length == f.payload_len
        && usize::from(f.payload_len) <= f.payload.len()
}
impl Peer {
    pub fn new(
        local: [u8; 6],
        server: [u8; 6],
        lid: u32,
        crc: u32,
        slot: u32,
    ) -> Result<Self, Status> {
        if lid == 0 || lid >= 0xffffff || slot > clock::SLOT_MASK || local == server {
            return Err(Status::Range);
        }
        let mut p = Self {
            local,
            server,
            txi: TxIndication {
                base_slot: slot,
                start_offset_us: 9534,
                group_period_slots: 100,
                event_period_slots: 100,
                intra_event_gap_us: 125,
                event_count: 1,
                peer_id: server,
                sleep_clock_accuracy: 1,
                sched_slot: 4,
                first_lid: lid,
                second_lid: lid,
                first_pdu_max: 2047,
                second_pdu_max: 2047,
                first_max_time_offset: 100,
                second_max_time_offset: 100,
                first_crc_init: crc,
                second_crc_init: crc,
                timeout_10ms: 508,
                hop_map_len: 10,
                ..TxIndication::default()
            },
            req: RequestInfo::default(),
        };
        p.txi.hop_map[..10]
            .copy_from_slice(&[0xfe, 0xff, 0xbf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x3f]);
        p.req.parse(&REQUEST_CAP);
        Ok(p)
    }
    pub fn standard_profile(&mut self, gap: u16) -> Status {
        let t = &mut self.txi;
        let slot = i64::from(sched_slot_us(t.sched_slot)) * 1000;
        if slot != 125000 {
            return Status::Range;
        }
        t.first_second = 1;
        t.first_pilot = 3;
        t.second_pilot = 3;
        t.first_feedback = 26;
        t.second_feedback = 7;
        t.first_pdu_max = 115;
        t.second_pdu_max = 115;
        t.intra_event_gap_us = gap;
        let Some((f, s)) = directional_offsets(t) else {
            return Status::Range;
        };
        if u32::from(f) + u32::from(s) + 2 > u32::from(t.event_period_slots) {
            return Status::Range;
        }
        t.first_max_time_offset = f;
        t.second_max_time_offset = s;
        Status::Ok
    }
    pub fn profile_build(&self, c: &Profile) -> Result<(Self, [u8; 84]), Status> {
        let mut candidate = *self;
        candidate.txi = c.indication;
        let t = &mut candidate.txi;
        if t.peer_id_type != 0 || t.peer_id != self.server || t.first_bw > 2 || t.second_bw > 2 {
            return Err(Status::Range);
        }
        t.first_pdu_max = if t.first_second != 0 {
            c.g_to_t_max
        } else {
            c.t_to_g_max
        };
        t.second_pdu_max = if t.first_second != 0 {
            c.t_to_g_max
        } else {
            c.g_to_t_max
        };
        let slot = i64::from(sched_slot_us(t.sched_slot)) * 1000;
        if slot != clock::BASE_SLOT_NS {
            return Err(Status::Range);
        }
        (t.first_max_time_offset, t.second_max_time_offset) =
            directional_offsets(t).ok_or(Status::Range)?;
        if admission::admit(t, c.backend) != admission::OK
            || !first_ready(t, c.backend, c.response_delay_us.into(), true)
        {
            return Err(Status::Range);
        }
        candidate.req.parse(&connection_capability(
            false,
            t.first_bw,
            t.first_frame_type,
            t.first_pilot,
        ));
        let mut wire = [0; 84];
        if access::request_build(
            &candidate.local,
            &candidate.server,
            t,
            &candidate.req,
            &mut wire,
        ) != 84
        {
            return Err(Status::Range);
        }
        Ok((candidate, wire))
    }
}
fn max_offset(
    pdu: u16,
    gap: u16,
    slot: i64,
    frame_type: u8,
    bandwidth: u8,
    pilot: u8,
) -> Option<u16> {
    let span = admission::connection_air_ns(
        pdu.into(),
        false,
        if frame_type == 1 { bandwidth } else { 0 },
        frame_type,
        pilot == 0,
    ) + i64::from(gap) * 1000;
    let slots = (span + slot - 1) / slot;
    if (1..=512).contains(&slots) {
        Some((slots - 1) as u16)
    } else {
        None
    }
}

// The PDU limits are wire octets, including any MIC.
pub(crate) fn directional_offsets(p: &TxIndication) -> Option<(u16, u16)> {
    let slot = clock::BASE_SLOT_NS;
    Some((
        max_offset(
            p.first_pdu_max,
            p.intra_event_gap_us,
            slot,
            p.first_frame_type,
            p.first_bw,
            p.first_pilot,
        )?,
        max_offset(
            p.second_pdu_max,
            p.inter_event_gap_us,
            slot,
            p.second_frame_type,
            p.second_bw,
            p.second_pilot,
        )?,
    ))
}
pub fn first_budget(backend: u32, before: bool) -> u32 {
    match backend {
        1 => 23000 + if before { 1040 } else { 0 },
        _ => u32::MAX,
    }
}
pub fn first_ready(p: &TxIndication, backend: u32, elapsed: i64, before: bool) -> bool {
    elapsed >= 0
        && elapsed <= i64::from(p.start_offset_us)
        && i64::from(p.start_offset_us) - elapsed >= i64::from(first_budget(backend, before))
}
fn primary_resource(p: &Peer, f: &FoundFrame) -> Result<ResourceWord, Status> {
    let a = &f.frame;
    if a.kind != 0
        || f.channel_mhz != 2424
        || a.seed != 77
        || a.packet_type != 0
        || !matches!(a.broadcast_type, 1 | 3)
    {
        return Err(Status::Ignore);
    }
    if !frame_ok(a) || a.has_crc24 == 0 || a.reserved != 0 {
        return Err(Status::BadFrame);
    }
    let mut b = Broadcast::default();
    if b.parse(&a.payload[..usize::from(a.payload_len)]) != access::OK
        || b.present != 9
        || b.local_id_type != 0
        || b.rsv0 != 0
        || b.rsv1 != 0
    {
        return Err(Status::BadFrame);
    }
    if b.local_id != p.server {
        return Err(Status::Identity);
    }
    let rw = ResourceWord::decode(b.resource_word);
    if rw.channel >= 76
        || rw.frame_type != 0
        || rw.bandwidth != 0
        || rw.pilot != 0
        || rw.offset == 0
    {
        return Err(Status::Range);
    }
    Ok(rw)
}
pub fn primary_standard(p: &Peer, f: &FoundFrame) -> Result<AccessPlan, Status> {
    if f.sample_index > (i64::MAX / 1000) as u64 {
        return Err(Status::Range);
    }
    let rw = primary_resource(p, f)?;
    Ok(AccessPlan {
        aux_channel: rw.channel,
        aux_mhz: clock::phys_to_mhz(rw.channel.into()),
        aux_sync_ns: clock::samples_to_ns(f.sample_index as i64, FS)
            + i64::from(rw.offset_us()) * 1000,
        ..AccessPlan::default()
    })
}
pub fn response(p: &Peer, plan: &AccessPlan, f: &FoundFrame, standard: bool) -> Status {
    let a = &f.frame;
    if standard && !matches!(a.broadcast_type, 1 | 3) {
        return Status::Ignore;
    }
    if f.sample_index > (i64::MAX / 1000) as u64 {
        return Status::Range;
    }
    if a.kind != 0
        || a.packet_type != 5
        || (!standard && a.broadcast_type != 3)
        || f.channel_mhz != plan.aux_mhz
        || a.seed != plan.aux_channel
    {
        return Status::Ignore;
    }
    if !frame_ok(a) || a.has_crc24 == 0 || a.reserved != 0 {
        return Status::BadFrame;
    }
    if (f.sample_index as i64 - clock::ns_to_samples(plan.rsp_sync_ns, FS)).abs() > REPLY_TOL {
        return Status::Late;
    }
    let mut b = Broadcast::default();
    if b.parse(&a.payload[..usize::from(a.payload_len)]) != access::OK
        || b.present != 0x11
        || b.local_id_type != 0
        || b.rsv0 != 0
        || b.rsv1 != 0
    {
        return Status::BadFrame;
    }
    if b.local_id != p.server {
        return Status::Identity;
    }
    let Some((start, len)) = b.find(4) else {
        return Status::BadFrame;
    };
    let mut rsp = ResponseInfo::default();
    if b.n_tlv != 1 || rsp.parse(&b.data[start..start + len]) != access::OK || rsp.rsv != 0 {
        return Status::BadFrame;
    }
    for u in &rsp.unit[..usize::from(rsp.count)] {
        if u.peer_id != p.local || u.peer_id_type != 0 {
            continue;
        }
        if u.rsp_type != 0 {
            return Status::Rejected;
        }
        if rsp.count != 1
            || u.repeat != 1
            || u.has_capability == 0
            || !accepts_rate(
                &u.capability,
                true,
                p.txi.first_bw,
                p.txi.first_frame_type,
                p.txi.first_pilot,
            )
        {
            return Status::BadFrame;
        }
        return Status::Ok;
    }
    Status::Identity
}
fn aux_resources(
    p: &Peer,
    event: &AccessPlan,
    f: &FoundFrame,
    now: i64,
) -> Result<([AccessResource; 32], usize), &'static CStr> {
    if !(0..=i64::MAX / 1000).contains(&now) || f.sample_index > (i64::MAX / 1000) as u64 {
        return Err(c"aux_range");
    }
    let a = &f.frame;
    if a.kind != 0 || a.packet_type != 1 || !matches!(a.broadcast_type, 1 | 3) {
        return Err(c"aux_frame_type");
    }
    if f.channel_mhz != event.aux_mhz || a.seed != event.aux_channel {
        return Err(c"aux_channel");
    }
    if !frame_ok(a) || a.has_crc24 == 0 || a.reserved != 0 {
        return Err(c"aux_integrity");
    }
    let measured = clock::samples_to_ns(f.sample_index as i64, FS);
    if (measured - event.aux_sync_ns).abs() > 125000 || now < f.sample_index as i64 {
        return Err(c"aux_event_time");
    }
    let mut b = Broadcast::default();
    if b.parse(&a.payload[..usize::from(a.payload_len)]) != access::OK
        || b.present != 17
        || b.local_id_type != 0
        || b.rsv0 != 0
        || b.rsv1 != 0
    {
        return Err(c"aux_structure");
    }
    if b.local_id != p.server {
        return Err(c"aux_identity");
    }
    if b.tlv[..usize::from(b.n_tlv)]
        .iter()
        .filter(|t| t.kind == 0)
        .count()
        != 1
    {
        return Err(c"aux_config_count");
    }
    let Some((start, len)) = b.find(0) else {
        return Err(c"aux_config_parse");
    };
    let mut units = [AccessResource::default(); 32];
    let count = access::resource_parse(&b.data[start..start + len], &mut units)
        .map_err(|_| c"aux_config_parse")?;
    if count == 0 {
        return Err(c"aux_config_parse");
    }
    Ok((units, count))
}
pub fn auxiliary(
    p: &Peer,
    event: &AccessPlan,
    f: &FoundFrame,
    now: i64,
    lead: i64,
) -> Result<(AccessPlan, Option<&'static CStr>), &'static CStr> {
    if lead < 0 || lead > i64::from(FS) {
        return Err(c"aux_range");
    }
    let (units, count) = aux_resources(p, event, f, now)?;
    if count != 1 {
        return Err(c"aux_selection_count");
    }
    let u = &units[0];
    if u.count != 1 {
        return Err(c"aux_window_count");
    }
    if !matches!(u.req_type, 1 | 2) {
        return Err(c"aux_request_type");
    }
    if !matches!(u.carry_info, 0 | 3) {
        return Err(c"aux_carry_info");
    }
    if u.gt != 0 {
        return Err(c"aux_role");
    }
    if u.id_present != 0 && (u.peer_id_type != 0 || u.peer_id != p.local) {
        return Err(c"aux_peer_identity");
    }
    if u.req_max_len < 84 {
        return Err(c"aux_request_length");
    }
    if i64::from(u.req_offset_us) * 1000
        < clock::frame_air_ns(f.frame.payload_len.into(), false) + 300000
    {
        return Err(c"aux_request_guard");
    }
    if i64::from(u.req_offset_us) + i64::from(p.txi.start_offset_us) - i64::from(u.rsp_offset_us)
        < 10000
    {
        return Err(c"aux_connection_budget");
    }
    let rw = ResourceWord {
        channel: event.aux_channel,
        offset: 1,
        ..ResourceWord::default()
    };
    let input = AccessInput {
        have_aux: 1,
        aux_sync_ns: clock::samples_to_ns(f.sample_index as i64, FS),
        resource_word: rw.encode().map_err(|_| c"aux_range")?,
        now_ns: clock::samples_to_ns(now, FS),
        tx_lead_ns: clock::samples_to_ns(lead, FS),
        request_len: 84,
        ..AccessInput::default()
    };
    let plan = clock::access_plan(&input, u);
    let why = match plan.status {
        0 => None,
        1 => Some(c"aux_request_late"),
        3 => Some(c"aux_window_length"),
        _ => Some(c"aux_config_timing"),
    };
    Ok((plan, why))
}
pub fn request_on_time(aux: i64, req: i64) -> bool {
    aux >= 0 && req >= aux && (req - aux - 5000 * 4).abs() <= 100 * 4
}
pub fn connection_ready(req: i64, rsp: i64, start_us: u32) -> bool {
    req >= 0
        && rsp >= req
        && start_us <= 0xffffff
        && i64::from(start_us) * 4 - (rsp - req) >= 9636 * 4
}
pub fn request_validate(
    local: &[u8; 6],
    f: &FoundFrame,
) -> (Option<Broadcast>, Option<&'static CStr>) {
    let a = &f.frame;
    if a.kind != 0
        || a.packet_type != 4
        || !matches!(a.broadcast_type, 1 | 3)
        || f.channel_mhz != 2426
        || a.seed != 22
    {
        return (None, Some(c"request_header"));
    }
    if !frame_ok(a) || a.has_crc24 == 0 || a.reserved != 0 {
        return (None, Some(c"request_integrity"));
    }
    let present = match a.payload_len {
        78 => 0x11,
        84 => 0x15,
        _ => return (None, Some(c"request_length")),
    };
    let mut b = Broadcast::default();
    let status = b.parse(&a.payload[..usize::from(a.payload_len)]);
    let why = validate_request_body(local, &b, status, present).err();
    (Some(b), why)
}

/// Derive the local FT1 envelope for the observed compact controller proposal.
/// In the native exchange the initiating G transmits at the first anchor
/// despite the zero order bit. Keep that anchor, hopping sequence and gaps.
pub fn compact_terminal_profile(p: &TxIndication) -> Option<TxIndication> {
    // WS73E's 400-slot compact offer carries 144 in the second offset field.
    let second_offset = p.second_max_time_offset;
    let period = p.event_period_slots;
    if p.sched_slot != 4
        || p.first_second != 0
        || (
            p.first_frame_type,
            p.second_frame_type,
            p.first_bw,
            p.second_bw,
        ) != (0, 0, 0, 0)
        || (p.first_pdu_max, p.second_pdu_max) != (2047, 2047)
        || p.first_max_time_offset != period
        || (second_offset != period && second_offset != (period & 0xff))
        || (
            p.first_pilot,
            p.second_pilot,
            p.first_feedback,
            p.second_feedback,
        ) != (0, 0, 0, 0)
    {
        return None;
    }

    let mut local = *p;
    let limit = crate::admission::capabilities(1)?.pdu_max;
    local.first_second = 1;
    (local.first_pilot, local.second_pilot) = (3, 3);
    (local.first_feedback, local.second_feedback) = (26, 7);
    (local.first_pdu_max, local.second_pdu_max) = (limit, limit);
    (local.first_max_time_offset, local.second_max_time_offset) = directional_offsets(&local)?;
    if local.first_max_time_offset > p.first_max_time_offset
        || local.second_max_time_offset > second_offset
    {
        return None;
    }
    (crate::admission::admit(&local, 1) == crate::admission::OK).then_some(local)
}

fn validate_request_body(
    local: &[u8; 6],
    b: &Broadcast,
    status: i32,
    present: u8,
) -> Result<(), &'static CStr> {
    if status != access::OK
        || b.present != present
        || b.rsv0 != 0
        || b.rsv1 != 0
        || b.local_id_type != 0
        || b.peer_id_type != 0
    {
        return Err(c"request_structure");
    }
    if (b.present & 0x04 != 0 && b.peer_id != *local) || b.local_id == *local {
        return Err(c"peer_mismatch");
    }
    let ts = &b.tlv[..usize::from(b.n_tlv)];
    if b.n_tlv != 2
        || ts.iter().filter(|t| t.kind == 1).count() != 1
        || ts.iter().filter(|t| t.kind == 3).count() != 1
    {
        return Err(c"request_tlv_count");
    }
    let Some((start, n)) = b.find(1) else {
        return Err(c"tx_indication_parse");
    };
    let mut tx = TxIndication::default();
    if tx.parse(&b.data[start..start + n]) != access::OK {
        return Err(c"tx_indication_parse");
    }
    if tx.rsv0 != 0 || tx.rsv1 != 0 {
        return Err(c"tx_indication_reserved");
    }
    if tx.peer_id_type != 0 || tx.peer_id != *local {
        return Err(c"tx_indication_identity");
    }
    let Some((start, n)) = b.find(3) else {
        return Err(c"request_info");
    };
    let v = &b.data[start..start + n];
    let mut req = RequestInfo::default();
    if req.parse(v) != access::OK || req.pad != 0 {
        return Err(c"request_info");
    }
    if !accepts_rate(v, false, tx.first_bw, tx.first_frame_type, tx.first_pilot) {
        return Err(c"request_capability");
    }
    Ok(())
}
