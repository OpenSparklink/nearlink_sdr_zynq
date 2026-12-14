// SPDX-License-Identifier: AGPL-3.0-only

//! LMAC state mirror and length-exact link control codecs.
use super::{clock::SLOT_MASK, procedure::ParamRequest};
#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct Arq {
    pub tx_sn: u8,
    pub rx_nesn: u8,
    pub has_cur: u8,
}
#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct ParamUpdate {
    pub ref_slot: u32,
    pub offset_slots: u16,
    pub period_slots: u16,
    pub intra_gap_us: u16,
    pub inter_gap_us: u16,
    pub latency_groups: u16,
    pub timeout_10ms: u16,
    pub sched_slot: u8,
    pub first_second: u8,
}
fn head(op: u16, len: u8, out: &mut [u8]) -> bool {
    let n = 3 + usize::from(len);
    if out.len() < n {
        return false;
    }
    out[..2].copy_from_slice(&op.to_le_bytes());
    out[2] = len;
    out[3..n].fill(0);
    true
}
fn check(data: &[u8], op: u16, len: u8) -> bool {
    data.len() == 3 + usize::from(len) && data[..2] == op.to_le_bytes() && data[2] == len
}
fn get16(data: &[u8]) -> u16 {
    u16::from_le_bytes(data[..2].try_into().unwrap())
}
fn get32(data: &[u8]) -> u32 {
    u32::from_le_bytes(data[..4].try_into().unwrap())
}
impl ParamRequest {
    pub fn build(&self, op: u16, out: &mut [u8]) -> usize {
        if !matches!(op, 0x20 | 0x21) || !head(op, 27, out) {
            return 0;
        }
        for (i, n) in [
            self.period_min,
            self.period_max,
            self.latency_groups,
            self.timeout_10ms,
        ]
        .iter()
        .enumerate()
        {
            out[3 + i * 2..5 + i * 2].copy_from_slice(&n.to_le_bytes());
        }
        out[11] = self.preferred_unit;
        out[12..16].copy_from_slice(&self.ref_slot.to_le_bytes());
        for (i, n) in self.offsets.iter().enumerate() {
            out[16 + i * 2..18 + i * 2].copy_from_slice(&n.to_le_bytes());
        }
        out[28] = self.slice_length;
        out[29] = self.slice_count;
        30
    }
    pub fn parse(op: u16, data: &[u8]) -> Option<Self> {
        if !matches!(op, 0x20 | 0x21) || !check(data, op, 27) {
            return None;
        }
        Some(Self {
            period_min: get16(&data[3..]),
            period_max: get16(&data[5..]),
            latency_groups: get16(&data[7..]),
            timeout_10ms: get16(&data[9..]),
            preferred_unit: data[11],
            ref_slot: get32(&data[12..]),
            offsets: core::array::from_fn(|i| get16(&data[16 + i * 2..])),
            slice_length: data[28],
            slice_count: data[29],
        })
    }
}
impl ParamUpdate {
    pub fn build(&self, out: &mut [u8]) -> usize {
        if self.sched_slot > 7
            || self.first_second > 1
            || self.ref_slot > SLOT_MASK
            || !head(0x3a, 17, out)
        {
            return 0;
        }
        out[3..7].copy_from_slice(&self.ref_slot.to_le_bytes());
        for (i, n) in [
            self.offset_slots,
            self.period_slots,
            self.intra_gap_us,
            self.inter_gap_us,
            self.latency_groups,
            self.timeout_10ms,
        ]
        .iter()
        .enumerate()
        {
            out[7 + i * 2..9 + i * 2].copy_from_slice(&n.to_le_bytes());
        }
        out[19] = self.sched_slot | self.first_second << 3;
        20
    }
    pub fn parse(data: &[u8]) -> Option<(Self, bool)> {
        if !check(data, 0x3a, 17) {
            return None;
        }
        Some((
            Self {
                ref_slot: get32(&data[3..]),
                offset_slots: get16(&data[7..]),
                period_slots: get16(&data[9..]),
                intra_gap_us: get16(&data[11..]),
                inter_gap_us: get16(&data[13..]),
                latency_groups: get16(&data[15..]),
                timeout_10ms: get16(&data[17..]),
                sched_slot: data[19] & 7,
                first_second: (data[19] >> 3) & 1,
            },
            data[19] >> 4 == 0,
        ))
    }
}
pub fn hopmap_build(map: &[u8; 10], instant: u32, out: &mut [u8]) -> usize {
    if !head(0x13, 14, out) {
        return 0;
    }
    out[3..13].copy_from_slice(map);
    out[13..17].copy_from_slice(&instant.to_le_bytes());
    17
}
pub fn hopmap_parse(data: &[u8]) -> Option<([u8; 10], u32)> {
    check(data, 0x13, 14).then(|| (data[3..13].try_into().unwrap(), get32(&data[13..])))
}
pub fn disconnect_build(lid: u32, reason: u8, out: &mut [u8]) -> usize {
    if !head(0x1e, 4, out) {
        return 0;
    }
    out[3..6].copy_from_slice(&lid.to_le_bytes()[..3]);
    out[6] = reason;
    7
}
pub fn disconnect_parse(data: &[u8]) -> Option<(u32, u8)> {
    check(data, 0x1e, 4).then(|| (u32::from_le_bytes([data[3], data[4], data[5], 0]), data[6]))
}
