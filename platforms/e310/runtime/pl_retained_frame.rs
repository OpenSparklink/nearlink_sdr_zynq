// SPDX-License-Identifier: AGPL-3.0-only

//! Projection of validated RETAINED records, without changing their ownership.
use core::ptr;
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::pl_frames::project_header;

const PROTO: i32 = -(a::EPROTO as i32);

pub(super) fn same_ref(a: &a::slio_ref, b: &a::slio_ref) -> bool {
    (a.id, a.generation, a.kind, a.reserved) == (b.id, b.generation, b.kind, b.reserved)
}

fn header_crc(res: &a::slio_result) -> u32 {
    u32::from(res.crc_state & 15)
}

fn body_crc(res: &a::slio_result) -> u32 {
    u32::from(res.crc_state >> 4)
}

fn mic_pass(res: &a::slio_result) -> bool {
    u32::from(res.mic_state) == a::SLIO_CHECK_PASS
}

fn acked(res: &a::slio_result) -> bool {
    u32::from(res.peer_ack) == a::SLIO_PEER_ACK_CONFIRMED
}

fn link_state(res: &a::slio_result) -> bool {
    u32::from_le(res.valid_flags) & a::SLIO_VALID_LINK_STATE != 0
}

fn observe_security(
    b: &a::sle_io_backend,
    res: &a::slio_result,
    f: &mut a::sle_found_frame_t,
) -> i32 {
    if !link_state(res) {
        return 0;
    }
    let counters = u32::from_le(res.valid_flags) & a::SLIO_VALID_COUNTERS != 0;
    if b.security.id == 0 {
        return if res.mic_state != 0 || counters {
            PROTO
        } else {
            0
        };
    }
    if !counters {
        return PROTO;
    }
    f.security_valid = 1;
    f.mic_pass = u8::from(mic_pass(res));
    f.tx_counter = u64::from_le(res.tx_counter);
    f.rx_counter = u64::from_le(res.rx_counter);
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_retained_word(
    w: *mut a::sle_pl_io_retained_word,
    x: *const a::slio_result,
) {
    unsafe {
        let x = &*x;
        let kind = u16::from_le(x.result_kind);
        let rx = u32::from(kind) == a::SLIO_RESULT_RX;
        let reference = if rx {
            &x.rx_frame_ref
        } else {
            &x.selected_tx_ref
        };
        let s = if rx {
            [x.header_anchor, x.body_anchor, 0, 0]
        } else {
            [
                x.accepted_sample,
                x.prepared_sample,
                x.first_sample,
                x.last_sample,
            ]
        };
        w.write(a::sle_pl_io_retained_word {
            session: u64::from_le(x.h.session_id),
            epoch: u64::from_le(x.h.epoch),
            event_id: u64::from_le(x.h.object_id),
            profile_gen: u32::from_le(x.h.profile_gen),
            kind,
            ref_gen: u32::from_le(reference.generation),
            result_id: u64::from_le(x.result_id),
            link_sequence: u64::from_le(x.link_state_seq),
            acked_id: u64::from_le(x.acked_tx_ref.id),
            tx_counter: u64::from_le(x.tx_counter),
            rx_counter: u64::from_le(x.rx_counter),
            mic: x.mic_state,
            link_bits: x.link_bits,
            peer_ack: x.peer_ack,
            ref_: u64::from_le(reference.id),
            s: s.map(u64::from_le),
            slack: if rx {
                i64::MIN
            } else {
                u64::from_le(x.prepare_slack_samples) as i64
            },
            valid: u32::from_le(x.valid_flags),
            reason: u32::from_le(x.reason),
            length: u32::from_le(x.actual_length),
            producer: u32::from_le(x.producer),
            status: u16::from_le(x.status),
            present: 1,
            crc: x.crc_state,
            map: 0,
            basis: 0,
        });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_retained_frame(
    r: *const a::sle_radio_pl_io,
    out: *mut a::sle_found_frame_t,
) -> i32 {
    unsafe {
        let r = &*r;
        let res = &r.retained.result;
        let f = &r.retained.object.f;
        let b = &r.io_backend;
        let n = u32::from_le(f.data_bytes);
        let info = u32::from_le(f.raw_phy_info);
        let class = u32::from(u16::from_le(f.packet_class));
        let sample = u64::from_le(f.rx_first_sample);
        if sample > i64::MAX as u64
            || info > 0xf_ffff
            || n > 2047
            || u32::from(u16::from_le(res.status)) != a::SLIO_OK
            || res.reason != 0
            || (b.tx_lmac == 0 && (res.link_bits != 0 || res.peer_ack != 0))
            || header_crc(res) != a::SLIO_CHECK_PASS
            || body_crc(res)
                != if n == 0 {
                    a::SLIO_CHECK_NOT_CHECKED
                } else {
                    a::SLIO_CHECK_PASS
                }
        {
            return PROTO;
        }
        let connect = r.link & a::PL_IO_PHY_LINK_CONNECT != 0;
        if connect {
            let expected = if n == 0 {
                a::SLIO_EMPTY_A2
            } else if info & 3 != 0 {
                a::SLIO_LL_DATA
            } else {
                a::SLIO_LL_CONTROL
            };
            if info >> 9 != u32::from_le(f.wire_bytes)
                || (info & 4 != 0) != (n == 0)
                || info & 0x180 != 0
                || (mic_pass(res) && !same_ref(&f.security_ref, &b.security))
                || class != expected
            {
                return PROTO;
            }
        } else if class != a::SLIO_A1 || !(1..=255).contains(&n) || info >> 12 != n {
            return PROTO;
        }
        ptr::write_bytes(out, 0, 1);
        let out = &mut *out;
        out.sample_index = crate::pl_connection_rate::logical(r, sample as i64) as u64;
        out.channel_mhz = r.rx_mhz;
        out.phase = -1;
        project_header(&mut out.frame, connect, r.seed, info, n);
        let n = n as usize;
        out.frame.payload[..n].copy_from_slice(&r.retained.object.payload[..n]);
        if b.tx_lmac != 0 && link_state(res) {
            out.lmac_valid = 1;
            out.lmac_bits = res.link_bits;
            out.lmac_acked = u8::from(acked(res));
        }
        observe_security(b, res, out)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_lmac_header(
    r: *const a::sle_radio_pl_io,
    out: *mut a::sle_found_frame_t,
) -> i32 {
    unsafe {
        let r = &*r;
        let res = &r.retained.result;
        let sample = u64::from_le(res.header_anchor);
        if sample > i64::MAX as u64 {
            return -(a::EOVERFLOW as i32);
        }
        ptr::write_bytes(out, 0, 1);
        let out = &mut *out;
        out.sample_index = crate::pl_connection_rate::logical(r, sample as i64) as u64;
        out.channel_mhz = r.rx_mhz;
        out.phase = -1;
        out.lmac_valid = 1;
        out.lmac_bits = res.link_bits;
        out.lmac_acked = u8::from(acked(res));
        out.frame.kind = a::sle_frame_kind_t_SLE_FRAME_CONNECT;
        out.frame.seed = r.seed as u8;
        out.frame.crc12_ok = 1;
        out.frame.conn_empty = u8::from(body_crc(res) == a::SLIO_CHECK_NOT_CHECKED);
        out.frame.has_crc24 = i32::from(out.frame.conn_empty == 0);
        out.frame.crc24_ok = i32::from(body_crc(res) == a::SLIO_CHECK_PASS);
        observe_security(&r.io_backend, res, out)
    }
}

pub(super) type Mirror = unsafe extern "C" fn(
    u64,
    bool,
    bool,
    bool,
    bool,
    u64,
    u8,
    *mut i8,
    *mut bool,
    *mut bool,
    *mut u64,
    *mut bool,
);

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_lmac_result(
    r: *mut a::sle_radio_pl_io,
    mirror: Option<Mirror>,
) -> i32 {
    unsafe {
        let b = &mut (*r).io_backend;
        let res = &(*r).retained.result;
        if b.tx_lmac == 0 || !link_state(res) {
            return 0;
        }
        let seq = if b.resident_lmac != 0 {
            let seq = u64::from_le(res.link_state_seq);
            // The retained collector validates the EVENT and CONTEXT identity.
            // Use the same sequence and bit rules as the single-owner mirror.
            let bits = res.link_bits;
            if b.owner.connection == 0 || seq == 0 || bits & 0xf0 != 0 || bits & 0xc == 0xc {
                return PROTO;
            }
            if seq == b.lmac_sequence {
                return if bits == b.lmac_bits { 0 } else { PROTO };
            }
            if b.lmac_sequence.checked_add(1) != Some(seq) {
                return PROTO;
            }
            seq
        } else {
            let Some(mirror) = mirror else {
                return -(a::EOPNOTSUPP as i32);
            };
            let (mut status, mut tx_sn, mut rx_nesn, mut seq, mut deliver) =
                (0, false, false, 0, false);
            mirror(
                b.owner.connection,
                false,
                false,
                false,
                true,
                u64::from_le(res.link_state_seq),
                res.link_bits,
                &mut status,
                &mut tx_sn,
                &mut rx_nesn,
                &mut seq,
                &mut deliver,
            );
            if status <= 0 {
                return if status < 0 { PROTO } else { 0 };
            }
            seq
        };
        let ack = acked(res);
        if ack {
            if u64::from_le(res.acked_tx_ref.id) != b.lmac_current {
                return -(a::ESTALE as i32);
            }
            b.lmac_retired = b.lmac_current;
            b.lmac_current = core::mem::take(&mut b.lmac_next);
            if b.lmac_current != 0 {
                b.lmac_length = core::mem::take(&mut b.lmac_next_length);
                b.lmac_type = sle_crypto::engine_abi::SLE_PTYPE_DATA;
                core::mem::swap(&mut b.lmac_payload, &mut b.lmac_next_payload);
                os::explicit_bzero(
                    b.lmac_next_payload.as_mut_ptr().cast(),
                    b.lmac_next_payload.len() as _,
                );
            }
        }
        b.lmac_bits = res.link_bits;
        b.lmac_ack = u8::from(ack);
        b.lmac_sequence = seq;
        b.lmac_event = b.event_id;
        b.lmac_valid = 1;
        0
    }
}
