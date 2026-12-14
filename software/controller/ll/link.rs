// SPDX-License-Identifier: AGPL-3.0-only

//! Link scheduling, identities and queued payload ownership.
use super::{
    admission,
    clock::{self, Event, PeerClock, Schedule},
    control::{Arq, ParamUpdate},
    procedure::{Procedure, Record, Request},
    profile::TxIndication,
    reply::Gate,
};
use core::sync::atomic::{AtomicU32, Ordering};
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Direction {
    pub lid: u32,
    pub crc_init: u32,
    pub pdu_max: u16,
    pub max_time_offset: u16,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Pdu {
    pub data: *const u8,
    pub len: u16,
    pub ptype: u8,
    pub is_disc: u8,
    pub reason: u8,
    pub is_proc: u8,
    pub request_id: u32,
    pub inl: [u8; 30],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct PendingParam {
    pub active: i32,
    pub acked: i32,
    pub k_ref: i64,
    pub p: ParamUpdate,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct PendingMap {
    pub active: i32,
    pub acked: i32,
    pub k_sent: i64,
    pub k_acked: i64,
    pub instant: u32,
    pub map: [u8; 10],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Link {
    pub role: u32,
    pub local_order: u32,
    pub config_generation: u64,
    pub connection_id: u32,
    pub tx_state: u32,
    pub reply_profile_enabled: i32,
    pub reply_backend: u32,
    pub reply_profile: TxIndication,
    pub s: Schedule,
    pub k_first: i64,
    pub crc_init: u32,
    pub last_k: i64,
    pub last_t_ns: i64,
    pub have_event: i32,
    pub rx_hdr_ok: i32,
    pub reply_gate: Gate,
    pub reply_once: i32,
    pub arq: Arq,
    pub cur: Pdu,
    pub cur_sent: u32,
    pub q: [Pdu; 1024],
    pub q_head: u32,
    pub q_len: u32,
    pub cq: [Pdu; 32],
    pub cq_head: u32,
    pub cq_len: u32,
    pub cq_deferred: u32,
    pub proc: Procedure,
    pub last_valid_ns: i64,
    pub down: i32,
    pub down_reason: u8,
    pub compact_grants: [u16; 2],
    pub pend_param: PendingParam,
    pub pend_map: PendingMap,
    pub phy_indications: i32,
    pub phy_instant_capable: i32,
    pub rx_no_pilot: i32,
    pub phy_pending: i32,
    pub phy_instant: u32,
    pub phy_fields: u32,
    pub n_tx: u32,
    pub n_retx: u32,
    pub n_ack: u32,
    pub n_deliver: u32,
    pub n_dup: u32,
    pub n_badbody: u32,
    pub n_miss: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Apply {
    pub what: u8,
    pub k: i64,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Tx {
    pub ev: Event,
    pub k: i64,
    pub ptype: u8,
    pub empty: u8,
    pub sn: u8,
    pub nesn: u8,
    pub flow: u8,
    pub data: *const u8,
    pub len: u16,
    pub mic_bytes: u8,
    pub retx: i32,
    pub config_generation: u64,
    pub connection_id: u32,
    pub source: u32,
    pub owner: *const Link,
    pub apply: [Apply; 4],
    pub n_apply: i32,
    pub request: Request,
    pub down: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Rx {
    pub kind: u32,
    pub empty: u8,
    pub sn: u8,
    pub nesn: u8,
    pub flow: u8,
    pub ptype: u8,
    pub data: *const u8,
    pub len: u16,
    pub lmac_valid: u8,
    pub lmac_bits: u8,
    pub lmac_acked: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct RxOutput {
    pub acked: u8,
    pub acked_sn: u8,
    pub deliver: u8,
    pub dup: u8,
    pub badbody: u8,
    pub went_down: i32,
    pub data: *const u8,
    pub len: u16,
    pub ptype: u8,
    pub ctrl: Record,
}

impl Link {
    pub fn enable_phy_indications(&mut self, rx_mcs8: bool, rx_no_pilot: bool) {
        self.phy_indications = 1;
        self.rx_no_pilot = i32::from(rx_no_pilot);
        // §7.3.2.13: advertise the installed receiver and its data MCS.
        self.proc.local.features[0] |= 1 << 5;
        self.proc.local.features[1] |= 0x17;
        self.proc.local.features[2] |= (1 << 4) | (u8::from(rx_mcs8) << 6);
    }

    fn phy_profile(&self, fields: u32) -> TxIndication {
        let mut p = self.reply_profile;
        p.first_frame_type = (fields & 15) as u8;
        p.second_frame_type = ((fields >> 4) & 15) as u8;
        p.first_bw = ((fields >> 8) & 3) as u8;
        p.second_bw = ((fields >> 10) & 3) as u8;
        p.first_pilot = ((fields >> 12) & 3) as u8;
        p.second_pilot = ((fields >> 14) & 3) as u8;
        p.first_feedback = ((fields >> 16) & 63) as u8;
        p.second_feedback = ((fields >> 22) & 7) as u8;
        if self.compact_grants != [0; 2] && p.first_frame_type == 0 {
            [p.first_max_time_offset, p.second_max_time_offset] = self.compact_grants;
        }
        p
    }

    fn take_phy_indication(&mut self, data: &[u8], reply: &mut super::procedure::Reply) -> u32 {
        let fields = u32::from_le_bytes(data[3..7].try_into().unwrap());
        let instant = u32::from_le_bytes(data[7..11].try_into().unwrap());
        // §7.3.2.26 reserves bits 25–31. Decode only the defined PHY fields.
        let p = self.phy_profile(fields);
        if instant > clock::SLOT_MASK {
            param_reject(reply, 0x18, 0x0f);
        } else if self.phy_pending != 0 || self.pend_map.active != 0 || self.pend_param.active != 0
        {
            param_reject(reply, 0x18, 0x19);
        } else if (self.phy_instant_capable == 0
            && ((p.first_frame_type == 1 && p.first_pilot == 3 && self.rx_no_pilot == 0)
                || (p.first_frame_type == 0 && p.first_bw == 0)))
            || (self.phy_instant_capable != 0 && !self.timed_phy_supported(&p))
            || admission::admit(&p, self.reply_backend) != 0
        {
            param_reject(reply, 0x18, 0x0e);
        } else if signed_slot_delta(instant, self.event(self.last_k).slot) <= 0 {
            self.go_down(0xf0);
        } else {
            self.phy_fields = fields;
            self.phy_instant = instant;
            self.phy_pending = 1;
        }
        u32::from(reply.len != 0)
    }

    fn timed_phy_supported(&self, target: &TxIndication) -> bool {
        let key = |p: &TxIndication| (p.first_frame_type, p.first_bw, p.first_pilot);
        matches!(
            (key(&self.reply_profile), key(target)),
            ((0, 0, 3), (1, 2, 0 | 2)) | ((1, 2, 0 | 2), (0, 0, 3))
        )
    }

    /// Project the first event on or after the PHY instant on the target hop sequence.
    pub fn pending_phy_event(&self) -> Option<(i64, Event, TxIndication)> {
        if self.phy_pending == 0 || self.s.period_slots == 0 {
            return None;
        }
        let delta = signed_slot_delta(self.phy_instant, self.event(self.last_k).slot);
        if delta <= 0 {
            return None;
        }
        let period = i64::from(self.s.period_slots);
        let k = self.last_k + (delta + period - 1) / period;
        let profile = self.phy_profile(self.phy_fields);
        let sync = clock::connection_sync32(profile.first_lid, profile.first_frame_type);
        Some((k, self.event_with_sync(k, sync), profile))
    }

    fn take_min_channels(&mut self, body: &[u8], reply: &mut super::procedure::Reply) -> u32 {
        let mut map = [0; 10];
        let mut instant = 0;
        if !(2..=76).contains(&body[1]) || body[0] & 15 > 13 || (body[0] >> 4) & 3 == 3 {
            param_reject(reply, 0x14, 0x0f);
        } else if self.pend_map.active != 0
            || self.pend_param.active != 0
            || (self.proc.request_pending != 0 && self.proc.request.opcode == 0x20)
        {
            param_reject(reply, 0x14, 0x19);
        } else if self.hopmap_choose(body[1].into(), self.last_k, &mut map, &mut instant) != 0 {
            param_reject(reply, 0x14, 0x0f);
        } else if self.hopmap_update(&map, instant) != 0 {
            param_reject(reply, 0x14, 0x19);
        }
        1
    }
    fn param_answer_choose(
        &self,
        answer: &super::procedure::ParamRequest,
        p: &mut ParamUpdate,
    ) -> i32 {
        let asked = &self.proc.local.param;
        if answer.period_min < asked.period_min
            || answer.period_max > asked.period_max
            || answer.period_min > answer.period_max
            || answer.latency_groups != asked.latency_groups
            || answer.timeout_10ms != asked.timeout_10ms
            || answer.slice_length != asked.slice_length
            || answer.slice_count != asked.slice_count
        {
            return -1;
        }
        for period in answer.period_min..=answer.period_max {
            if (asked.preferred_unit != 0 && !period.is_multiple_of(asked.preferred_unit.into()))
                || (answer.preferred_unit != 0
                    && !period.is_multiple_of(answer.preferred_unit.into()))
            {
                continue;
            }
            let r = super::procedure::ParamRequest {
                period_min: period,
                period_max: period,
                ..*answer
            };
            if self.param_choose(&r, self.last_k, p) == 0 {
                return 0;
            }
        }
        -1
    }
    fn take_param_request(
        &mut self,
        op: u16,
        data: &[u8],
        reply: &mut super::procedure::Reply,
    ) -> u32 {
        let Some(r) = super::procedure::ParamRequest::parse(op, data) else {
            return 0;
        };
        let mut p = ParamUpdate::default();
        self.proc.peer.param = r;
        self.proc.last.peer = self.proc.peer;
        if op == 0x21 {
            if self.proc.request_pending == 0
                || self.proc.request.opcode != 0x20
                || self.proc.request.phase != 2
            {
                self.proc.n_consumed = self.proc.n_consumed.wrapping_add(1);
                return 0;
            }
            let accepted = self.pend_param.active == 0
                && self.pend_map.active == 0
                && self.param_answer_choose(&r, &mut p) == 0
                && self.param_update(&p) == 0;
            self.proc.request_finish(
                if accepted { 1 } else { 2 },
                self.last_k,
                if accepted { 0 } else { 0x0f },
            );
            if !accepted {
                self.proc.n_consumed = self.proc.n_consumed.wrapping_add(1);
            }
            return u32::from(accepted);
        }
        if self.pend_param.active != 0
            || self.pend_map.active != 0
            || self.phy_pending != 0
            || (self.role == 0
                && self.proc.request_pending != 0
                && self.proc.request.opcode == 0x20)
        {
            param_reject(reply, op, 0x19);
        } else if self.param_choose(&r, self.last_k, &mut p) != 0 {
            param_reject(reply, op, 0x0f);
        } else if self.role == 0 {
            if self.param_update(&p) != 0 {
                param_reject(reply, op, 0x19);
            }
        } else {
            reply.len = r.build(0x21, &mut reply.data) as u8;
        }
        1
    }
    fn t_take_ctrl(&mut self, data: Option<&[u8]>, n: usize, reply: &mut super::procedure::Reply) {
        if let Some((p, parsed)) = data.and_then(ParamUpdate::parse) {
            let k_ref = if parsed {
                self.ref_event(p.ref_slot)
            } else {
                -1
            };
            if parsed && p.ref_slot <= clock::SLOT_MASK && k_ref >= 0 && k_ref <= self.last_k {
                self.go_down(0xf0);
            } else if !parsed
                || k_ref < 0
                || !self.param_values_valid(&p)
                || self.pend_param.active != 0
                || self.pend_map.active != 0
                || self.phy_pending != 0
            {
                param_reject(reply, 0x3a, 0x0f);
            } else {
                self.pend_param = PendingParam {
                    active: 1,
                    k_ref,
                    p,
                    ..PendingParam::default()
                };
                if self.proc.request_pending != 0 && self.proc.request.opcode == 0x20 {
                    self.proc.peer.param = super::procedure::ParamRequest {
                        period_min: p.period_slots,
                        period_max: p.period_slots,
                        latency_groups: p.latency_groups,
                        timeout_10ms: p.timeout_10ms,
                        ref_slot: p.ref_slot,
                        offsets: [p.offset_slots, 0, 0, 0, 0, 0],
                        ..super::procedure::ParamRequest::default()
                    };
                    self.proc.last.peer = self.proc.peer;
                    self.proc.request_finish(1, self.last_k, 0);
                }
            }
            return;
        }
        if self.reply_profile_enabled != 0 {
            let Some(d) = data.filter(|d| d.len() >= 3 && n == usize::from(d[2]) + 3) else {
                self.go_down(0xf1);
                return;
            };
            let op = u16::from_le_bytes([d[0], d[1]]);
            if !matches!(op, 0x13 | 0x3a)
                && !(matches!(op, 0xa | 0xb) && d[2] == 10)
                && !(op == 0xd && d[2] == 5)
            {
                self.go_down(0xf1);
                return;
            }
            if op == 0x3a && ParamUpdate::parse(d).is_none_or(|(_, valid)| !valid) {
                self.go_down(0xf1);
                return;
            }
        }
        if let Some((map, instant)) = data.and_then(super::control::hopmap_parse) {
            let next = self.event(self.last_k + 1);
            if clock::hop_map_used(&map, &mut [0; 76]) < 2
                || instant > clock::SLOT_MASK
                || (self.reply_profile_enabled != 0 && !self.map_group_aligned(instant))
            {
                param_reject(reply, 0x13, 0x0f);
            } else if self.pend_param.active != 0
                || self.pend_map.active != 0
                || self.phy_pending != 0
            {
                param_reject(reply, 0x13, 0x19);
            } else if !after_eq(instant, next.slot) {
                self.go_down(0xf0);
            } else {
                self.pend_map = PendingMap {
                    active: 1,
                    k_sent: -1,
                    k_acked: -1,
                    instant,
                    map,
                    ..PendingMap::default()
                };
            }
        }
    }
    /// Payload may be a snapshot; returned delivery pointer remains the caller's RX buffer.
    pub fn on_rx(
        &mut self,
        rx: &Rx,
        payload: Option<&[u8]>,
        out: &mut RxOutput,
        external_eq: fn(*const u8, &[u8]) -> bool,
    ) {
        *out = RxOutput::default();
        if self.have_event == 0 || self.down != 0 {
            return;
        }
        if rx.kind == 0 || rx.kind == 1 || rx.lmac_valid == 0 {
            self.n_miss = self.n_miss.wrapping_add(1);
            if self.local_order == 1 {
                self.rx_hdr_ok = 0;
                self.reply_gate.fail(self.last_k, self.last_k);
            }
            return;
        }
        if self.local_order == 1 {
            if self.reply_gate.receive(self.last_k, self.last_k, true) != 0 {
                return;
            }
            self.rx_hdr_ok = 1;
        }
        self.last_valid_ns = self.last_t_ns;
        let was_disc = self.arq.has_cur != 0 && self.cur.is_disc != 0;
        let disc_reason = self.cur.reason;
        let old_sn = self.arq.tx_sn;
        self.arq.tx_sn = rx.lmac_bits & 1;
        self.arq.rx_nesn = (rx.lmac_bits >> 1) & 1;
        if rx.lmac_acked != 0 {
            self.arq.has_cur = 0;
            self.tx_state = 4;
            out.acked = 1;
            out.acked_sn = old_sn;
            self.n_ack = self.n_ack.wrapping_add(1);
            if self.cur.is_proc != 0 {
                self.proc.n_ack = self.proc.n_ack.wrapping_add(1);
            }
            if self.current_map_pdu(external_eq) {
                self.pend_map.acked = 1;
                self.pend_map.k_acked = self.last_k;
            }
            if self.pend_param.active != 0 && self.role == 0 && self.cur.is_proc != 0 {
                let mut indication = [0; 20];
                let n = self.pend_param.p.build(&mut indication);
                if n != 0
                    && usize::from(self.cur.len) == n
                    && self.cur_matches(&indication[..n], external_eq)
                {
                    self.pend_param.acked = 1;
                }
            }
            if was_disc {
                self.go_down(disc_reason);
                out.went_down = 1;
                return;
            }
        }
        if rx.empty != 0 {
            return;
        }
        if rx.kind == 2 {
            out.badbody = 1;
            self.n_badbody = self.n_badbody.wrapping_add(1);
            return;
        }
        if rx.lmac_bits & 8 != 0 {
            out.dup = 1;
            self.n_dup = self.n_dup.wrapping_add(1);
            return;
        }
        if rx.lmac_bits & 4 == 0 {
            return;
        }
        out.deliver = 1;
        out.data = rx.data;
        out.len = rx.len;
        out.ptype = rx.ptype;
        self.n_deliver = self.n_deliver.wrapping_add(1);
        if rx.ptype != 3 {
            return;
        }
        self.local_values();
        let queued_before = self.proc.n_queued;
        let mut response = super::procedure::Reply::default();
        let mut action = self.proc.on_rx(
            self.role,
            self.phy_indications != 0,
            payload,
            rx.len.into(),
            self.last_k,
            &mut response,
        );
        if action == 4 {
            action =
                self.take_param_request(self.proc.last.opcode, payload.unwrap(), &mut response);
            self.proc.last.action = action;
        } else if action == super::procedure::LINK_PHY {
            action = self.take_phy_indication(payload.unwrap(), &mut response);
            self.proc.last.action = action;
        } else if action == 5 {
            action = self.take_min_channels(&payload.unwrap()[3..], &mut response);
            self.proc.last.action = action;
        } else if action == 3 {
            if let Some((_, reason)) = payload.and_then(super::control::disconnect_parse) {
                self.go_down(reason);
                self.reply_once = i32::from(self.local_order == 1);
            } else if self.role == 1 {
                self.t_take_ctrl(payload, rx.len.into(), &mut response);
                if response.len != 0 {
                    action = 1;
                    self.proc.last.action = 1;
                }
            }
        } else if action == 0
            && self.role == 0
            && self.proc.last.opcode == 3
            && self.proc.have_reject != 0
        {
            if self.proc.rejected_type == 0x3a && self.pend_param.active != 0 {
                self.pend_param.active = 0;
            } else if self.proc.rejected_type == 0x13 {
                self.pend_map.active = 0;
            }
        }
        if response.len != 0 {
            if response.data[0] == 3 && response.data[1] == 0 && response.len == 6 {
                self.proc.last.rejected_opcode =
                    u16::from_le_bytes([response.data[3], response.data[4]]);
                self.proc.last.reject_reason = response.data[5];
            }
            if self.enqueue_ctrl(&response.data[..usize::from(response.len)], false, 0) != 0 {
                self.proc.n_queue_failed = self.proc.n_queue_failed.wrapping_add(1);
                self.proc.last.queue_error = -1;
                self.proc.last.action = 0;
                if !matches!(
                    self.proc.last.opcode,
                    0x20 | 0x21 | 0x3a | 0x13 | 0x14 | 0x17 | 0x18 | 0x19
                ) {
                    self.go_down(6);
                }
            } else {
                self.mark_proc(0);
                if action == 2 {
                    self.proc.n_unknown = self.proc.n_unknown.wrapping_add(1);
                }
            }
        }
        if self.reply_backend == 1 && self.local_order == 1 {
            self.cq_deferred = self
                .cq_deferred
                .wrapping_add(self.proc.n_queued.wrapping_sub(queued_before));
        }
        out.ctrl = self.proc.last;
        out.went_down = self.down;
    }
    fn go_down(&mut self, reason: u8) {
        self.down = 1;
        self.down_reason = reason;
    }
    fn apply_param(&mut self, tx: &mut Tx) {
        let p = self.pend_param.p;
        if self.reply_profile_enabled != 0 {
            if !self.profile_update_valid(&p) {
                self.pend_param.active = 0;
                self.go_down(0xf1);
                return;
            }
            self.reply_profile = self.updated_profile(&p);
        }
        let ev = self.event(self.pend_param.k_ref);
        let slot_us = super::profile::sched_slot_us(p.sched_slot);
        self.s.t0_ns = ev.t_ns + i64::from(p.offset_slots) * self.s.slot_ns;
        self.s.base_slot = if slot_us == 125 {
            p.ref_slot.wrapping_add(p.offset_slots.into()) & clock::SLOT_MASK
        } else {
            0
        };
        self.s.period_slots = p.period_slots.into();
        self.s.slot_ns = i64::from(slot_us) * 1000;
        self.s.intra_gap_ns = i64::from(p.intra_gap_us) * 1000;
        self.s.timeout_ms = u32::from(p.timeout_10ms) * 10;
        self.config_generation = self.config_generation.wrapping_add(1);
        self.k_first = self.pend_param.k_ref + 1;
        self.pend_param.active = 0;
        if tx.n_apply < 4 {
            tx.apply[tx.n_apply as usize] = Apply {
                what: 1,
                k: self.k_first,
            };
            tx.n_apply += 1;
        }
    }
    fn select_event(&mut self, not_before: i64, tx: &mut Tx) {
        let mut k = self.last_k + 1;
        loop {
            if self.pend_param.active != 0 && k > self.pend_param.k_ref {
                self.apply_param(tx);
            }
            if self.down != 0 {
                tx.down = 1;
                return;
            }
            if self.pend_param.active == 0 && self.pend_map.active == 0 && k >= self.k_first {
                let span = i64::from(self.s.period_slots) * self.s.slot_ns;
                let d = not_before - (self.s.t0_ns - clock::PREAMBLE_NS);
                if d > 0 {
                    k = k.max(self.k_first + (d + span - 1) / span);
                }
            }
            tx.ev = self.event(k);
            if self.phy_pending != 0 && after_eq(tx.ev.slot, self.phy_instant) {
                let p = self.phy_profile(self.phy_fields);
                self.reply_profile = p;
                self.s.frame_type = p.first_frame_type;
                self.s.first_bw = p.first_bw;
                self.s.first_pilot = p.first_pilot;
                self.s.sync32 = clock::connection_sync32(p.first_lid, p.first_frame_type);
                self.phy_pending = 0;
                self.config_generation = self.config_generation.wrapping_add(1);
                tx.apply[tx.n_apply as usize] = Apply { what: 3, k };
                tx.n_apply += 1;
                tx.ev = self.event(k);
            }
            if self.pending_map_applies(tx.ev.slot) {
                self.s.n_used = clock::hop_map_used(&self.pend_map.map, &mut self.s.used);
                if self.reply_profile_enabled != 0 {
                    self.reply_profile.hop_map[..10].copy_from_slice(&self.pend_map.map);
                }
                self.pend_map.active = 0;
                self.config_generation = self.config_generation.wrapping_add(1);
                if tx.n_apply < 4 {
                    tx.apply[tx.n_apply as usize] = Apply { what: 2, k };
                    tx.n_apply += 1;
                }
                tx.ev = self.event(k);
            }
            if tx.ev.t_ns - clock::PREAMBLE_NS >= not_before {
                break;
            }
            k += 1;
        }
        tx.k = k;
    }
    pub fn event_prepare(&mut self, now: i64, lead: i64, tx: &mut Tx) -> i32 {
        *tx = Tx::default();
        if self.tx_state == 2 {
            return 1;
        }
        if self.down != 0 {
            tx.down = 1;
            return 1;
        }
        self.select_event(now + lead, tx);
        if self.proc.request_tick(tx.k, tx.ev.t_ns) != 0 {
            tx.request = self.proc.request;
        }
        if self.down != 0 {
            return 1;
        }
        if tx.ev.t_ns - self.last_valid_ns > i64::from(self.s.timeout_ms) * 1_000_000 {
            self.go_down(7);
            tx.down = 1;
            return 1;
        }
        self.last_k = tx.k;
        self.last_t_ns = tx.ev.t_ns;
        self.have_event = 1;
        self.rx_hdr_ok = 0;
        self.cq_deferred = 0;
        self.tx_state = 0;
        tx.connection_id = self.connection_id;
        tx.owner = core::ptr::from_ref(self);
        tx.config_generation = self.config_generation;
        if self.local_order == 1 && self.reply_gate.begin(tx.k, tx.k) != 0 {
            return 1;
        }
        0
    }
    pub fn event_cancel(&mut self) {
        self.tx_state = 5;
        self.rx_hdr_ok = 0;
        self.reply_gate.fail(self.last_k, self.last_k);
    }
    pub fn tx_authorize(&mut self, tx: &Tx, now: i64, target: i64, end: i64) -> i32 {
        if tx.connection_id != self.connection_id
            || !core::ptr::eq(tx.owner, self)
            || self.have_event == 0
            || (self.down != 0 && self.reply_once == 0)
            || self.tx_state != 1
            || tx.k != self.last_k
            || tx.config_generation != self.config_generation
            || now > target
            || target < tx.ev.t_ns - clock::PREAMBLE_NS
            || end <= target
        {
            return -1;
        }
        let ev = self.event(self.last_k);
        if tx.ev.t_ns != ev.t_ns || tx.ev.slot != ev.slot || tx.ev.phys != ev.phys {
            return -1;
        }
        let first = self.local_order == 0;
        if tx.source != u32::from(!first) || (!first && self.rx_hdr_ok == 0) {
            return -1;
        }
        let span = if self.reply_profile_enabled != 0 {
            self.event_grant_ns(tx.k)
        } else {
            i64::from(self.s.period_slots) * self.s.slot_ns
        };
        let td = self.direction(true);
        if (self.reply_profile_enabled != 0 || self.proc.have_length != 0)
            && tx.wire_length() > td.pdu_max.into()
        {
            return -1;
        }
        if end - target
            < admission::connection_air_ns(
                tx.wire_length(),
                tx.empty != 0,
                self.reply_profile.first_bw,
                self.reply_profile.first_frame_type,
                self.reply_profile.first_pilot == 0,
            ) + 2000
            || (first && target != tx.ev.t_ns - clock::PREAMBLE_NS)
            || end > tx.ev.t_ns - clock::PREAMBLE_NS + span
        {
            return -1;
        }
        self.tx_state = 2;
        0
    }
    fn cur_matches(&self, expected: &[u8], external_eq: fn(*const u8, &[u8]) -> bool) -> bool {
        if self.cur.data.is_null() {
            self.cur.inl[..expected.len()] == *expected
        } else {
            external_eq(self.cur.data, expected)
        }
    }
    fn current_map_pdu(&self, external_eq: fn(*const u8, &[u8]) -> bool) -> bool {
        let mut data = [0; 17];
        super::control::hopmap_build(&self.pend_map.map, self.pend_map.instant, &mut data);
        self.role == 0
            && self.pend_map.active != 0
            && self.cur.is_proc != 0
            && self.cur.len == 17
            && self.cur_matches(&data, external_eq)
    }
    fn map_sent(&mut self, k: i64, external_eq: fn(*const u8, &[u8]) -> bool) {
        if self.current_map_pdu(external_eq) && self.pend_map.k_sent < 0 {
            self.pend_map.k_sent = k;
        }
    }
    // GB/T 46803.2 §7.2.1.2: retain pending data (including CMTC)
    // during security start. The handshake shares this FIFO, so select its
    // next control PDU without changing the order of the deferred SDUs.
    fn next_payload(&mut self) -> Option<Pdu> {
        if self.q_len == 0 {
            return None;
        }
        let mask = self.q.len() - 1;
        let head = self.q_head as usize;
        let offset = if self.proc.crypto_window != 0 {
            (0..self.q_len as usize).find(|i| self.q[(head + i) & mask].ptype == 3)?
        } else {
            0
        };
        let p = self.q[(head + offset) & mask];
        for i in (1..=offset).rev() {
            self.q[(head + i) & mask] = self.q[(head + i - 1) & mask];
        }
        self.q_head = ((head + 1) & mask) as u32;
        self.q_len -= 1;
        Some(p)
    }
    fn build_frame(&mut self, tx: &mut Tx, external_eq: fn(*const u8, &[u8]) -> bool) {
        tx.mic_bytes = 0;
        let ctrl_ready = self.cq_len > self.cq_deferred
            && !(self.proc.crypto_window != 0 && self.cq[self.cq_head as usize].is_proc != 0);
        if self.arq.has_cur == 0 && ctrl_ready {
            self.cur = self.cq[self.cq_head as usize];
            self.cq_head = (self.cq_head + 1) % 32;
            self.cq_len -= 1;
            self.arq.has_cur = 1;
            self.cur_sent = 0;
        } else if self.arq.has_cur == 0
            && let Some(payload) = self.next_payload()
        {
            self.cur = payload;
            self.arq.has_cur = 1;
            self.cur_sent = 0;
        }
        if self.arq.has_cur != 0 && !(self.proc.crypto_window != 0 && self.cur.is_proc != 0) {
            tx.ptype = self.cur.ptype;
            tx.empty = 0;
            tx.sn = self.arq.tx_sn;
            tx.data = if self.cur.data.is_null() {
                self.cur.inl.as_ptr()
            } else {
                self.cur.data
            };
            tx.len = self.cur.len;
            tx.retx = i32::from(self.cur_sent > 0);
            if self.reply_backend != 1 {
                self.map_sent(tx.k, external_eq);
                if tx.retx != 0 {
                    self.n_retx = self.n_retx.wrapping_add(1);
                } else if self.cur.is_proc != 0 {
                    self.proc.n_fresh = self.proc.n_fresh.wrapping_add(1);
                }
                if self
                    .proc
                    .request_sent(self.cur.request_id, tx.k, tx.ev.t_ns)
                    != 0
                {
                    tx.request = self.proc.request;
                }
                self.cur_sent = self.cur_sent.wrapping_add(1);
            }
        } else {
            tx.ptype = 0;
            tx.empty = 1;
            tx.sn = 0;
            tx.data = core::ptr::null();
            tx.len = 0;
        }
        tx.nesn = self.arq.rx_nesn;
        tx.flow = u8::from(self.q_len + self.cq_len - self.cq_deferred > 0);
        tx.connection_id = self.connection_id;
        tx.owner = core::ptr::from_ref(self);
        tx.config_generation = self.config_generation;
        tx.source = u32::from(self.local_order != 0);
        self.tx_state = 1;
        if self.reply_backend != 1 {
            self.n_tx = self.n_tx.wrapping_add(1);
        }
    }
    pub fn g_prepare(
        &mut self,
        now: i64,
        lead: i64,
        tx: &mut Tx,
        external_eq: fn(*const u8, &[u8]) -> bool,
    ) -> i32 {
        if self.role != 0 || self.local_order != 0 || self.event_prepare(now, lead, tx) != 0 {
            return 1;
        }
        self.build_frame(tx, external_eq);
        self.last_k = tx.k;
        self.last_t_ns = tx.ev.t_ns;
        self.have_event = 1;
        0
    }
    pub fn first_tx_prepare(
        &mut self,
        tx: &mut Tx,
        external_eq: fn(*const u8, &[u8]) -> bool,
    ) -> i32 {
        if !core::ptr::eq(tx.owner, self)
            || tx.connection_id != self.connection_id
            || self.down != 0
            || self.have_event == 0
            || self.local_order != 0
            || self.tx_state != 0
            || tx.k != self.last_k
            || tx.config_generation != self.config_generation
        {
            return 1;
        }
        self.build_frame(tx, external_eq);
        0
    }
    pub fn tx_complete(&mut self, tx: &Tx, external_eq: fn(*const u8, &[u8]) -> bool) -> i32 {
        if tx.connection_id != self.connection_id
            || !core::ptr::eq(tx.owner, self)
            || self.tx_state != 2
            || tx.k != self.last_k
            || tx.config_generation != self.config_generation
        {
            return -1;
        }
        self.tx_state = 3;
        if tx.empty == 0 {
            self.map_sent(tx.k, external_eq);
            if self.cur_sent != 0 {
                self.n_retx = self.n_retx.wrapping_add(1);
            } else if self.cur.is_proc != 0 {
                self.proc.n_fresh = self.proc.n_fresh.wrapping_add(1);
            }
            self.proc
                .request_sent(self.cur.request_id, tx.k, tx.ev.t_ns);
            self.cur_sent = self.cur_sent.wrapping_add(1);
        }
        self.n_tx = self.n_tx.wrapping_add(1);
        self.reply_once = 0;
        0
    }
    pub fn lmac_second_prepare(
        &mut self,
        tx: &mut Tx,
        external_eq: fn(*const u8, &[u8]) -> bool,
    ) -> i32 {
        if self.local_order != 1
            || self.reply_backend != 1
            || self.have_event == 0
            || self.tx_state != 0
        {
            return -1;
        }
        *tx = Tx::default();
        tx.k = self.last_k;
        tx.ev = self.event(self.last_k);
        self.build_frame(tx, external_eq);
        let rd = self.direction(false);
        self.reply_budget(rd.pdu_max.into(), 0, tx.wire_length(), tx.empty.into())
    }
    pub fn lmac_second_complete(
        &mut self,
        offered: &Tx,
        rx: &RxOutput,
        external_eq: fn(*const u8, &[u8]) -> bool,
    ) -> i32 {
        self.lmac_second_complete_with_next(offered, rx, false, external_eq)
    }

    pub fn lmac_second_complete_with_next(
        &mut self,
        offered: &Tx,
        rx: &RxOutput,
        selected_next: bool,
        external_eq: fn(*const u8, &[u8]) -> bool,
    ) -> i32 {
        if self.local_order != 1
            || self.rx_hdr_ok == 0
            || !core::ptr::eq(offered.owner, self)
            || offered.connection_id != self.connection_id
            || offered.config_generation != self.config_generation
            || offered.k != self.last_k
            || (selected_next && (rx.acked == 0 || self.arq.has_cur == 0))
            || self.reply_gate.take(self.last_k, self.last_k) != 0
        {
            return -1;
        }
        let mut actual = *offered;
        if rx.acked != 0 && !selected_next {
            actual.empty = 1;
            actual.len = 0;
            actual.mic_bytes = 0;
            actual.data = core::ptr::null();
        }
        self.tx_state = 2;
        self.tx_complete(&actual, external_eq)
    }

    pub fn promote_lmac_data(&mut self, next: Pdu) -> bool {
        if self.arq.has_cur != 0
            || self.q_len == 0
            || self.q[self.q_head as usize].data != next.data
            || self.q[self.q_head as usize].len != next.len
        {
            return false;
        }
        self.cur = next;
        self.cur_sent = 0;
        self.arq.has_cur = 1;
        self.q_head = (self.q_head + 1) % 1024;
        self.q_len -= 1;
        true
    }
    pub fn local_values(&mut self) {
        let rx = self.profile_direction(false);
        let tx = self.profile_direction(true);
        let v = &mut self.proc.local.length;
        v.rx_bytes = if self.reply_profile_enabled != 0 {
            rx.pdu_max
        } else {
            2047
        }
        .clamp(31, 2047);
        v.tx_bytes = if self.reply_profile_enabled != 0 {
            tx.pdu_max
        } else {
            2047
        }
        .clamp(31, 2047);
        let p = &self.reply_profile;
        let airtime = |bytes: u16, first: bool| {
            let (bw, format, pilot) = if first {
                (p.first_bw, p.first_frame_type, p.first_pilot)
            } else {
                (p.second_bw, p.second_frame_type, p.second_pilot)
            };
            let ns = admission::connection_air_ns(
                bytes.into(),
                false,
                if format == 1 { bw } else { 0 },
                format,
                pilot == 0,
            );
            ((ns + 999) / 1000).clamp(346, 65535) as u16
        };
        v.rx_time_us = airtime(v.rx_bytes, self.local_order == 1);
        v.tx_time_us = airtime(v.tx_bytes, self.local_order == 0);
        self.proc.effective();
        let p = &self.reply_profile;
        self.proc.local.power.phy = if self.reply_profile_enabled == 0 {
            0xc0
        } else if self.local_order == 0 {
            p.first_frame_type | (p.first_bw << 4) | (p.first_pilot << 6)
        } else {
            p.second_frame_type | (p.second_bw << 4) | (p.second_pilot << 6)
        };
    }
    pub fn enqueue_ctrl(&mut self, data: &[u8], disc: bool, reason: u8) -> i32 {
        if self.cq_len >= 32 {
            return -1;
        }
        let mut p = Pdu {
            len: data.len() as u16,
            ptype: 3,
            is_disc: u8::from(disc),
            reason,
            ..Pdu::default()
        };
        p.inl[..data.len()].copy_from_slice(data);
        self.cq[((self.cq_head + self.cq_len) % 32) as usize] = p;
        self.cq_len += 1;
        0
    }
    fn mark_proc(&mut self, request_id: u32) {
        let p = &mut self.cq[((self.cq_head + self.cq_len - 1) % 32) as usize];
        p.is_proc = 1;
        p.request_id = request_id;
        self.proc.n_queued = self.proc.n_queued.wrapping_add(1);
    }
    /// Build a local envelope only for the compact symmetric 2047-byte offer.
    /// The access profile and control PDUs keep the original short budget.
    pub fn long_tx_profile(&self, wire: u16, receive: u8) -> Result<TxIndication, i32> {
        if self.role != 1
            || self.local_order != 1
            || self.compact_grants == [0; 2]
            || self.phy_pending != 0
            || self.pend_param.active != 0
            || self.pend_map.active != 0
            || self.reply_profile.first_pdu_max > 255
            || !(256..=1524).contains(&wire)
        {
            return Err(admission::STATE);
        }
        let mut p = self.reply_profile;
        // GB/T 46803.2 tables 39–42 count the four MIC octets in each
        // direction. Never expand the original receiver or change FT1.
        if receive != 0 {
            if receive < 31 || u16::from(receive) > p.first_pdu_max || p.first_pilot != 2 {
                return Err(admission::PDU);
            }
            p.first_pdu_max = u16::from(receive);
        }
        p.second_pdu_max = wire;
        // Keep a full base slot after the TX even when the compact
        // proposal omits the inter-event gap. Budget two extra PSK symbols
        // before rounding. Neither operation changes the negotiated gaps.
        let slots = |bytes: u16, gap: u16, pilot4: bool| {
            let ns = admission::connection_air_ns(bytes.into(), false, 2, 1, pilot4)
                + i64::from(gap) * 1000
                + 500;
            ((ns - 1) / clock::BASE_SLOT_NS) as u16
        };
        p.first_max_time_offset = slots(p.first_pdu_max, p.intra_event_gap_us, p.first_pilot == 0);
        p.second_max_time_offset = slots(wire, p.inter_event_gap_us.max(125), false);
        admission::extended_budget(
            &p,
            self.reply_backend,
            p.first_pdu_max.into(),
            0,
            wire.into(),
            0,
        )?;
        Ok(p)
    }

    /// A new LENGTH exchange is mandatory even when the peer already
    /// supplied a large RX limit while the short FT1 envelope was active.
    pub fn request_long_tx(&mut self, wire: u16, receive: u8) -> Result<u32, i32> {
        self.long_tx_profile(wire, receive)?;
        if !self.idle() || self.down != 0 || self.proc.request_timeout_ns <= 0 {
            return Err(admission::STATE);
        }
        self.local_values();
        let old = self.proc.local.length;
        self.proc.local.length = old.with_ft2_limits(wire, receive);
        let rc = self.queue_request(0xe);
        self.proc.local.length = old;
        if rc != 0 {
            return Err(admission::STATE);
        }
        self.proc.request.ft2_tx_wire = wire;
        self.proc.request.ft2_rx_wire = receive;
        Ok(self.proc.request.id)
    }

    pub fn confirm_long_tx(&mut self, id: u32, wire: u16) -> Result<(), i32> {
        if !self.proc.length_answered(id)
            || self.proc.request.ft2_tx_wire != wire
            || self.down != 0
            || !self.idle()
        {
            return Err(admission::STATE);
        }
        for peer in [self.proc.request.peer.length, self.proc.peer.length] {
            if !(wire..=2047).contains(&peer.rx_bytes)
                || peer.rx_time_us < admission::ft2_tx_us(wire)
                || !(31..=2047).contains(&peer.tx_bytes)
                || peer.tx_time_us < 346
            {
                return Err(admission::PDU);
            }
        }
        self.reply_profile = self.long_tx_profile(wire, self.proc.request.ft2_rx_wire)?;
        self.local_values();
        self.config_generation = self.config_generation.wrapping_add(1);
        Ok(())
    }

    pub fn ll_request(&mut self, op: u16) -> i32 {
        if self.down != 0
            || self.proc.request_pending != 0
            || self.proc.request_timeout_ns <= 0
            || !matches!(op, 0xa | 0xd | 0xe | 0x19)
        {
            return -1;
        }
        self.local_values();
        self.queue_request(op)
    }
    fn queue_request(&mut self, op: u16) -> i32 {
        let mut request = super::procedure::Reply::default();
        if self.proc.build(op, &mut request) != 0
            || self.enqueue_ctrl(&request.data[..usize::from(request.len)], false, 0) != 0
        {
            return -1;
        }
        self.proc.request_start(op);
        self.mark_proc(self.proc.request.id);
        0
    }
    pub fn param_request(&mut self, p: &super::procedure::ParamRequest) -> i32 {
        let mut chosen = ParamUpdate::default();
        if self.down != 0
            || self.proc.request_pending != 0
            || self.proc.request_timeout_ns <= 0
            || self.pend_param.active != 0
            || self.pend_map.active != 0
            || self.param_choose(p, self.last_k + 1, &mut chosen) != 0
        {
            return -1;
        }
        let mut data = [0; 30];
        let n = p.build(0x20, &mut data);
        if n == 0 || self.enqueue_ctrl(&data[..n], false, 0) != 0 {
            return -1;
        }
        self.proc.request_start(0x20);
        self.proc.request.response_opcode = if self.role == 0 { 0x21 } else { 0x3a };
        self.proc.local.param = *p;
        self.mark_proc(self.proc.request.id);
        0
    }
    pub fn hopmap_update(&mut self, map: &[u8; 10], instant: u32) -> i32 {
        if self.down != 0
            || self.role != 0
            || self.pend_map.active != 0
            || self.pend_param.active != 0
            || instant > clock::SLOT_MASK
            || (self.reply_profile_enabled != 0 && !self.map_future_aligned(instant))
        {
            return -1;
        }
        if clock::hop_map_used(map, &mut [0; 76]) < 2 {
            return -1;
        }
        if !after_eq(instant, self.event(self.last_k + 1).slot) {
            return -1;
        }
        let mut data = [0; 30];
        let n = super::control::hopmap_build(map, instant, &mut data);
        if n == 0 || self.enqueue_ctrl(&data[..n], false, 0) != 0 {
            return -1;
        }
        self.mark_proc(0);
        self.pend_map = PendingMap {
            active: 1,
            k_sent: -1,
            k_acked: -1,
            instant,
            map: *map,
            ..PendingMap::default()
        };
        0
    }
    pub fn param_update(&mut self, p: &ParamUpdate) -> i32 {
        if !self.param_values_valid(p)
            || self.down != 0
            || self.role != 0
            || self.pend_param.active != 0
            || self.pend_map.active != 0
        {
            return -1;
        }
        let k_ref = self.ref_event(p.ref_slot);
        if k_ref < 0 || k_ref <= self.last_k {
            return -1;
        }
        let mut data = [0; 30];
        let n = p.build(&mut data);
        if n == 0 || self.enqueue_ctrl(&data[..n], false, 0) != 0 {
            return -1;
        }
        self.mark_proc(0);
        self.pend_param = PendingParam {
            active: 1,
            acked: 0,
            k_ref,
            p: *p,
        };
        0
    }
    pub fn disconnect(&mut self, reason: u8) -> i32 {
        let mut data = [0; 7];
        let n = super::control::disconnect_build(self.s.lid, reason, &mut data);
        self.enqueue_ctrl(&data[..n], true, reason)
    }
    pub fn updated_profile(&self, p: &ParamUpdate) -> TxIndication {
        let mut c = self.reply_profile;
        c.group_period_slots = p.period_slots;
        c.intra_event_gap_us = p.intra_gap_us;
        c.inter_event_gap_us = p.inter_gap_us;
        c.latency_groups = p.latency_groups;
        c.timeout_10ms = p.timeout_10ms;
        c.sched_slot = p.sched_slot;
        c.first_second = p.first_second;
        c.base_slot = p.ref_slot.wrapping_add(p.offset_slots.into()) & clock::SLOT_MASK;
        self.bound_compact_grants(p, &mut c);
        c
    }

    fn bound_compact_grants(&self, p: &ParamUpdate, profile: &mut TxIndication) {
        let current = &self.reply_profile;
        let current_grants = [
            current.first_max_time_offset,
            current.second_max_time_offset,
        ];
        if self.compact_grants != [0; 2]
            && profile.first_frame_type == 1
            && (p.period_slots < current.group_period_slots
                || i64::from(p.offset_slots) * self.s.slot_ns < Self::grant_ns(current)
                || current_grants != self.compact_grants)
            && let Some((first, second)) = super::access_policy::directional_offsets(profile)
        {
            profile.first_max_time_offset = self.compact_grants[0].min(first);
            profile.second_max_time_offset = self.compact_grants[1].min(second);
        }
    }

    fn grant_ns(profile: &TxIndication) -> i64 {
        (i64::from(profile.first_max_time_offset) + i64::from(profile.second_max_time_offset) + 2)
            * clock::BASE_SLOT_NS
    }

    /// Reserve the old PHY and gaps through the reference event.
    pub fn event_grant_ns(&self, k: i64) -> i64 {
        if self.pend_param.active != 0 && self.pend_param.k_ref == k {
            let mut profile = self.reply_profile;
            self.bound_compact_grants(&self.pend_param.p, &mut profile);
            return Self::grant_ns(&profile);
        }
        Self::grant_ns(&self.reply_profile)
    }

    pub fn profile_update_valid(&self, p: &ParamUpdate) -> bool {
        if p.ref_slot > clock::SLOT_MASK || p.first_second != self.reply_profile.first_second {
            return false;
        }
        let mut old = self.reply_profile;
        self.bound_compact_grants(p, &mut old);
        let Ok((_, tail)) = admission::budget(
            &old,
            self.reply_backend,
            old.first_pdu_max.into(),
            0,
            old.second_pdu_max.into(),
            0,
        ) else {
            return false;
        };
        let budget = Self::grant_ns(&old).max(tail + i64::from(old.inter_event_gap_us) * 1000);
        admission::admit(&self.updated_profile(p), self.reply_backend) == 0
            && i64::from(p.offset_slots) * self.s.slot_ns >= budget
    }
    pub fn param_values_valid(&self, p: &ParamUpdate) -> bool {
        p.offset_slots != 0
            && p.period_slots != 0
            && p.sched_slot <= 4
            && p.first_second <= 1
            && p.ref_slot <= clock::SLOT_MASK
            && (self.reply_profile_enabled == 0 || self.profile_update_valid(p))
    }
    pub fn ref_event(&self, slot: u32) -> i64 {
        let d = slot.wrapping_sub(self.s.base_slot) & clock::SLOT_MASK;
        if self.s.period_slots == 0 || !d.is_multiple_of(self.s.period_slots) {
            -1
        } else {
            self.k_first + i64::from(d / self.s.period_slots)
        }
    }
    pub fn map_group_aligned(&self, instant: u32) -> bool {
        if self.s.period_slots == 0
            || self.s.slot_ns != clock::BASE_SLOT_NS
            || instant > clock::SLOT_MASK
        {
            return false;
        }
        let ev = self.event(self.last_k.max(0));
        signed_slot_delta(instant, ev.slot) % i64::from(self.s.period_slots) == 0
    }
    pub fn map_future_aligned(&self, instant: u32) -> bool {
        if !self.map_group_aligned(instant) {
            return false;
        }
        let ev = self.event(self.last_k.max(0));
        let delta = instant.wrapping_sub(ev.slot) & clock::SLOT_MASK;
        delta >= self.s.period_slots && delta < 0x20000000
    }
    pub fn hopmap_choose(&self, min: u32, k: i64, map: &mut [u8; 10], instant: &mut u32) -> i32 {
        if self.down != 0
            || !(2..=76).contains(&min)
            || !(0..=i64::MAX - 6).contains(&k)
            || k < self.last_k
            || self.s.period_slots == 0
            || self.s.slot_ns != clock::BASE_SLOT_NS
            || u64::from(self.s.period_slots) * 6 >= 0x20000000
        {
            return -1;
        }
        if self.reply_profile_enabled != 0 {
            map.copy_from_slice(&self.reply_profile.hop_map[..10]);
        } else {
            map.fill(0);
            for p in &self.s.used[..usize::from(self.s.n_used)] {
                let rf = clock::phys_to_rf((*p).into()) as usize;
                map[rf / 8] |= 1 << (rf % 8);
            }
        }
        let mut count = u32::from(clock::hop_map_used(map, &mut [0; 76]));
        for phys in 0..76 {
            if count >= min {
                break;
            }
            let rf = clock::phys_to_rf(phys) as usize;
            let bit = 1 << (rf % 8);
            if map[rf / 8] & bit == 0 {
                map[rf / 8] |= bit;
                count += 1;
            }
        }
        *instant = self.event(k + 6).slot;
        if self.map_future_aligned(*instant) {
            0
        } else {
            -1
        }
    }
    pub fn param_choose(
        &self,
        r: &super::procedure::ParamRequest,
        k: i64,
        p: &mut ParamUpdate,
    ) -> i32 {
        if self.down != 0
            || r.period_min == 0
            || r.period_min > r.period_max
            || r.timeout_10ms == 0
            || r.ref_slot > clock::SLOT_MASK
            || self.s.period_slots == 0
            || self.s.period_slots > u16::MAX.into()
            || k < self.last_k
            || !(0..=i64::MAX - 6).contains(&k)
            || r.slice_count > 1
        {
            return -1;
        }
        if self.reply_profile_enabled != 0 && r.latency_groups != 0 {
            return -1;
        }
        let c = &self.reply_profile;
        let slot_us = (self.s.slot_ns / 1000) as u32;
        if !(25..=125).contains(&slot_us) || !slot_us.is_multiple_of(25) {
            return -1;
        }
        let ev = self.event(k + 6);
        *p = ParamUpdate {
            ref_slot: ev.slot,
            offset_slots: self.s.period_slots as u16,
            intra_gap_us: if self.reply_profile_enabled != 0 {
                c.intra_event_gap_us
            } else {
                (self.s.intra_gap_ns / 1000) as u16
            },
            inter_gap_us: c.inter_event_gap_us,
            latency_groups: r.latency_groups,
            timeout_10ms: r.timeout_10ms,
            sched_slot: (slot_us / 25 - 1) as u8,
            first_second: if self.reply_profile_enabled != 0 {
                c.first_second
            } else {
                u8::from(if self.role == 0 {
                    self.local_order == 0
                } else {
                    self.local_order == 1
                })
            },
            ..ParamUpdate::default()
        };
        if self.ref_event(p.ref_slot) != k + 6 {
            return -1;
        }
        if r.slice_length != 0
            && self.reply_profile_enabled != 0
            && i64::from(r.slice_length) * self.s.slot_ns
                < (i64::from(c.first_max_time_offset) + i64::from(c.second_max_time_offset) + 2)
                    * clock::BASE_SLOT_NS
        {
            return -1;
        }
        let step = u32::from(r.preferred_unit.max(1));
        let mut period = u32::from(r.period_min).div_ceil(step) * step;
        while period <= r.period_max.into() {
            if u32::from(r.slice_length) <= period {
                p.period_slots = period as u16;
                let delta = signed_slot_delta(r.ref_slot, p.ref_slot);
                for i in 0..7 {
                    if i < 6 {
                        if u32::from(r.offsets[i]) >= period {
                            continue;
                        }
                        let mut off = (delta + i64::from(r.offsets[i])) % i64::from(period);
                        if off <= 0 {
                            off += i64::from(period);
                        }
                        p.offset_slots = off as u16;
                    } else {
                        p.offset_slots = self.s.period_slots as u16;
                    }
                    if self.param_values_valid(p) {
                        return 0;
                    }
                }
            }
            period += step;
        }
        -1
    }
    /// Called on a zero-initialized ABI object. Incarnation IDs saturate.
    pub fn initialize(&mut self, role: u32, schedule: &Schedule, crc: u32) {
        static NEXT_ID: AtomicU32 = AtomicU32::new(1);
        let mut id = NEXT_ID.load(Ordering::SeqCst);
        while id != u32::MAX {
            match NEXT_ID.compare_exchange_weak(id, id + 1, Ordering::SeqCst, Ordering::SeqCst) {
                Ok(_) => break,
                Err(next) => id = next,
            }
        }
        self.connection_id = id;
        if id == u32::MAX {
            self.down = 1;
            self.down_reason = 0xf1;
        }
        self.role = role;
        self.local_order = u32::from(role != 0);
        self.config_generation = 1;
        self.s = *schedule;
        self.crc_init = crc;
        self.last_k = -1;
        self.proc = Procedure::new(false);
        self.last_valid_ns = schedule.t0_ns;
    }
    pub fn set_reply_profile(&mut self, p: &TxIndication, backend: u32) -> i32 {
        if self.have_event != 0 || self.down != 0 || self.role > 1 {
            return admission::STATE;
        }
        // The directional pilot update is installed only on the live PL-T
        // path after capability discovery and the peer indication.
        if p.first_frame_type == 1 && p.first_pilot != p.second_pilot {
            return admission::PILOT;
        }
        let e = admission::admit(p, backend);
        if e != 0 {
            return e;
        }
        let mut used = [0; 76];
        let n = clock::hop_map_used(&p.hop_map[..usize::from(p.hop_map_len)], &mut used);
        if self.s.base_slot != p.base_slot
            || self.s.timeout_ms != u32::from(p.timeout_10ms) * 10
            || self.s.sync32 != clock::connection_sync32(p.first_lid, p.first_frame_type)
            || self.s.n_used != n
            || self.s.used[..usize::from(n)] != used[..usize::from(n)]
            || self.s.period_slots != u32::from(p.group_period_slots)
            || self.s.slot_ns != 125000
            || self.s.intra_gap_ns != i64::from(p.intra_event_gap_us) * 1000
            || self.s.lid != p.first_lid
            || self.crc_init != p.first_crc_init
        {
            return admission::SCHEDULE;
        }
        self.reply_profile = *p;
        self.reply_backend = backend;
        self.reply_profile_enabled = 1;
        self.local_order = u32::from(if self.role == 1 {
            p.first_second != 0
        } else {
            p.first_second == 0
        });
        self.config_generation = self.config_generation.wrapping_add(1);
        0
    }
    pub fn ready_for_rx(&self) -> bool {
        self.have_event != 0 && self.down == 0
    }
    pub fn buffer_referenced(&self, data: *const u8) -> bool {
        if self.arq.has_cur != 0 && !self.cur.data.is_null() && self.cur.data == data {
            return true;
        }
        (0..self.q_len).any(|i| {
            let p = &self.q[((self.q_head + i) % 1024) as usize];
            !p.data.is_null() && p.data == data
        })
    }
    pub fn idle(&self) -> bool {
        self.q_len == 0
            && self.cq_len == 0
            && self.arq.has_cur == 0
            && self.proc.request_pending == 0
    }
    pub fn follow_peer_anchor(&mut self, c: &mut PeerClock, fs: u32, enabled: bool) -> i32 {
        if !enabled || self.role != 0 || self.local_order != 1 {
            return 0;
        }
        if fs == 0 || !1_000_000_000u32.is_multiple_of(fs) {
            return -1;
        }
        let unit = i64::from(1_000_000_000 / fs);
        let samples = c.offset;
        if samples == i64::MIN {
            return -1;
        }
        let Some(ns) = samples.checked_mul(unit) else {
            return -1;
        };
        let (Some(t0), Some(anchor_ns), Some(anchor_samples)) = (
            self.s.t0_ns.checked_add(ns),
            c.anchor_ns.checked_add(ns),
            c.anchor_samples.checked_add(samples),
        ) else {
            return -1;
        };
        self.s.t0_ns = t0;
        c.anchor_ns = anchor_ns;
        c.anchor_samples = anchor_samples;
        c.anchor_step_max = c.anchor_step_max.max(samples.abs());
        c.offset = 0;
        0
    }
    pub fn rx_header_allowed(&self) -> bool {
        if !self.ready_for_rx() {
            return false;
        }
        if self.local_order == 0 {
            return true;
        }
        let mut gate = self.reply_gate;
        gate.receive(self.last_k, self.last_k, true) == 0
    }
    pub fn reply_span(&self, first: u32, fe: i32, second: u32, se: i32) -> Result<(i64, i64), i32> {
        if self.reply_profile.second_pdu_max > 255
            && self.local_order == 1
            && self.role == 1
            && self.compact_grants != [0; 2]
        {
            if second > 255
                && (self.proc.have_length == 0
                    || second > self.direction(true).pdu_max.into()
                    || admission::ft2_tx_us(second as u16) > self.proc.peer.length.rx_time_us)
            {
                return Err(admission::PDU);
            }
            admission::extended_budget(
                &self.reply_profile,
                self.reply_backend,
                first,
                fe,
                second,
                se,
            )
        } else {
            admission::budget(
                &self.reply_profile,
                self.reply_backend,
                first,
                fe,
                second,
                se,
            )
        }
    }

    pub fn reply_budget(&self, rx_len: u32, rx_empty: i32, tx_len: u32, tx_empty: i32) -> i32 {
        let (first, fe, second, se) = if self.local_order == 0 {
            (tx_len, tx_empty, rx_len, rx_empty)
        } else {
            (rx_len, rx_empty, tx_len, tx_empty)
        };
        self.reply_span(first, fe, second, se)
            .map_or_else(|e| e, |_| 0)
    }
    pub fn profile_direction(&self, tx: bool) -> Direction {
        if self.reply_profile_enabled == 0 {
            return Direction {
                lid: self.s.lid,
                crc_init: self.crc_init,
                pdu_max: 0,
                max_time_offset: 0,
            };
        }
        let p = &self.reply_profile;
        let first = if tx {
            self.local_order == 0
        } else {
            self.local_order == 1
        };
        if first {
            Direction {
                lid: p.first_lid,
                crc_init: p.first_crc_init,
                pdu_max: p.first_pdu_max,
                max_time_offset: p.first_max_time_offset,
            }
        } else {
            Direction {
                lid: p.second_lid,
                crc_init: p.second_crc_init,
                pdu_max: p.second_pdu_max,
                max_time_offset: p.second_max_time_offset,
            }
        }
    }
    pub fn direction(&self, tx: bool) -> Direction {
        let mut out = self.profile_direction(tx);
        if self.proc.have_length != 0 {
            let limit = if tx {
                self.proc.effective_tx_bytes
            } else {
                self.proc.effective_rx_bytes
            };
            if self.reply_profile_enabled == 0 || limit < out.pdu_max {
                out.pdu_max = limit;
            }
        }
        out
    }
    pub fn event(&self, k: i64) -> Event {
        self.event_with_sync(k, self.s.sync32)
    }
    pub fn pending_map_applies(&self, slot: u32) -> bool {
        self.pend_map.active != 0 && after_eq(slot, self.pend_map.instant)
    }
    /// Frequency prediction for idle profile storage only. select_event owns
    /// the actual map change and the associated generation increment.
    pub fn profile_event(&self, k: i64) -> Event {
        let mut event = self.event(k);
        if self.pending_map_applies(event.slot) {
            let mut used = [0; 76];
            let n = clock::hop_map_used(&self.pend_map.map, &mut used);
            event.phys = clock::hop_channel(
                clock::hop_prng(event.slot, self.s.sync32),
                &used[..usize::from(n)],
            ) as u8;
            event.mhz = clock::phys_to_mhz(event.phys.into());
        }
        event
    }
    fn event_with_sync(&self, k: i64, sync: u32) -> Event {
        let j = k - self.k_first;
        let slot = self
            .s
            .base_slot
            .wrapping_add((j * i64::from(self.s.period_slots)) as u32)
            & clock::SLOT_MASK;
        let phys = clock::hop_channel(
            clock::hop_prng(slot, sync),
            &self.s.used[..usize::from(self.s.n_used)],
        ) as u8;
        Event {
            k: k as u32,
            t_ns: self.s.t0_ns + j * i64::from(self.s.period_slots) * self.s.slot_ns,
            slot,
            phys,
            mhz: clock::phys_to_mhz(phys.into()),
            white_seed: 0x40 | (slot & 63) as u8,
        }
    }
    pub fn push(&mut self, ptype: u8, data: *const u8, len: u16) -> i32 {
        if ptype > 3 || len == 0 || len > 2047 || data.is_null() || self.q_len >= 1024 {
            return -1;
        }
        self.q[((self.q_head + self.q_len) % 1024) as usize] = Pdu {
            data,
            len,
            ptype,
            ..Pdu::default()
        };
        self.q_len += 1;
        0
    }
}
fn param_reject(reply: &mut super::procedure::Reply, op: u16, reason: u8) {
    *reply = super::procedure::Reply::default();
    reply.data[..6].copy_from_slice(&[3, 0, 3, op as u8, (op >> 8) as u8, reason]);
    reply.len = 6;
}
impl Tx {
    pub fn wire_length(&self) -> u32 {
        if self.empty != 0 {
            0
        } else {
            u32::from(self.len) + u32::from(self.mic_bytes)
        }
    }
}
fn signed_slot_delta(a: u32, b: u32) -> i64 {
    let delta = a.wrapping_sub(b) & clock::SLOT_MASK;
    if delta >= 0x20000000 {
        i64::from(delta) - (1i64 << 30)
    } else {
        i64::from(delta)
    }
}
fn after_eq(a: u32, b: u32) -> bool {
    a.wrapping_sub(b) & clock::SLOT_MASK < 0x20000000
}
