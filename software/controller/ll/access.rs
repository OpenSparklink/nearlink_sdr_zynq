// SPDX-License-Identifier: AGPL-3.0-only

//! Broadcast access payloads and LSB-first access TLVs.
use super::profile::{AccessResource, TxIndication};
pub const OK: i32 = 0;
pub const TRUNCATED: i32 = -1;
pub const TRAILING: i32 = -2;
pub const RANGE: i32 = -3;
pub const CAPACITY: i32 = -4;
pub const BAD_LENGTH: i32 = -5;

const REQUEST_WIDTHS: [usize; 8] = [2, 4, 3, 13, 4, 5, 4, 2];
impl RequestInfo {
    fn values(&self) -> [u32; 8] {
        [
            self.gt.into(),
            self.frame_struct.into(),
            self.bandwidth.into(),
            self.mcs.into(),
            self.pilot.into(),
            self.sched_slot.into(),
            self.switch_delay.into(),
            self.crc.into(),
        ]
    }
    pub fn encoded_len(&self) -> usize {
        (8 + REQUEST_WIDTHS
            .iter()
            .enumerate()
            .filter(|(i, _)| self.present >> i & 1 != 0)
            .map(|(_, w)| w)
            .sum::<usize>())
        .div_ceil(8)
    }
    pub fn parse(&mut self, bytes: &[u8]) -> i32 {
        *self = Self::default();
        if bytes.is_empty() {
            return TRUNCATED;
        }
        let mut r = Reader::new(bytes);
        self.present = r.get(8) as u8;
        let mut v = [0; 8];
        for (i, width) in REQUEST_WIDTHS.iter().enumerate() {
            if self.present >> i & 1 != 0 {
                v[i] = r.get(*width);
            }
        }
        self.gt = v[0] as u8;
        self.frame_struct = v[1] as u8;
        self.bandwidth = v[2] as u8;
        self.mcs = v[3] as u16;
        self.pilot = v[4] as u8;
        self.sched_slot = v[5] as u8;
        self.switch_delay = v[6] as u8;
        self.crc = v[7] as u8;
        if r.failed {
            return TRUNCATED;
        }
        let pad = bytes.len() * 8 - r.pos;
        if pad >= 8 {
            return TRAILING;
        }
        self.pad = r.get(pad) as u8;
        OK
    }
    pub fn build(&self, out: &mut [u8]) -> usize {
        let n = self.encoded_len();
        if out.len() < n {
            return 0;
        }
        let mut w = Writer::new(&mut out[..n]);
        w.put(self.present.into(), 8);
        let values = self.values();
        for (i, width) in REQUEST_WIDTHS.iter().enumerate() {
            if self.present >> i & 1 != 0 {
                w.put(values[i], *width);
            }
        }
        // Widths determine padding even after a rejected field, as in the ABI.
        let bits = 8 + REQUEST_WIDTHS
            .iter()
            .enumerate()
            .filter(|(i, _)| self.present >> i & 1 != 0)
            .map(|(_, w)| w)
            .sum::<usize>();
        w.put(self.pad.into(), n * 8 - bits);
        if w.failed { 0 } else { n }
    }
}
fn response_has_cap(repeat: u8, k: usize) -> bool {
    repeat == 2 || (repeat == 1 && k == 0)
}
impl ResponseInfo {
    pub fn parse(&mut self, bytes: &[u8]) -> i32 {
        *self = Self::default();
        self.parse_body(bytes).map_or_else(|e| e, |_| OK)
    }
    fn parse_body(&mut self, bytes: &[u8]) -> Result<(), i32> {
        if bytes.is_empty() {
            return Err(TRUNCATED);
        }
        self.count = bytes[0] & 63;
        self.rsv = bytes[0] >> 6;
        if self.count > 4 {
            return Err(CAPACITY);
        }
        let mut i = 1;
        for (k, u) in self.unit[..usize::from(self.count)].iter_mut().enumerate() {
            let h = take(bytes, &mut i, 7)?;
            u.peer_id.copy_from_slice(&h[..6]);
            u.rsp_type = h[6] & 7;
            u.peer_id_type = (h[6] >> 3) & 7;
            u.repeat = h[6] >> 6;
            if response_has_cap(u.repeat, k) {
                let cap = take(bytes, &mut i, 6)?;
                u.has_capability = 1;
                u.capability.copy_from_slice(cap);
            }
        }
        if i == bytes.len() {
            Ok(())
        } else {
            Err(TRAILING)
        }
    }
    pub fn build(&self, out: &mut [u8]) -> usize {
        self.build_body(out).unwrap_or(0)
    }
    fn build_body(&self, out: &mut [u8]) -> Result<usize, ()> {
        if self.count > 4 || self.rsv > 3 || out.is_empty() {
            return Err(());
        }
        out[0] = self.count | self.rsv << 6;
        let mut i = 1;
        for (k, u) in self.unit[..usize::from(self.count)].iter().enumerate() {
            if u.rsp_type > 7 || u.peer_id_type > 7 || u.repeat > 3 || i + 7 > out.len() {
                return Err(());
            }
            append(out, &mut i, &u.peer_id)?;
            append(
                out,
                &mut i,
                &[u.rsp_type | u.peer_id_type << 3 | u.repeat << 6],
            )?;
            if response_has_cap(u.repeat, k) {
                if u.has_capability == 0 {
                    return Err(());
                }
                append(out, &mut i, &u.capability)?;
            }
        }
        Ok(i)
    }
}
pub fn request_build(
    local: &[u8; 6],
    peer: &[u8; 6],
    txi: &TxIndication,
    req: &RequestInfo,
    out: &mut [u8],
) -> usize {
    let mut pdu = Broadcast {
        present: 5,
        local_id: *local,
        peer_id: *peer,
        ..Broadcast::default()
    };
    let mut buf = [0; 80];
    let n = txi.build(&mut buf);
    if n == 0 || pdu.add(1, &buf[..n]) != OK {
        return 0;
    }
    let n = req.build(&mut buf);
    if n == 0 || pdu.add(3, &buf[..n]) != OK {
        return 0;
    }
    pdu.build(out)
}
pub fn response_build(local: &[u8; 6], rsp: &ResponseInfo, out: &mut [u8]) -> usize {
    let mut pdu = Broadcast {
        present: 1,
        local_id: *local,
        ..Broadcast::default()
    };
    let mut buf = [0; 53];
    let n = rsp.build(&mut buf);
    if n == 0 || pdu.add(4, &buf[..n]) != OK {
        return 0;
    }
    pdu.build(out)
}

