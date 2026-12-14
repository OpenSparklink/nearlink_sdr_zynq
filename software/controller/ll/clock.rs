// SPDX-License-Identifier: AGPL-3.0-only

//! Sample timing, bounded peer tracking and connection hopping.
use super::frame;
use super::profile::{AccessResource, TxIndication, sched_slot_us};
pub const PREAMBLE_NS: i64 = 10000;
pub const BASE_SLOT_NS: i64 = 125000;
pub const SLOT_MASK: u32 = 0x3fffffff;

pub fn phys_to_rf(p: i32) -> i32 {
    match p {
        76 => 0,
        77 => 22,
        78 => 78,
        0..=20 => p + 1,
        21..=75 => p + 2,
        _ => -1,
    }
}
pub fn rf_to_phys(r: i32) -> i32 {
    match r {
        0 => 76,
        22 => 77,
        78 => 78,
        1..=21 => r - 1,
        23..=77 => r - 2,
        _ => -1,
    }
}
pub fn phys_to_mhz(p: i32) -> i32 {
    let r = phys_to_rf(p);
    if r < 0 { -1 } else { 2402 + r }
}
pub fn samples_to_ns(samples: i64, fs: u32) -> i64 {
    let fs = i64::from(fs);
    (samples / fs) * 1_000_000_000 + (samples % fs) * 1_000_000_000 / fs
}
pub fn ns_to_samples(t: i64, fs: u32) -> i64 {
    let fs = i64::from(fs);
    (t / 1_000_000_000) * fs + ((t % 1_000_000_000) * fs + 500_000_000) / 1_000_000_000
}
pub fn frame_air_ns(len: u32, empty: bool) -> i64 {
    PREAMBLE_NS + (64 + if empty { 0 } else { i64::from(len) * 8 + 24 }) * 1000
}
impl PeerClock {
    pub fn observe(
        &mut self,
        nominal: i64,
        anchor: i64,
        half_window: i64,
        bound: i64,
        slew: i64,
        track: bool,
    ) -> i32 {
        if nominal < 0
            || anchor < 0
            || half_window <= 0
            || slew <= 0
            || bound < half_window
            || bound > i64::MAX / 2
            || self.offset < -bound
            || self.offset > bound
        {
            return -1;
        }
        let delta = anchor - nominal;
        if delta < self.offset - half_window || delta > self.offset + half_window {
            return -1;
        }
        let error = delta - self.offset;
        if self.received == 0 {
            self.origin = nominal - self.anchor_samples;
            self.error_min = error;
            self.error_max = error;
        }
        self.error_min = self.error_min.min(error);
        self.error_max = self.error_max.max(error);
        self.offset_min = self.offset_min.min(self.offset);
        self.offset_max = self.offset_max.max(self.offset);
        let x = (nominal - self.anchor_samples - self.origin) as f64;
        let y = (delta + self.anchor_samples) as f64;
        let dx = x - self.mean_x;
        let dy = y - self.mean_y;
        self.received += 1;
        self.mean_x += dx / self.received as f64;
        self.mean_y += dy / self.received as f64;
        self.sxx += dx * (x - self.mean_x);
        self.sxy += dx * (y - self.mean_y);
        if track {
            let step = error.clamp(-slew, slew);
            if step != error {
                self.slew_limited += 1;
            }
            self.offset = (self.offset + step).clamp(-bound, bound);
        }
        0
    }
    pub fn ppm(&self) -> f64 {
        if self.sxx > 0.0 {
            1e6 * self.sxy / self.sxx
        } else {
            0.0
        }
    }
}
pub fn access_plan(input: &AccessInput, unit: &AccessResource) -> AccessPlan {
    let channel = input.resource_word as u8;
    let mut out = AccessPlan {
        aux_channel: channel,
        aux_mhz: phys_to_mhz(channel.into()),
        window_len_us: unit.window_len_us(),
        ..AccessPlan::default()
    };
    if out.aux_mhz < 0
        || channel > 75
        || out.window_len_us == 0
        || unit.req_type == 0
        || unit.req_type == 3
    {
        out.status = 2;
        return out;
    }
    let offset = (input.resource_word >> 8) & 4095;
    let scale = if input.resource_word >> 31 != 0 {
        1250
    } else {
        125
    };
    out.aux_sync_ns = if input.have_aux != 0 {
        input.aux_sync_ns
    } else {
        input.primary_sync_ns + i64::from(offset * scale) * 1000 + input.aux_correction_ns
    };
    if input.request_len > u32::from(unit.req_max_len)
        || frame_air_ns(input.request_len, false) > i64::from(out.window_len_us) * 1000
    {
        out.status = 3;
        return out;
    }
    let nwin = if input.allow_later_window != 0 {
        unit.count
    } else {
        1
    };
    out.status = 1;
    for n in 0..nwin {
        let req = out.aux_sync_ns
            + (i64::from(unit.req_offset_us) + i64::from(n) * i64::from(out.window_len_us)) * 1000;
        out.window = n;
        out.req_sync_ns = req;
        out.req_tx_start_ns = req - PREAMBLE_NS;
        if input.now_ns + input.tx_lead_ns <= out.req_tx_start_ns {
            out.status = 0;
            break;
        }
    }
    out.rsp_sync_ns = out.aux_sync_ns + i64::from(unit.rsp_offset_us) * 1000;
    out
}
pub fn sync32(lid: u32) -> u32 {
    frame::bits_to_u32(&frame::sync(lid))
}
/// FT2 uses the low 32 bits of sync signal 2 for hopping, header CRC and CCM.
pub fn connection_sync32(lid: u32, frame_type: u8) -> u32 {
    if frame_type != 1 {
        return sync32(lid);
    }
    let mut remainder = u64::from(lid & 0xffffff) << 39;
    for bit in (39..63).rev() {
        if remainder >> bit & 1 != 0 {
            remainder ^= 0o17323260404441u64 << (bit - 39);
        }
    }
    ((lid & 0xffffff) | ((remainder as u32) << 24)) ^ 0x92dd9abf
}
pub fn hop_prng(slot: u32, sync: u32) -> u16 {
    let p = (sync ^ (sync >> 16)) as u16;
    let mut x = slot as u16 ^ p;
    for _ in 0..3 {
        x = x
            .reverse_bits()
            .swap_bytes()
            .wrapping_mul(17)
            .wrapping_add(p);
    }
    x ^ p
}
pub fn hop_channel(r: u16, used: &[u8]) -> i32 {
    if used.is_empty() {
        return -1;
    }
    let p = (r % 76) as u8;
    if used.contains(&p) {
        p.into()
    } else {
        used[(usize::from(r) * used.len()) >> 16].into()
    }
}
pub fn hop_map_used(map: &[u8], used: &mut [u8; 76]) -> u8 {
    let mut n = 0;
    for p in 0..76 {
        let rf = phys_to_rf(p) as usize;
        if rf / 8 < map.len() && (map[rf / 8] >> (rf % 8)) & 1 != 0 {
            used[n] = p as u8;
            n += 1;
        }
    }
    n as u8
}
impl Default for Schedule {
    fn default() -> Self {
        Self {
            t0_ns: 0,
            base_slot: 0,
            period_slots: 0,
            slot_ns: 0,
            sync32: 0,
            lid: 0,
            used: [0; 76],
            n_used: 0,
            frame_type: 0,
            first_pilot: 0,
            first_bw: 0,
            intra_gap_ns: 0,
            timeout_ms: 0,
        }
    }
}
impl Schedule {
    pub fn init(&mut self, anchor: i64, txi: &TxIndication) -> i32 {
        *self = Self::default();
        let slot_us = sched_slot_us(txi.sched_slot);
        if slot_us == 0 || txi.group_period_slots == 0 || txi.hop_map_len != 10 {
            return -1;
        }
        self.t0_ns = anchor + i64::from(txi.start_offset_us) * 1000;
        self.base_slot = txi.base_slot & SLOT_MASK;
        self.period_slots = txi.group_period_slots.into();
        self.slot_ns = i64::from(slot_us) * 1000;
        self.lid = txi.first_lid;
        self.frame_type = txi.first_frame_type;
        self.first_pilot = txi.first_pilot;
        self.first_bw = txi.first_bw;
        self.sync32 = connection_sync32(txi.first_lid, txi.first_frame_type);
        self.n_used = hop_map_used(&txi.hop_map[..10], &mut self.used);
        self.intra_gap_ns = i64::from(txi.intra_event_gap_us) * 1000;
        self.timeout_ms = u32::from(txi.timeout_10ms) * 10;
        if self.n_used != 0 { 0 } else { -1 }
    }
    pub fn event(&self, k: u32) -> Event {
        let slot = self
            .base_slot
            .wrapping_add(k.wrapping_mul(self.period_slots))
            & SLOT_MASK;
        let phys = hop_channel(
            hop_prng(slot, self.sync32),
            &self.used[..usize::from(self.n_used)],
        ) as u8;
        Event {
            k,
            t_ns: self.t0_ns + i64::from(k) * i64::from(self.period_slots) * self.slot_ns,
            slot,
            phys,
            mhz: phys_to_mhz(phys.into()),
            white_seed: 0x40 | (slot & 63) as u8,
        }
    }
    pub fn next_event(&self, not_before: i64) -> u32 {
        let span = i64::from(self.period_slots) * self.slot_ns;
        let d = not_before - (self.t0_ns - PREAMBLE_NS);
        if d <= 0 {
            0
        } else {
            ((d + span - 1) / span) as u32
        }
    }
    pub fn second_offset(&self, len: u32, empty: bool) -> i64 {
        if self.frame_type == 1 {
            return super::admission::connection_air_ns(
                len,
                empty,
                self.first_bw,
                1,
                self.first_pilot == 0,
            ) + self.intra_gap_ns;
        }
        let need = frame_air_ns(len, empty) + self.intra_gap_ns;
        ((need + self.slot_ns - 1) / self.slot_ns) * self.slot_ns
    }
    pub fn timed_out(&self, last: i64, now: i64) -> bool {
        now - last > i64::from(self.timeout_ms) * 1_000_000
    }
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct PeerClock {
    pub offset: i64,
    pub error_min: i64,
    pub error_max: i64,
    pub origin: i64,
    pub anchor_samples: i64,
    pub anchor_ns: i64,
    pub anchor_step_max: i64,
    pub offset_min: i64,
    pub offset_max: i64,
    pub received: u64,
    pub slew_limited: u64,
    pub mean_x: f64,
    pub mean_y: f64,
    pub sxx: f64,
    pub sxy: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct AccessPlan {
    pub aux_sync_ns: i64,
    pub aux_channel: u8,
    pub aux_mhz: i32,
    pub window: u8,
    pub req_sync_ns: i64,
    pub req_tx_start_ns: i64,
    pub rsp_sync_ns: i64,
    pub window_len_us: u32,
    pub status: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct AccessInput {
    pub have_aux: i32,
    pub aux_sync_ns: i64,
    pub primary_sync_ns: i64,
    pub resource_word: u32,
    pub aux_correction_ns: i64,
    pub now_ns: i64,
    pub tx_lead_ns: i64,
    pub allow_later_window: i32,
    pub request_len: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Schedule {
    pub t0_ns: i64,
    pub base_slot: u32,
    pub period_slots: u32,
    pub slot_ns: i64,
    pub sync32: u32,
    pub lid: u32,
    pub used: [u8; 76],
    pub n_used: u8,
    pub frame_type: u8,
    pub first_pilot: u8,
    pub first_bw: u8,
    pub intra_gap_ns: i64,
    pub timeout_ms: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Event {
    pub k: u32,
    pub t_ns: i64,
    pub slot: u32,
    pub phys: u8,
    pub mhz: i32,
    pub white_seed: u8,
}
