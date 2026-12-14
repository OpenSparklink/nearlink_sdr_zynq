// SPDX-License-Identifier: AGPL-3.0-only

//! Link control dispatch and request lifecycle; the link owns queueing and TX time.
use core::ffi::CStr;
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Length {
    pub rx_bytes: u16,
    pub rx_time_us: u16,
    pub tx_bytes: u16,
    pub tx_time_us: u16,
}

impl Length {
    pub(super) fn with_ft2_limits(mut self, wire: u16, receive: u8) -> Self {
        if receive != 0 {
            self.rx_bytes = u16::from(receive);
            self.rx_time_us = super::admission::ft2_tx_us(self.rx_bytes);
        }
        self.tx_bytes = wire;
        self.tx_time_us = super::admission::ft2_tx_us(wire);
        self
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Power {
    pub opcode: u16,
    pub phy: u8,
    pub level: u8,
    pub delta: i8,
    pub tx_power: i8,
    pub reduction: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ParamRequest {
    pub period_min: u16,
    pub period_max: u16,
    pub latency_groups: u16,
    pub timeout_10ms: u16,
    pub preferred_unit: u8,
    pub ref_slot: u32,
    pub offsets: [u16; 6],
    pub slice_length: u8,
    pub slice_count: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Values {
    pub spec_version: u8,
    pub company_id: u16,
    pub sub_version: u16,
    pub features: [u8; 10],
    pub length: Length,
    pub power: Power,
    pub param: ParamRequest,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Request {
    pub id: u32,
    pub opcode: u16,
    pub response_opcode: u16,
    pub phase: u32,
    pub outcome: u32,
    pub k_sent: i64,
    pub k_answered: i64,
    pub k_closed: i64,
    pub reject_reason: u8,
    pub ft2_rx_wire: u8,
    pub ft2_tx_wire: u16,
    pub peer: Values,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Record {
    pub k: i64,
    pub opcode: u16,
    pub len: u16,
    pub present: u8,
    pub declared_len: u8,
    pub action: u32,
    pub peer: Values,
    pub request: Request,
    pub rejected_opcode: u16,
    pub reject_reason: u8,
    pub queue_error: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Procedure {
    pub local: Values,
    pub peer: Values,
    pub crypto_window: u8,
    pub request_pending: u8,
    pub request_timeout_ns: i64,
    pub request_sent_ns: i64,
    pub request: Request,
    pub n_requests: u32,
    pub n_answered: u32,
    pub n_rejected: u32,
    pub n_req_unknown: u32,
    pub n_timeout: u32,
    pub have_length: u8,
    pub have_power: u8,
    pub effective_tx_bytes: u16,
    pub effective_rx_bytes: u16,
    pub have_version: u8,
    pub have_features: u8,
    pub have_unknown: u8,
    pub have_reject: u8,
    pub unknown_type: u16,
    pub rejected_type: u16,
    pub reject_reason: u8,
    pub last: Record,
    pub n_rx: u32,
    pub n_queued: u32,
    pub n_unknown: u32,
    pub n_consumed: u32,
    pub n_queue_failed: u32,
    pub n_fresh: u32,
    pub n_ack: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Reply {
    pub data: [u8; 30],
    pub len: u8,
}

const CONSUMED: u32 = 0;
const REPLY: u32 = 1;
const UNKNOWN: u32 = 2;
const NOT_MINE: u32 = 3;
const LINK_PARAM: u32 = 4;
const LINK_CHANNELS: u32 = 5;
pub(super) const LINK_PHY: u32 = 6;
const QUEUED: u32 = 1;
const SENT: u32 = 2;
const CLOSED: u32 = 3;
const PENDING: u32 = 0;
const ANSWERED: u32 = 1;
const REJECTED: u32 = 2;
const REQUEST_UNKNOWN: u32 = 3;
const TIMEOUT: u32 = 4;
#[derive(Clone, Copy, PartialEq, Eq)]
enum Handler {
    Consume,
    Features,
    Version,
    Length,
    Power,
    PhyReject,
    MinChannels,
    Param,
    Legacy,
    Unsupported,
}
use Handler::*;
const DESCRIPTORS: &[(u16, u8, usize, Handler)] = &[
    (0x0003, 3, 3, Consume),
    (0x000a, 3, 10, Features),
    (0x000b, 3, 10, Consume),
    (0x000c, 3, 2, Consume),
    (0x000d, 3, 5, Version),
    (0x000e, 3, 8, Length),
    (0x000f, 3, 8, Consume),
    (0x0020, 3, 27, Param),
    (0x0021, 1, 27, Param),
    (0x0013, 2, 14, Legacy),
    (0x001e, 3, 4, Legacy),
    (0x003a, 2, 17, Legacy),
    (0x0010, 2, 3, Unsupported),
    (0x0011, 1, 20, Unsupported),
    (0x0014, 1, 2, MinChannels),
    (0x0017, 1, 4, PhyReject),
    (0x0018, 2, 8, PhyReject),
    (0x0019, 3, 3, Power),
    (0x001a, 3, 4, Consume),
    (0x001b, 3, 4, Consume),
];
fn get16(p: &[u8]) -> u16 {
    u16::from_le_bytes([p[0], p[1]])
}
fn put16(p: &mut [u8], v: u16) {
    p[..2].copy_from_slice(&v.to_le_bytes());
}
impl Procedure {
    pub fn length_answered(&self, id: u32) -> bool {
        self.request.id == id
            && self.request.opcode == 0x0e
            && self.request.phase == CLOSED
            && self.request.outcome == ANSWERED
            && self.request_pending == 0
            && self.have_length != 0
    }
    pub fn new(crypto: bool) -> Self {
        let capabilities =
            (1u64 << 1) | (1u64 << 56) | (1u64 << 33) | (1u64 << 36) | u64::from(crypto);
        let mut p = Self {
            request_timeout_ns: 40_000_000_000,
            local: Values {
                spec_version: 1,
                company_id: 0xffff,
                sub_version: 1,
                power: Power {
                    phy: 0xc0,
                    tx_power: 127,
                    ..Power::default()
                },
                ..Values::default()
            },
            ..Self::default()
        };
        p.local.features[..8].copy_from_slice(&capabilities.to_le_bytes());
        p
    }
    pub fn build(&self, op: u16, r: &mut Reply) -> i32 {
        *r = Reply::default();
        put16(&mut r.data, op);
        match op {
            0x000a | 0x000b => {
                r.data[2] = 10;
                r.data[3..13].copy_from_slice(&self.local.features);
            }
            0x000d => {
                r.data[2] = 5;
                r.data[3] = self.local.spec_version;
                put16(&mut r.data[4..], self.local.company_id);
                put16(&mut r.data[6..], self.local.sub_version);
            }
            0x000e | 0x000f => {
                // Crossed requests must advertise the same capability. Only
                // the serialized response changes, never the active DATA limit.
                let mut v = self.local.length;
                if op == 0xf && self.request_pending != 0 && self.request.ft2_tx_wire != 0 {
                    v = v.with_ft2_limits(self.request.ft2_tx_wire, self.request.ft2_rx_wire);
                }
                r.data[2] = 8;
                for (i, n) in [v.rx_bytes, v.rx_time_us, v.tx_bytes, v.tx_time_us]
                    .iter()
                    .enumerate()
                {
                    put16(&mut r.data[3 + 2 * i..], *n);
                }
            }
            0x0019 => {
                r.data[2] = 3;
                r.data[3] = self.local.power.phy;
                r.data[5] = 127;
            }
            0x001a => {
                r.data[2] = 4;
                r.data[5] = 127;
            }
            _ => return -1,
        }
        r.len = 3 + r.data[2];
        0
    }
    pub fn effective(&mut self) {
        self.effective_tx_bytes = self.local.length.tx_bytes;
        self.effective_rx_bytes = self.local.length.rx_bytes;
        if self.have_length != 0 {
            self.effective_tx_bytes = self.effective_tx_bytes.min(self.peer.length.rx_bytes);
            self.effective_rx_bytes = self.effective_rx_bytes.min(self.peer.length.tx_bytes);
        }
    }
    pub fn request_start(&mut self, op: u16) {
        self.request_pending = 1;
        self.n_requests = self.n_requests.wrapping_add(1);
        self.request = Request {
            id: self.n_requests,
            opcode: op,
            response_opcode: match op {
                0xa => 0xb,
                0xe => 0xf,
                0x19 => 0x1a,
                _ => op,
            },
            phase: QUEUED,
            k_sent: -1,
            k_answered: -1,
            k_closed: -1,
            ..Request::default()
        };
    }
    pub fn request_sent(&mut self, id: u32, k: i64, ns: i64) -> i32 {
        if self.request_pending == 0
            || id == 0
            || id != self.request.id
            || self.request.phase != QUEUED
        {
            return 0;
        }
        self.request.phase = SENT;
        self.request.k_sent = k;
        self.request_sent_ns = ns;
        1
    }
    fn close_request(&mut self, outcome: u32, k: i64) {
        self.request_pending = 0;
        self.request.phase = CLOSED;
        self.request.outcome = outcome;
        self.request.k_closed = k;
        match outcome {
            ANSWERED => {
                self.n_answered = self.n_answered.wrapping_add(1);
                self.request.k_answered = k;
                self.request.peer = self.peer;
            }
            REJECTED => {
                self.n_rejected = self.n_rejected.wrapping_add(1);
                self.request.reject_reason = self.reject_reason;
            }
            REQUEST_UNKNOWN => self.n_req_unknown = self.n_req_unknown.wrapping_add(1),
            TIMEOUT => self.n_timeout = self.n_timeout.wrapping_add(1),
            _ => {}
        }
    }
    pub fn request_finish(&mut self, outcome: u32, k: i64, reason: u8) {
        if self.request_pending == 0 || self.request.phase != SENT {
            return;
        }
        self.reject_reason = reason;
        self.request.peer = self.peer;
        self.close_request(outcome, k);
        self.last.request = self.request;
    }
    pub fn request_tick(&mut self, k: i64, ns: i64) -> i32 {
        if self.request_pending == 0
            || self.request.phase != SENT
            || ns < self.request_sent_ns
            || ns - self.request_sent_ns < self.request_timeout_ns
        {
            return 0;
        }
        self.close_request(TIMEOUT, k);
        1
    }
    fn action(&mut self, action: u32) -> u32 {
        self.last.action = action;
        action
    }
    pub fn on_rx(
        &mut self,
        role: u32,
        phy_indications: bool,
        data: Option<&[u8]>,
        n: usize,
        k: i64,
        r: &mut Reply,
    ) -> u32 {
        *r = Reply::default();
        self.n_rx = self.n_rx.wrapping_add(1);
        self.last = Record {
            present: 1,
            k,
            action: CONSUMED,
            opcode: data.filter(|d| d.len() >= 2).map_or(0xffff, get16),
            len: n.saturating_sub(3) as u16,
            declared_len: data.and_then(|d| d.get(2)).copied().unwrap_or(0),
            ..Record::default()
        };
        let Some(d) = data.filter(|d| d.len() >= 2) else {
            return self.action(NOT_MINE);
        };
        let op = get16(d);
        let mut handler = Unsupported;
        if let Some(&(_, roles, len, h)) = DESCRIPTORS.iter().find(|(opcode, ..)| *opcode == op) {
            if h == Legacy && (op != 0x13 || (n == len + 3 && usize::from(d[2]) == len)) {
                return self.action(NOT_MINE);
            }
            if role < 2 && roles & (1 << role) != 0 && n == len + 3 && usize::from(d[2]) == len {
                handler = h;
            }
        }
        match handler {
            Unsupported => {
                r.data[0] = 0x0c;
                r.data[2] = 2;
                put16(&mut r.data[3..], op);
                r.len = 5;
                return self.action(UNKNOWN);
            }
            Param => return self.action(LINK_PARAM),
            MinChannels => return self.action(LINK_CHANNELS),
            PhyReject if phy_indications && op == 0x18 => return self.action(LINK_PHY),
            PhyReject => {
                r.data[..6].copy_from_slice(&[3, 0, 3, op as u8, 0, 0x0e]);
                r.len = 6;
                self.last.rejected_opcode = op;
                self.last.reject_reason = 0x0e;
                return self.action(REPLY);
            }
            _ => {}
        }
        let b = &d[3..];
        match op {
            0xa | 0xb => {
                self.peer.features.copy_from_slice(&b[..10]);
                self.have_features = 1;
            }
            0xd => {
                self.peer.spec_version = b[0];
                self.peer.company_id = get16(&b[1..]);
                self.peer.sub_version = get16(&b[3..]);
                self.have_version = 1;
            }
            0xe | 0xf => {
                self.peer.length = Length {
                    rx_bytes: get16(b),
                    rx_time_us: get16(&b[2..]),
                    tx_bytes: get16(&b[4..]),
                    tx_time_us: get16(&b[6..]),
                };
                self.have_length = 1;
                self.effective();
            }
            0xc => {
                self.unknown_type = get16(b);
                self.have_unknown = 1;
            }
            3 => {
                self.rejected_type = get16(b);
                self.reject_reason = b[2];
                self.have_reject = 1;
                self.last.rejected_opcode = self.rejected_type;
                self.last.reject_reason = b[2];
            }
            0x19..=0x1b => {
                self.peer.power = Power {
                    opcode: op,
                    ..Power::default()
                };
                let v = &mut self.peer.power;
                match op {
                    0x19 => {
                        v.phy = b[0];
                        v.delta = b[1] as i8;
                        v.tx_power = b[2] as i8;
                    }
                    0x1a => {
                        v.level = b[0] & 3;
                        v.delta = b[1] as i8;
                        v.tx_power = b[2] as i8;
                        v.reduction = b[3];
                    }
                    _ => {
                        v.phy = b[0];
                        v.level = b[1] & 3;
                        v.delta = b[2] as i8;
                        v.tx_power = b[3] as i8;
                    }
                }
                self.have_power = 1;
            }
            _ => {}
        }
        self.last.peer = self.peer;
        if self.request_pending != 0 && self.request.phase == SENT {
            let outcome = if op == self.request.response_opcode {
                handler = Consume;
                ANSWERED
            } else if op == 0xc && self.unknown_type == self.request.opcode {
                REQUEST_UNKNOWN
            } else if op == 3 && self.rejected_type == self.request.opcode {
                REJECTED
            } else {
                PENDING
            };
            if outcome != PENDING {
                self.close_request(outcome, k);
                self.last.request = self.request;
            }
        }
        let reply = match handler {
            Features => 0xb,
            Length => 0xf,
            Power => 0x1a,
            Version => 0xd,
            _ => {
                self.n_consumed = self.n_consumed.wrapping_add(1);
                return self.last.action;
            }
        };
        self.build(reply, r);
        self.action(REPLY)
    }
}
pub fn outcome_name(outcome: u32) -> &'static CStr {
    match outcome {
        ANSWERED => c"answered",
        REJECTED => c"rejected",
        REQUEST_UNKNOWN => c"unknown",
        TIMEOUT => c"timeout",
        _ => c"pending",
    }
}
pub fn action_name(action: u32) -> &'static CStr {
    match action {
        REPLY => c"reply_queued",
        UNKNOWN => c"unknown_queued",
        NOT_MINE => c"not_mine",
        _ => c"consumed",
    }
}