struct Reader<'a> {
    bytes: &'a [u8],
    pos: usize,
    failed: bool,
}
impl<'a> Reader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self {
            bytes,
            pos: 0,
            failed: false,
        }
    }
    fn get(&mut self, n: usize) -> u32 {
        if self.pos + n > self.bytes.len() * 8 {
            self.failed = true;
            return 0;
        }
        let mut v = 0;
        for i in 0..n {
            v |= u32::from((self.bytes[self.pos / 8] >> (self.pos % 8)) & 1) << i;
            self.pos += 1;
        }
        v
    }
    fn id(&mut self) -> [u8; 6] {
        core::array::from_fn(|_| self.get(8) as u8)
    }
}
struct Writer<'a> {
    bytes: &'a mut [u8],
    pos: usize,
    failed: bool,
}
impl<'a> Writer<'a> {
    fn new(bytes: &'a mut [u8]) -> Self {
        Self {
            bytes,
            pos: 0,
            failed: false,
        }
    }
    fn put(&mut self, v: u32, n: usize) {
        if (n < 32 && v >> n != 0) || self.pos + n > self.bytes.len() * 8 {
            self.failed = true;
            return;
        }
        for i in 0..n {
            let b = &mut self.bytes[self.pos / 8];
            let m = 1 << (self.pos % 8);
            if (v >> i) & 1 != 0 {
                *b |= m;
            } else {
                *b &= !m;
            }
            self.pos += 1;
        }
    }
    fn id(&mut self, id: &[u8; 6]) {
        for b in id {
            self.put(u32::from(*b), 8);
        }
    }
}
fn take<'a>(bytes: &'a [u8], pos: &mut usize, n: usize) -> Result<&'a [u8], i32> {
    let v = bytes.get(*pos..*pos + n).ok_or(TRUNCATED)?;
    *pos += n;
    Ok(v)
}
fn append(out: &mut [u8], pos: &mut usize, bytes: &[u8]) -> Result<(), ()> {
    let dst = out.get_mut(*pos..*pos + bytes.len()).ok_or(())?;
    dst.copy_from_slice(bytes);
    *pos += bytes.len();
    Ok(())
}
impl Broadcast {
    pub fn parse(&mut self, bytes: &[u8]) -> i32 {
        *self = Self::default();
        self.parse_body(bytes).map_or_else(|e| e, |_| OK)
    }
    fn parse_body(&mut self, bytes: &[u8]) -> Result<(), i32> {
        if bytes.len() < 2 {
            return Err(TRUNCATED);
        }
        if bytes.len() > 255 {
            return Err(BAD_LENGTH);
        }
        let mut r = Reader::new(&bytes[..2]);
        self.present = r.get(5) as u8;
        self.rsv0 = r.get(3) as u8;
        self.local_id_type = r.get(3) as u8;
        self.peer_id_type = r.get(3) as u8;
        self.rsv1 = r.get(2) as u8;
        let mut i = 2;
        if self.present & 1 != 0 {
            self.local_id.copy_from_slice(take(bytes, &mut i, 6)?);
        }
        if self.present & 2 != 0 {
            self.irk_id = take(bytes, &mut i, 1)?[0];
        }
        if self.present & 4 != 0 {
            self.peer_id.copy_from_slice(take(bytes, &mut i, 6)?);
        }
        if self.present & 8 != 0 {
            self.resource_word = u32::from_le_bytes(take(bytes, &mut i, 4)?.try_into().unwrap());
        }
        if self.present & 16 != 0 {
            while i < bytes.len() {
                let h = take(bytes, &mut i, 2)?;
                let value = take(bytes, &mut i, h[1].into())?;
                if self.n_tlv >= 8 {
                    return Err(CAPACITY);
                }
                let off = usize::from(self.data_len);
                self.tlv[usize::from(self.n_tlv)] = TlvRef {
                    kind: h[0],
                    len: h[1],
                    off: self.data_len,
                };
                self.n_tlv += 1;
                self.data[off..off + value.len()].copy_from_slice(value);
                self.data_len += u16::from(h[1]);
            }
        }
        if i == bytes.len() {
            Ok(())
        } else {
            Err(TRAILING)
        }
    }
    pub fn build(&self, out: &mut [u8]) -> usize {
        self.build_body(out).unwrap_or(0)
    }
    fn build_body(&self, out: &mut [u8]) -> Result<usize, ()> {
        let mut tmp = [0; 255];
        let mut w = Writer::new(&mut tmp[..2]);
        w.put(self.present.into(), 5);
        w.put(self.rsv0.into(), 3);
        w.put(self.local_id_type.into(), 3);
        w.put(self.peer_id_type.into(), 3);
        w.put(self.rsv1.into(), 2);
        if w.failed {
            return Err(());
        }
        let mut i = 2;
        if self.present & 1 != 0 {
            append(&mut tmp, &mut i, &self.local_id)?;
        }
        if self.present & 2 != 0 {
            append(&mut tmp, &mut i, &[self.irk_id])?;
        }
        if self.present & 4 != 0 {
            append(&mut tmp, &mut i, &self.peer_id)?;
        }
        if self.present & 8 != 0 {
            append(&mut tmp, &mut i, &self.resource_word.to_le_bytes())?;
        }
        if self.present & 16 != 0 {
            let tlvs = self.tlv.get(..usize::from(self.n_tlv)).ok_or(())?;
            for t in tlvs {
                let start = usize::from(t.off);
                let end = start + usize::from(t.len);
                if end > usize::from(self.data_len) {
                    return Err(());
                }
                let data = self.data.get(start..end).ok_or(())?;
                append(&mut tmp, &mut i, &[t.kind, t.len])?;
                append(&mut tmp, &mut i, data)?;
            }
        } else if self.n_tlv != 0 {
            return Err(());
        }
        if out.len() < i {
            return Err(());
        }
        out[..i].copy_from_slice(&tmp[..i]);
        Ok(i)
    }
    pub fn add(&mut self, kind: u8, data: &[u8]) -> i32 {
        if data.len() > 255 {
            return RANGE;
        }
        let off = usize::from(self.data_len);
        if self.n_tlv >= 8 || off + data.len() > self.data.len() {
            return CAPACITY;
        }
        self.tlv[usize::from(self.n_tlv)] = TlvRef {
            kind,
            len: data.len() as u8,
            off: self.data_len,
        };
        self.n_tlv += 1;
        self.data[off..off + data.len()].copy_from_slice(data);
        self.data_len += data.len() as u16;
        self.present |= 16;
        OK
    }
    pub fn find(&self, kind: u8) -> Option<(usize, usize)> {
        self.tlv[..usize::from(self.n_tlv)]
            .iter()
            .find(|t| t.kind == kind)
            .map(|t| (usize::from(t.off), usize::from(t.len)))
    }
}
impl ResourceWord {
    pub fn encode(&self) -> Result<u32, i32> {
        let mut b = [0; 4];
        let mut w = Writer::new(&mut b);
        w.put(self.channel.into(), 8);
        w.put(self.offset.into(), 12);
        w.put(self.frame_type.into(), 4);
        w.put(self.bandwidth.into(), 2);
        w.put(self.pilot.into(), 2);
        w.put(self.clock_accuracy.into(), 3);
        w.put(self.unit.into(), 1);
        if w.failed {
            Err(RANGE)
        } else {
            Ok(u32::from_le_bytes(b))
        }
    }
    pub fn decode(word: u32) -> Self {
        let b = word.to_le_bytes();
        let mut r = Reader::new(&b);
        let mut o = Self {
            channel: r.get(8) as u8,
            ..Self::default()
        };
        o.offset = r.get(12) as u16;
        o.frame_type = r.get(4) as u8;
        o.bandwidth = r.get(2) as u8;
        o.pilot = r.get(2) as u8;
        o.clock_accuracy = r.get(3) as u8;
        o.unit = r.get(1) as u8;
        o
    }
    pub fn offset_us(&self) -> u32 {
        u32::from(self.offset) * if self.unit != 0 { 1250 } else { 125 }
    }
}
pub fn resource_parse(bytes: &[u8], units: &mut [AccessResource]) -> Result<usize, i32> {
    if bytes.len() < 7 {
        return Err(TRUNCATED);
    }
    let mut r = Reader::new(&bytes[..6]);
    let prefix = AccessResource {
        req_offset_us: r.get(16) as u16,
        req_max_len: r.get(8) as u8,
        rsp_offset_us: r.get(16) as u16,
        gt: r.get(2) as u8,
        count: r.get(6) as u8,
        ..AccessResource::default()
    };
    let mut i = 6;
    let mut k = 0;
    while i < bytes.len() {
        let u = units.get_mut(k).ok_or(CAPACITY)?;
        *u = prefix;
        let v = bytes[i];
        i += 1;
        u.req_type = v & 3;
        u.carry_info = (v >> 2) & 3;
        u.peer_id_type = (v >> 4) & 7;
        u.id_present = v >> 7;
        if u.id_present != 0 {
            u.peer_id.copy_from_slice(take(bytes, &mut i, 6)?);
        }
        k += 1;
    }
    Ok(k)
}
pub fn resource_build(units: &[AccessResource], out: &mut [u8]) -> usize {
    let Some(p) = units.first() else {
        return 0;
    };
    if out.len() < 6
        || units.iter().skip(1).any(|u| {
            u.req_offset_us != p.req_offset_us
                || u.req_max_len != p.req_max_len
                || u.rsp_offset_us != p.rsp_offset_us
                || u.gt != p.gt
                || u.count != p.count
        })
    {
        return 0;
    }
    let mut w = Writer::new(&mut out[..6]);
    w.put(p.req_offset_us.into(), 16);
    w.put(p.req_max_len.into(), 8);
    w.put(p.rsp_offset_us.into(), 16);
    w.put(p.gt.into(), 2);
    w.put(p.count.into(), 6);
    if w.failed {
        return 0;
    }
    let mut i = 6;
    for u in units {
        let need = if u.id_present != 0 { 7 } else { 1 };
        if i + need > out.len() {
            return 0;
        }
        let mut w = Writer::new(&mut out[i..i + 1]);
        w.put(u.req_type.into(), 2);
        w.put(u.carry_info.into(), 2);
        w.put(u.peer_id_type.into(), 3);
        w.put(u.id_present.into(), 1);
        if w.failed {
            return 0;
        }
        i += 1;
        if u.id_present != 0 {
            out[i..i + 6].copy_from_slice(&u.peer_id);
            i += 6;
        }
    }
    i
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TlvRef {
    pub kind: u8,
    pub len: u8,
    pub off: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Broadcast {
    pub present: u8,
    pub rsv0: u8,
    pub local_id_type: u8,
    pub peer_id_type: u8,
    pub rsv1: u8,
    pub local_id: [u8; 6],
    pub irk_id: u8,
    pub peer_id: [u8; 6],
    pub resource_word: u32,
    pub n_tlv: u8,
    pub tlv: [TlvRef; 8],
    pub data: [u8; 255],
    pub data_len: u16,
}

impl Default for Broadcast {
    fn default() -> Self {
        Self {
            present: Default::default(),
            rsv0: Default::default(),
            local_id_type: Default::default(),
            peer_id_type: Default::default(),
            rsv1: Default::default(),
            local_id: [Default::default(); 6],
            irk_id: Default::default(),
            peer_id: [Default::default(); 6],
            resource_word: Default::default(),
            n_tlv: Default::default(),
            tlv: [Default::default(); 8],
            data: [Default::default(); 255],
            data_len: Default::default(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ResourceWord {
    pub channel: u8,
    pub unit: u8,
    pub offset: u16,
    pub frame_type: u8,
    pub bandwidth: u8,
    pub pilot: u8,
    pub clock_accuracy: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct RequestInfo {
    pub present: u8,
    pub gt: u8,
    pub frame_struct: u8,
    pub bandwidth: u8,
    pub mcs: u16,
    pub pilot: u8,
    pub sched_slot: u8,
    pub switch_delay: u8,
    pub crc: u8,
    pub pad: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ResponseUnit {
    pub peer_id: [u8; 6],
    pub rsp_type: u8,
    pub peer_id_type: u8,
    pub repeat: u8,
    pub has_capability: u8,
    pub capability: [u8; 6],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ResponseInfo {
    pub count: u8,
    pub rsv: u8,
    pub unit: [ResponseUnit; 4],
}

impl TxIndication {
    pub fn parse(&mut self, bytes: &[u8]) -> i32 {
        *self = Self::default();
        if !matches!(bytes.len(), 60 | 75) {
            return BAD_LENGTH;
        }
        let mut r = Reader::new(&bytes[..50]);
        self.base_slot = r.get(32);
        self.start_offset_us = r.get(24);
        self.group_period_slots = r.get(16) as u16;
        self.event_period_slots = r.get(16) as u16;
        self.intra_event_gap_us = r.get(16) as u16;
        self.inter_event_gap_us = r.get(16) as u16;
        self.event_count = r.get(8) as u8;
        self.peer_id = r.id();
        self.peer_id_type = r.get(3) as u8;
        self.sleep_clock_accuracy = r.get(3) as u8;
        self.first_second = r.get(1) as u8;
        self.rsv0 = r.get(1) as u8;
        self.first_frame_type = r.get(4) as u8;
        self.second_frame_type = r.get(4) as u8;
        self.first_crc_type = r.get(1) as u8;
        self.second_crc_type = r.get(1) as u8;
        self.first_feedback = r.get(6) as u8;
        self.second_feedback = r.get(3) as u8;
        self.sched_slot = r.get(3) as u8;
        self.rsv1 = r.get(2) as u8;
        self.first_lid = r.get(24);
        self.second_lid = r.get(24);
        self.first_bw = r.get(2) as u8;
        self.second_bw = r.get(2) as u8;
        self.first_pilot = r.get(2) as u8;
        self.second_pilot = r.get(2) as u8;
        self.first_pdu_max = r.get(11) as u16;
        self.second_pdu_max = r.get(11) as u16;
        self.first_max_time_offset = r.get(9) as u16;
        self.second_max_time_offset = r.get(9) as u16;
        self.first_crc_init = r.get(32);
        self.second_crc_init = r.get(32);
        self.latency_groups = r.get(16) as u16;
        self.timeout_10ms = r.get(16) as u16;

        self.hop_map_len = (bytes.len() - 50) as u8;
        self.hop_map[..bytes.len() - 50].copy_from_slice(&bytes[50..]);
        OK
    }
    pub fn build(&self, out: &mut [u8]) -> usize {
        if !matches!(self.hop_map_len, 10 | 25) {
            return 0;
        }
        let total = 50 + usize::from(self.hop_map_len);
        if out.len() < total {
            return 0;
        }
        let mut w = Writer::new(&mut out[..50]);
        w.put(self.base_slot, 32);
        w.put(self.start_offset_us, 24);
        w.put(self.group_period_slots.into(), 16);
        w.put(self.event_period_slots.into(), 16);
        w.put(self.intra_event_gap_us.into(), 16);
        w.put(self.inter_event_gap_us.into(), 16);
        w.put(self.event_count.into(), 8);
        w.id(&self.peer_id);
        w.put(self.peer_id_type.into(), 3);
        w.put(self.sleep_clock_accuracy.into(), 3);
        w.put(self.first_second.into(), 1);
        w.put(self.rsv0.into(), 1);
        w.put(self.first_frame_type.into(), 4);
        w.put(self.second_frame_type.into(), 4);
        w.put(self.first_crc_type.into(), 1);
        w.put(self.second_crc_type.into(), 1);
        w.put(self.first_feedback.into(), 6);
        w.put(self.second_feedback.into(), 3);
        w.put(self.sched_slot.into(), 3);
        w.put(self.rsv1.into(), 2);
        w.put(self.first_lid, 24);
        w.put(self.second_lid, 24);
        w.put(self.first_bw.into(), 2);
        w.put(self.second_bw.into(), 2);
        w.put(self.first_pilot.into(), 2);
        w.put(self.second_pilot.into(), 2);
        w.put(self.first_pdu_max.into(), 11);
        w.put(self.second_pdu_max.into(), 11);
        w.put(self.first_max_time_offset.into(), 9);
        w.put(self.second_max_time_offset.into(), 9);
        w.put(self.first_crc_init, 32);
        w.put(self.second_crc_init, 32);
        w.put(self.latency_groups.into(), 16);
        w.put(self.timeout_10ms.into(), 16);

        if w.failed || w.pos != 400 {
            return 0;
        }
        out[50..total].copy_from_slice(&self.hop_map[..usize::from(self.hop_map_len)]);
        total
    }
}
