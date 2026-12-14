// SPDX-License-Identifier: AGPL-3.0-only

//! C ABI for the migrated link owner operations.
use sle_controller::link::{RxOutput, Tx};
use sle_controller::{
    admission,
    clock::{Event, PeerClock, Schedule},
    link::{Direction, Link},
    profile::TxIndication,
};
use sle_controller::{frame, link::Rx};
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_encode(
    l: *const Link,
    tx: *const Tx,
    out: *mut u8,
    cap: usize,
) -> usize {
    let tx = unsafe { &*tx };
    if tx.mic_bytes != 0 {
        return 0;
    }
    let d = unsafe { (*l).direction(true) };
    let config = frame::Config {
        lid: d.lid,
        white_seed: tx.ev.white_seed,
        crc_type: 24,
        crc_init: d.crc_init,
        max_payload_bytes: 0,
    };
    let h = frame::ConnectHeader {
        packet: tx.ptype,
        empty: tx.empty,
        sn: tx.sn,
        nesn: tx.nesn,
        flow: tx.flow,
        management: 0,
        reserved: 0,
    };
    let Some(needed) = frame::connect_length(tx.len.into(), &config, &h) else {
        return 0;
    };
    if out.is_null() || cap < needed || (tx.len != 0 && tx.data.is_null()) {
        return 0;
    }
    let payload = if tx.len == 0 {
        &[]
    } else {
        unsafe { core::slice::from_raw_parts(tx.data, tx.len.into()) }
    };
    unsafe {
        out.write_bytes(0, needed);
        frame::encode_connect(
            payload,
            &config,
            &h,
            core::slice::from_raw_parts_mut(out, needed),
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_decode(
    l: *const Link,
    event: *const Event,
    bits: *const u8,
    avail: usize,
    frame: *mut frame::Frame,
    rx: *mut Rx,
) {
    let d = unsafe { (*l).direction(false) };
    let config = frame::Config {
        lid: d.lid,
        white_seed: unsafe { (*event).white_seed },
        crc_type: 24,
        crc_init: d.crc_init,
        max_payload_bytes: 0,
    };
    let mut value = frame::Frame::default();
    let mut out = Rx::default();
    let status = if bits.is_null() || frame.is_null() {
        frame::Status::BadConfig
    } else {
        frame::decode_connect_config(
            unsafe { core::slice::from_raw_parts(bits, avail) },
            &config,
            &mut value,
        )
    };
    use frame::Status;
    match status {
        Status::SyncMismatch | Status::BadConfig | Status::UnsupportedCrc => {}
        Status::NeedMore if value.crc12_ok == 0 => {}
        Status::Crc12 | Status::BadLength => out.kind = 1,
        _ => {
            out.empty = value.conn_empty;
            out.sn = value.conn_sn;
            out.nesn = value.conn_nesn;
            out.flow = value.conn_flow;
            out.ptype = value.conn_pkt_type;
            if status == Status::Ok {
                out.kind = 3;
                out.data = unsafe { core::ptr::addr_of!((*frame).payload).cast() };
                out.len = value.payload_len;
            } else {
                out.kind = 2;
                out.len = value.length;
            }
        }
    }
    if status != Status::BadConfig {
        unsafe {
            frame.write(value);
        }
    }
    unsafe {
        rx.write(out);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_on_rx(
    l: *mut Link,
    rx: *const sle_controller::link::Rx,
    out: *mut RxOutput,
) {
    let rx = unsafe { *rx };
    let mut bytes = [0; 30];
    let payload = if rx.data.is_null() {
        None
    } else if rx.empty == 0 && rx.ptype == 3 && rx.kind >= 3 && unsafe { (*l).ready_for_rx() } {
        let n = usize::from(rx.len).min(bytes.len());
        unsafe {
            core::ptr::copy_nonoverlapping(rx.data, bytes.as_mut_ptr(), n);
        }
        Some(&bytes[..n])
    } else {
        Some(&[][..])
    };
    let mut value = RxOutput::default();
    unsafe {
        (*l).on_rx(&rx, payload, &mut value, payload_equals);
        out.write(value);
    }
}
// External payload buffers are retained by the C caller until acknowledgement.
pub(crate) fn payload_equals(p: *const u8, expected: &[u8]) -> bool {
    unsafe { core::slice::from_raw_parts(p, expected.len()) == expected }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_event_prepare(
    l: *mut Link,
    now: i64,
    lead: i64,
    tx: *mut Tx,
) -> i32 {
    unsafe {
        tx.write(Tx::default());
        (*l).event_prepare(now, lead, &mut *tx)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_t_listen(l: *mut Link, now: i64, lead: i64, tx: *mut Tx) -> i32 {
    if unsafe { (*l).role != 1 || (*l).local_order != 1 } {
        return 1;
    }
    unsafe { sle_link_event_prepare(l, now, lead, tx) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_g_prepare(l: *mut Link, now: i64, lead: i64, tx: *mut Tx) -> i32 {
    if unsafe { (*l).role != 0 || (*l).local_order != 0 } {
        return 1;
    }
    unsafe {
        tx.write(Tx::default());
        let result = (*l).g_prepare(now, lead, &mut *tx, payload_equals);
        if result == 0 {
            publish_tx(l, tx);
        }
        result
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_first_tx_prepare(l: *mut Link, tx: *mut Tx) -> i32 {
    unsafe {
        let result = (*l).first_tx_prepare(&mut *tx, payload_equals);
        if result == 0 {
            publish_tx(l, tx);
        }
        result
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_event_cancel(l: *mut Link) {
    unsafe {
        (*l).event_cancel();
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_tx_authorize(
    l: *mut Link,
    tx: *const Tx,
    now: i64,
    target: i64,
    end: i64,
) -> i32 {
    unsafe { (*l).tx_authorize(&*tx, now, target, end) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_tx_complete(l: *mut Link, tx: *const Tx) -> i32 {
    unsafe { (*l).tx_complete(&*tx, payload_equals) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_lmac_second_prepare(l: *mut Link, tx: *mut Tx) -> i32 {
    let raw = l;
    let l = unsafe { &mut *l };
    unsafe {
        tx.write(Tx::default());
        let result = l.lmac_second_prepare(&mut *tx, payload_equals);
        publish_tx(raw, tx);
        result
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_lmac_second_complete(
    l: *mut Link,
    offered: *const Tx,
    rx: *const RxOutput,
) -> i32 {
    unsafe { (*l).lmac_second_complete(&*offered, &*rx, payload_equals) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_ll_request(l: *mut Link, op: u16) -> i32 {
    unsafe { l.as_mut() }.map_or(-1, |l| l.ll_request(op))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_param_request(
    l: *mut Link,
    p: *const sle_controller::procedure::ParamRequest,
) -> i32 {
    if l.is_null() || p.is_null() {
        return -1;
    }
    let p = unsafe { *p };
    unsafe { (*l).param_request(&p) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_param_update(
    l: *mut Link,
    p: *const sle_controller::control::ParamUpdate,
) -> i32 {
    if l.is_null() || p.is_null() {
        return -1;
    }
    let p = unsafe { *p };
    unsafe { (*l).param_update(&p) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_hopmap_update(
    l: *mut Link,
    map: *const [u8; 10],
    instant: u32,
) -> i32 {
    if l.is_null() || map.is_null() {
        return -1;
    }
    let map = unsafe { *map };
    unsafe { (*l).hopmap_update(&map, instant) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_disconnect(l: *mut Link, reason: u8) -> i32 {
    unsafe { (*l).disconnect(reason) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_hopmap_choose(
    l: *const Link,
    min: u32,
    k: i64,
    map: *mut [u8; 10],
    instant: *mut u32,
) -> i32 {
    if l.is_null() || map.is_null() || instant.is_null() {
        return -1;
    }
    let l = unsafe { &*l };
    if l.down != 0
        || !(2..=76).contains(&min)
        || k < 0
        || k < l.last_k
        || k > i64::MAX - 6
        || l.s.period_slots == 0
        || l.s.slot_ns != 125000
        || u64::from(l.s.period_slots) * 6 >= 0x20000000
    {
        return -1;
    }
    let mut m = [0; 10];
    let mut i = 0;
    let status = l.hopmap_choose(min, k, &mut m, &mut i);
    unsafe {
        map.write(m);
        instant.write(i);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_param_choose(
    l: *const Link,
    r: *const sle_controller::procedure::ParamRequest,
    k: i64,
    p: *mut sle_controller::control::ParamUpdate,
) -> i32 {
    if l.is_null() || r.is_null() || p.is_null() {
        return -1;
    }
    let mut value = sle_controller::control::ParamUpdate::default();
    let status = unsafe { (*l).param_choose(&*r, k, &mut value) };
    // Original chooser leaves the output unchanged before creating a candidate.
    if value.offset_slots != 0 {
        unsafe {
            p.write(value);
        }
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_init(l: *mut Link, role: u32, s: *const Schedule, crc: u32) {
    let schedule = unsafe { *s };
    unsafe {
        l.write_bytes(0, 1);
        (*l).initialize(role, &schedule, crc);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_set_reply_profile_backend(
    l: *mut Link,
    p: *const TxIndication,
    backend: u32,
) -> i32 {
    if l.is_null() || unsafe { (*l).have_event != 0 || (*l).down != 0 || (*l).role > 1 } {
        return admission::STATE;
    }
    let Some(p) = (unsafe { p.as_ref() }).copied() else {
        return admission::RANGE;
    };
    // A C caller may pass the owner's current profile back into this setter.
    unsafe { (*l).set_reply_profile(&p, backend) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_t_set_reply_profile_backend(
    l: *mut Link,
    p: *const TxIndication,
    backend: u32,
) -> i32 {
    if l.is_null() || unsafe { (*l).role } != 1 {
        return admission::STATE;
    }
    unsafe { sle_link_set_reply_profile_backend(l, p, backend) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_ready_for_rx(l: *const Link) -> i32 {
    i32::from(unsafe { (*l).ready_for_rx() })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_rx_duplicate(l: *const Link, sn: u8) -> i32 {
    i32::from(sn != unsafe { (*l).arq.rx_nesn })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_buffer_referenced(l: *const Link, data: *const u8) -> i32 {
    i32::from(unsafe { (*l).buffer_referenced(data) })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_idle(l: *const Link) -> i32 {
    i32::from(unsafe { (*l).idle() })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_data_queued(l: *const Link) -> u32 {
    unsafe { (*l).q_len }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_get_schedule(l: *const Link, out: *mut Schedule) {
    unsafe {
        out.write((*l).s);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_crc_init(l: *const Link) -> u32 {
    unsafe { (*l).crc_init }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_is_down(l: *const Link) -> i32 {
    unsafe { (*l).down }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_down_reason(l: *const Link) -> u8 {
    unsafe { (*l).down_reason }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_last_event(l: *const Link) -> i64 {
    unsafe { (*l).last_k }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_adjust_anchor(l: *mut Link, error: i64) {
    unsafe {
        (*l).s.t0_ns += error;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_follow_peer_anchor(
    l: *mut Link,
    c: *mut PeerClock,
    fs: u32,
    enabled: i32,
) -> i32 {
    // Disabled following is byte-preserving and need not dereference c.
    let l = unsafe { &mut *l };
    if enabled == 0 || l.role != 0 || l.local_order != 1 {
        return 0;
    }
    l.follow_peer_anchor(unsafe { &mut *c }, fs, true)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_rx_header_allowed(l: *const Link) -> i32 {
    i32::from(unsafe { (*l).rx_header_allowed() })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_first_pdu_max(l: *const Link) -> u16 {
    unsafe { (*l).reply_profile.first_pdu_max }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_reply_frame_budget(
    l: *const Link,
    rn: u32,
    re: i32,
    tn: u32,
    te: i32,
) -> i32 {
    unsafe { (*l).reply_budget(rn, re, tn, te) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_direction(l: *const Link, tx: i32, out: *mut Direction) {
    unsafe {
        out.write((*l).direction(tx != 0));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_event(l: *const Link, k: i64, out: *mut Event) {
    unsafe {
        out.write((*l).event(k));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_push(l: *mut Link, ptype: u8, data: *const u8, len: u16) -> i32 {
    unsafe { (*l).push(ptype, data, len) }
}

// Publish inline storage from the caller's raw owner pointer, after the Rust
// mutable borrow ends. C retains that buffer through authorize/complete calls.
unsafe fn publish_tx(l: *mut Link, tx: *mut Tx) {
    unsafe {
        (*tx).owner = l;
        if (*tx).empty == 0 && (*l).cur.data.is_null() {
            (*tx).data = core::ptr::addr_of!((*l).cur.inl).cast();
        }
    }
}

use sle_crypto::engine_abi as abi;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_get_metrics(l: *const Link, out: *mut abi::sle_link_metrics) {
    unsafe {
        let l = &*l;
        out.write(abi::sle_link_metrics {
            n_tx: l.n_tx,
            n_retx: l.n_retx,
            n_ack: l.n_ack,
            n_deliver: l.n_deliver,
            n_dup: l.n_dup,
            n_badbody: l.n_badbody,
            n_miss: l.n_miss,
            data_queued: l.q_len,
            control_queued: l.cq_len,
            has_current: i32::from(l.arq.has_cur != 0),
            current_sent: i32::from(l.cur_sent != 0),
            current_control: i32::from(l.cur.is_proc != 0),
        });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_get_procedures(
    l: *const Link,
    out: *mut abi::sle_link_procedures,
) {
    unsafe {
        let p = &(*l).proc;
        out.write(abi::sle_link_procedures {
            n_requests: p.n_requests,
            n_answered: p.n_answered,
            n_rejected: p.n_rejected,
            n_req_unknown: p.n_req_unknown,
            n_timeout: p.n_timeout,
            n_rx: p.n_rx,
            n_queued: p.n_queued,
            n_queue_failed: p.n_queue_failed,
            n_fresh: p.n_fresh,
            n_ack: p.n_ack,
            request_pending: i32::from(p.request_pending),
            crypto_window: i32::from(p.crypto_window),
            request: core::mem::transmute::<sle_controller::procedure::Request, abi::sle_ll_request_record>(p.request),
            last: core::mem::transmute::<sle_controller::procedure::Record, abi::sle_ll_proc_record>(p.last),
        });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_get_configuration(
    l: *const Link,
    out: *mut abi::sle_link_configuration,
) {
    unsafe {
        let l = &*l;
        out.write(abi::sle_link_configuration {
            schedule: core::mem::transmute::<Schedule, abi::sle_conn_sched_t>(l.s),
            profile: core::mem::transmute::<TxIndication, abi::sle_tx_indication_t>(
                l.reply_profile,
            ),
            backend: l.reply_backend,
            order: l.local_order,
            generation: l.config_generation,
        });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_get_pending_param(
    l: *const Link,
    out: *mut sle_controller::link::PendingParam,
) {
    unsafe {
        out.write((*l).pend_param);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_get_pending_map(
    l: *const Link,
    out: *mut sle_controller::link::PendingMap,
) {
    unsafe {
        out.write((*l).pend_map);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_note_peer_time(l: *mut Link, ns: i64) {
    unsafe {
        (*l).last_valid_ns = ns;
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_link_enable_phy_indications(
    l: *mut Link,
    rx_mcs8: i32,
    rx_no_pilot: i32,
) {
    unsafe { (*l).enable_phy_indications(rx_mcs8 != 0, rx_no_pilot != 0) }
}
