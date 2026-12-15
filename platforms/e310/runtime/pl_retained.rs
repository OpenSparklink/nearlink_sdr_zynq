// SPDX-License-Identifier: AGPL-3.0-only

//! RETAINED receive owner. Decode once, then publish only after ACK and RELEASE.
use core::{
    ffi::{CStr, c_char, c_long},
    ptr, slice,
};
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::pl_event::{
    sle_pl_retained_close, sle_pl_retained_failure, sle_pl_retained_submit_error,
    sle_radio_pl_io_event_poll, sle_radio_pl_io_event_submit,
};
use crate::pl_objects::sle_io_context;
use crate::pl_radio::{mono_ns, sle_radio_pl_io_now};
use crate::pl_receipts::{
    result_bytes, sle_io_retained_dispose, sle_io_retained_fetch, sle_io_retained_frame_valid,
    sle_io_retained_result_valid,
};
use crate::pl_retained_frame::{
    Mirror, sle_pl_lmac_header, sle_pl_lmac_result, sle_pl_retained_frame, sle_pl_retained_word,
};
use crate::pl_transport_event::sle_io_event_wait;

const PROTO: i32 = -(a::EPROTO as i32);
const IO: i32 = -(a::EIO as i32);
const AGAIN: i32 = -(a::EAGAIN as i32);
const NO_DATA: i32 = -(a::ENODATA as i32);
const NO_CREDIT: i32 = -(a::ENOBUFS as i32);
const TIME: i32 = -(a::ETIME as i32);
const STALE: i32 = -(a::ESTALE as i32);
const PEER: u8 = a::SLE_PL_IO_RETAINED_MAP_PEER as u8;
const SELF: u8 = a::SLE_PL_IO_RETAINED_MAP_SELF as u8;
const NONE: u8 = a::SLE_PL_IO_RETAINED_MAP_NONE as u8;
const TAKE: u8 = a::SLE_PL_IO_RETAINED_BASIS_TAKE as u8;
const LEGACY: u8 = a::SLE_PL_IO_RETAINED_BASIS_LEGACY as u8;

unsafe extern "C" {
    fn sle_pl_mirror_provider() -> Option<Mirror>;
}

pub(super) fn transient(e: i32) -> bool {
    [AGAIN, -(a::EINTR as i32), -(a::ENOMEM as i32)].contains(&e)
}

pub(super) fn query_result(id: u64) -> a::slio_ref {
    a::slio_ref {
        id,
        kind: (a::SLIO_RESULT as u16).to_le(),
        ..Default::default()
    }
}

fn map(r: &a::sle_radio_pl_io, cal: &a::radio_cal, stamp: i64) -> (u8, u8, i64) {
    if r.io_backend.event_action == a::SLIO_RX_ONLY {
        return (PEER, 0, i64::MIN);
    }
    let m = &r.retained;
    let w = &r.io_backend.terminal;
    let first = u64::from_le(m.event.first_sample);
    let (tx, basis) = if m.event_valid != 0
        && m.event.producer == 0
        && u32::from_le(m.event.valid_flags) & a::SLIO_VALID_FIRST != 0
        && first <= i64::MAX as u64
    {
        (crate::pl_connection_rate::logical(r, first as i64), TAKE)
    } else if w.size != 0
        && w.flags & a::SLIO_EVENT_FIRST_VALID != 0
        && w.first_sample <= i64::MAX as u64
    {
        (
            crate::pl_connection_rate::logical(r, w.first_sample as i64),
            LEGACY,
        )
    } else if r.tx_actual >= 0 {
        (r.tx_actual, LEGACY)
    } else {
        return (PEER, 0, i64::MIN);
    };
    let connect = r.link & a::PL_IO_PHY_LINK_CONNECT != 0;
    let Some(delta) = stamp
        .checked_sub(tx)
        .and_then(|s| {
            s.checked_sub(crate::pl_connection_rate::wave_sync(
                if connect { r.connection_bw } else { 0 },
                if connect { r.connection_format } else { 0 },
            ))
        })
        .filter(|_| stamp >= 0)
    else {
        return (NONE, basis, i64::MIN);
    };
    let own = if cal.valid != 0 && r.rate_cal_pending == 0 {
        let fs = i64::from(a::RADIO_FS);
        let tol = i64::from(a::RADIO_OFFSET_TOL);
        (-fs..=fs).contains(&cal.offset) && (cal.offset - tol..=cal.offset + tol).contains(&delta)
    } else {
        (0..=512).contains(&delta)
    };
    (if own { SELF } else { PEER }, basis, delta)
}

type Record<P> = unsafe extern "C" fn(*mut P, *const c_char, *const c_char, ...);

pub(super) unsafe fn recover_and_record<P>(
    record: Record<P>,
    p: *mut P,
    radio: *mut a::sle_radio_pl_io,
) -> i32 {
    unsafe {
        let mut rec = a::sle_pl_io_retained_recovery::default();
        let err = crate::pl_recovery::sle_radio_pl_io_retained_recover(radio, &mut rec);
        let why = if !rec.reason.is_null() {
            rec.reason
        } else if rec.retained != 0 {
            c"recovered".as_ptr()
        } else {
            c"ordinary_open".as_ptr()
        };
        record(p,c"retained_recovery".as_ptr(),c",\"retained\":%d,\"session\":%llu,\"epoch\":%llu,\"profile_gen\":%u,\"command_high\":%llu,\"results\":%u,\"frames\":%u,\"unknown\":%u,\"end\":%d,\"error\":%d,\"reason\":\"%s\"".as_ptr(),rec.retained,rec.session,rec.epoch,rec.profile_gen,rec.command,rec.results,rec.frames,rec.unknown,rec.end,err,why);
        err
    }
}

// Bindgen emits distinct event types. Access fields by name without assuming a common layout.
macro_rules! cal_guard {
    ($p:ident, $now:ident, $origin:ident, $end:ident, $ttl:expr, $record:ident) => {{
        if $crate::pl_retained::sle_pl_io_retained_cal_interval(
            (&raw const (*$p).cal).cast(),
            $now,
            $origin,
            $end,
            $ttl,
        ) != 0
        {
            1
        } else {
            let mut scratch = Default::default();
            let e = (*$p).active.as_mut().unwrap_or(&mut scratch);
            e.cal_rejected = 1;
            e.cal_start = (*$p).cal.last_sample;
            e.cal_end = (*$p).cal.last_sample.checked_add($ttl).unwrap_or(-1);
            e.cal_origin = $origin;
            e.cal_event_end = $end;
            e.cal_now = $now;
            if (*$p).quiet == 0 {
                $record($p, e);
            }
            0
        }
    }};
}
pub(super) use cal_guard;

pub(super) unsafe fn record_result<P>(
    record: Record<P>,
    p: *mut P,
    kind: *const c_char,
    w: &a::sle_pl_io_retained_word,
) {
    unsafe {
        let rx = u32::from(w.kind) == a::SLIO_RESULT_RX;
        record(p,kind,c",\"session\":%llu,\"epoch\":%llu,\"profile_gen\":%u,\"event_id\":%llu,\"result_id\":%llu,\"result_kind\":%u,\"status\":%u,\"reason\":%u,\"producer\":%u,\"valid_flags\":%u,\"%s\":%llu,\"ref_gen\":%u,\"%s\":%llu,\"%s\":%llu,\"first_sample\":%llu,\"last_sample\":%llu,\"%s\":%lld,\"crc_state\":%u,\"length\":%u,\"map\":%u,\"basis\":%u,\"link_sequence\":%llu,\"link_bits\":%u,\"peer_ack\":%u,\"acked_id\":%llu,\"mic_state\":%u,\"tx_counter\":%llu,\"rx_counter\":%llu".as_ptr(),w.session,w.epoch,w.profile_gen,w.event_id,w.result_id,u32::from(w.kind),u32::from(w.status),w.reason,w.producer,w.valid,if rx{c"rx_frame_ref"}else{c"selected_tx_ref"}.as_ptr(),w.ref_,w.ref_gen,if rx{c"header_anchor"}else{c"accepted_sample"}.as_ptr(),w.s[0],if rx{c"body_anchor"}else{c"prepared_sample"}.as_ptr(),w.s[1],w.s[2],w.s[3],if rx{c"mapping_delta"}else{c"prepare_slack_samples"}.as_ptr(),w.slack,u32::from(w.crc),w.length,u32::from(w.map),u32::from(w.basis),w.link_sequence,u32::from(w.link_bits),u32::from(w.peer_ack),w.acked_id,u32::from(w.mic),w.tx_counter,w.rx_counter);
    }
}

pub(super) fn result_name(kind: u32) -> &'static CStr {
    match kind {
        a::SLIO_RESULT_EVENT => c"retained_event_result",
        a::SLIO_RESULT_RX => c"retained_rx_result",
        _ => c"retained_fault_result",
    }
}

pub(super) unsafe fn record_stop<P>(record: Record<P>, ctx: *mut P, s: &a::slio_stop) {
    unsafe {
        record(ctx,c"retained_stop_result".as_ptr(),c",\"session\":%llu,\"command_id\":%llu,\"mode\":%u,\"cause\":%u,\"completion_flags\":%u,\"freeze_ack\":%u,\"drain_ack\":%u,\"clear_ack\":%u,\"fault\":%u".as_ptr(),u64::from_le(s.h.session_id),u64::from_le(s.h.command_id),u32::from_le(s.mode),u32::from_le(s.cause),u32::from_le(s.completion_flags),u32::from_le(s.freeze_ack),u32::from_le(s.drain_ack),u32::from_le(s.clear_ack),u32::from_le(s.fault));
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_retained_self(
    r: *const a::sle_radio_pl_io,
    cal: *const a::radio_cal,
    stamp: i64,
) -> i32 {
    unsafe { i32::from(map(&*r, &*cal, stamp).0 == SELF) }
}

unsafe fn remember(r: *mut a::sle_radio_pl_io) {
    unsafe {
        let m = &mut (*r).retained;
        if m.no_delivery != 0 {
            return;
        }
        match u32::from(u16::from_le(m.result.result_kind)) {
            a::SLIO_RESULT_EVENT => sle_pl_retained_word(&mut m.words.event, &m.result),
            a::SLIO_RESULT_FAULT => sle_pl_retained_word(&mut m.words.fault, &m.result),
            _ => {
                if let Some(w) = m.words.rx.iter_mut().find(|w| w.present == 0) {
                    sle_pl_retained_word(w, &m.result);
                } else {
                    m.trace_overflow += 1;
                    sle_pl_retained_close(r, c"result_export_capacity".as_ptr(), NO_CREDIT);
                }
            }
        }
    }
}

unsafe fn export(r: *mut a::sle_radio_pl_io) {
    unsafe {
        let none = a::radio_cal::default();
        for i in 0..2 {
            let w = (*r).retained.words.rx[i];
            if w.present == 0
                || w.map != 0
                || w.producer != 0
                || w.valid & a::SLIO_VALID_BODY_ANCHOR == 0
                || w.s[1] > i64::MAX as u64
            {
                continue;
            }
            let cal = (*r).retained.cal.as_ref().unwrap_or(&none);
            let (mapped, basis, delta) = map(
                &*r,
                cal,
                crate::pl_connection_rate::logical(&*r, w.s[1] as i64),
            );
            let m = &mut (*r).retained;
            m.words.rx[i].map = mapped;
            m.words.rx[i].basis = basis;
            m.words.rx[i].slack = delta;
            if mapped == SELF {
                if basis == TAKE {
                    m.self_take += 1;
                } else {
                    m.self_legacy += 1;
                }
            }
        }
        if (*r).link & a::PL_IO_PHY_ACTIVE != 0 {
            crate::pl_connection_rate::capture_trace(&mut *r);
        }
        if let Some(trace) = (*r).trace_result {
            let ctx = (*r).retained_trace_ctx;
            let words = &raw const (*r).retained.words;
            if (*words).event.present != 0 {
                trace(
                    ctx,
                    c"retained_event_result".as_ptr(),
                    &raw const (*words).event,
                );
            }
            for i in 0..2 {
                if (*words).rx[i].present != 0 {
                    trace(
                        ctx,
                        c"retained_rx_result".as_ptr(),
                        &raw const (*words).rx[i],
                    );
                }
            }
            if (*words).fault.present != 0 {
                trace(
                    ctx,
                    c"retained_fault_result".as_ptr(),
                    &raw const (*words).fault,
                );
            }
        }
        (*r).retained.words = Default::default();
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_retained_idle(
    r: *mut a::sle_radio_pl_io,
    timeout_us: c_long,
) -> i32 {
    if !(0..=100_000).contains(&timeout_us) {
        return -(a::EINVAL as i32);
    }
    unsafe {
        let pending = (*r).io_backend.event_pending != 0;
        let retained = (*r).io_backend.retained != 0;
        if retained && ((*r).retained.stage != 0 || !pending && (*r).retained.queued != 0) {
            return 0;
        }
        let use_fd = retained && (pending || (*r).retained.recovering != 0);
        retained_poll(r, use_fd, timeout_us)
    }
}

unsafe fn retained_poll(r: *mut a::sle_radio_pl_io, use_fd: bool, timeout_us: c_long) -> i32 {
    unsafe {
        let timeout = os::timespec {
            tv_sec: 0,
            tv_nsec: (timeout_us * 1000) as _,
        };
        let mut p = os::pollfd {
            fd: (*r).fd,
            events: os::POLLIN as _,
            revents: 0,
        };
        let rc = os::ppoll(
            if use_fd { &mut p } else { ptr::null_mut() },
            use_fd as _,
            &timeout,
            ptr::null(),
        );
        (*r).retained.idle_ready = 0;
        if rc < 0 {
            let e = *os::__errno_location();
            if e == a::EINTR as i32 {
                return 0;
            }
            (*r).retained.poll_error += 1;
            return sle_pl_retained_close(r, c"poll".as_ptr(), -e);
        }
        if rc == 0 {
            return 0;
        }
        (*r).retained.poll_ready += 1;
        (*r).retained.idle_ready = 1;
        if p.revents & ((os::POLLERR | os::POLLHUP | os::POLLNVAL) as i16) != 0 {
            (*r).retained.poll_error += 1;
            sle_pl_retained_close(r, c"poll_fault".as_ptr(), IO);
        }
        i32::from(p.revents)
    }
}

pub(super) fn retained_wait_us(deadline_ns: u64) -> c_long {
    deadline_ns
        .saturating_sub(mono_ns())
        .div_ceil(1000)
        .min(20_000) as c_long
}

fn cost(c: &mut a::sle_pl_io_fetch_cost, begin: u64) -> u64 {
    if c.count as usize == c.ns.len() {
        return 1;
    }
    c.ns[c.count as usize] = mono_ns().wrapping_sub(begin);
    c.count += 1;
    0
}

unsafe fn scan_complete(r: *mut a::sle_radio_pl_io) {
    unsafe {
        let m = &mut (*r).retained;
        if (*r).io_backend.terminal.status != a::SLIO_OK {
            m.scan_failed += 1;
            return;
        }
        let open = m.scan_current_open;
        if m.scan_last_close != 0 {
            let gap = open.wrapping_sub(m.scan_last_close);
            if m.scan_count == 0 || gap < m.scan_gap_min {
                m.scan_gap_min = gap;
            }
            m.scan_gap_max = m.scan_gap_max.max(gap);
            m.scan_count += 1;
            os::printf(
                c"retained_scan_gap count=%llu close=%llu open=%llu samples=%llu us=%.3f basis=completed_window_samples\n".as_ptr(),
                m.scan_count, m.scan_last_close, open, gap, gap as f64 / 4.0,
            );
        }
        m.scan_last_close = m.scan_current_close;
    }
}

unsafe fn audit(r: *mut a::sle_radio_pl_io, bytes: u32) -> i32 {
    unsafe {
        let m = &raw mut (*r).retained;
        if (*m).audit_requested == 0
            || (*m).audit_done != 0
            || (*r).link & a::PL_IO_PHY_LINK_CONNECT == 0
            || (*m).cal.is_null()
            || map(
                &*r,
                &*(*m).cal,
                crate::pl_connection_rate::logical(
                    &*r,
                    u64::from_le((*m).object.f.rx_first_sample) as i64,
                ),
            )
            .0 != PEER
        {
            return 0;
        }
        let mut again = a::slio_result::default();
        const CAPACITY: usize = size_of::<a::slio_frame>() + 2048;
        let mut object = [0u64; CAPACITY.div_ceil(8)];
        let b = &raw mut (*r).io_backend;
        for _ in 0..(*m).audit_requested {
            let rc = sle_io_retained_fetch(
                (*r).fd,
                b,
                a::SLIO_FETCH_RESULT,
                query_result((*m).result.result_id),
                (&raw mut again).cast(),
                size_of::<a::slio_result>() as u32,
            );
            if rc != size_of::<a::slio_result>() as i32
                || result_bytes(&again) != result_bytes(&(*m).result)
            {
                return sle_pl_retained_close(
                    r,
                    c"audit_result_changed".as_ptr(),
                    if rc < 0 { rc } else { PROTO },
                );
            }
            let rc = sle_io_retained_fetch(
                (*r).fd,
                b,
                a::SLIO_FETCH_OBJECT,
                (*m).result.rx_frame_ref,
                object.as_mut_ptr().cast(),
                CAPACITY as u32,
            );
            let n = bytes as usize;
            if rc != bytes as i32
                || slice::from_raw_parts(object.as_ptr().cast::<u8>(), n)
                    != slice::from_raw_parts((&raw const (*m).object).cast::<u8>(), n)
            {
                return sle_pl_retained_close(
                    r,
                    c"audit_frame_changed".as_ptr(),
                    if rc < 0 { rc } else { PROTO },
                );
            }
        }
        (*m).audit_done = (*m).audit_requested;
        sle_pl_retained_word(&raw mut (*m).audit_observation, &raw const (*m).result);
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_retained_collect(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe { retained_collect(r, false) }
}

pub(crate) unsafe fn retained_collect_at_deadline(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe { retained_collect(r, true) }
}

unsafe fn retained_collect(r: *mut a::sle_radio_pl_io, force: bool) -> i32 {
    unsafe {
        let b = &raw mut (*r).io_backend;
        let m = &raw mut (*r).retained;
        let fail = |why: &CStr, rc| sle_pl_retained_failure(r, why.as_ptr(), rc);
        let close = |why: &CStr, rc| sle_pl_retained_close(r, why.as_ptr(), rc);
        if (*b).event_pending == 0 {
            return 0;
        }
        // Consume the readiness hint from idle once. Direct read/status calls
        // also work without an idle call and only FETCH when there is work.
        let ready = core::mem::take(&mut (*m).idle_ready);
        if !force
            && ready == 0
            && (*m).stage == 0
            && (*m).event_acked == 0
            && (*m).closing.is_null()
            && mono_ns() <= (*r).event_deadline_ns
        {
            let rc = retained_poll(r, true, 0);
            (*m).idle_ready = 0;
            if rc < 0 {
                return rc;
            }
            if rc == 0 && mono_ns() <= (*r).event_deadline_ns {
                return 0;
            }
        }
        if ((*m).done_session, (*m).done_epoch, (*m).done_profile)
            != ((*b).session, (*b).epoch, (*b).profile_gen)
        {
            (*m).done_ids = [0; 8];
            (*m).done_next = 0;
            (*m).done_session = (*b).session;
            (*m).done_epoch = (*b).epoch;
            (*m).done_profile = (*b).profile_gen;
        }
        for _ in 0..4 {
            if (*m).stage == 0 {
                let begin = mono_ns();
                (*m).fetch_calls += 1;
                let rc = sle_io_retained_fetch(
                    (*r).fd,
                    b,
                    a::SLIO_FETCH_RESULT,
                    query_result(0),
                    (&raw mut (*m).result).cast(),
                    size_of::<a::slio_result>() as u32,
                );
                if rc == NO_DATA {
                    (*m).empty += 1;
                    (*m).sample_overflow += cost(&mut (*m).empty_cost, begin);
                    if !(*m).closing.is_null() {
                        if (*m).empty_since == 0 {
                            (*m).empty_since = mono_ns();
                        }
                        if mono_ns().wrapping_sub((*m).empty_since) < 1_000_000 {
                            break;
                        }
                    }
                    if (*m).event_acked != 0 {
                        (*b).event_pending = 0;
                        export(r);
                        // FETCH is publication order. Present the two buffered
                        // observations to the LL in ascending sample order.
                        let head = (*m).head as usize;
                        if (*m).queued == 2
                            && (*m).frames[head].sample_index > (*m).frames[1 - head].sample_index
                        {
                            (*m).frames.swap(0, 1);
                        }
                        return if (*m).closing.is_null() {
                            0
                        } else {
                            (*m).closing_error
                        };
                    }
                    break;
                }
                if rc == AGAIN {
                    (*m).fetch_busy += 1;
                    break;
                }
                if rc < 0 {
                    (*m).fetch_error += 1;
                    if transient(rc) {
                        break;
                    }
                    return fail(c"fetch_result", rc);
                }
                if sle_io_retained_result_valid(b, &raw const (*m).result, rc as u32) == 0 {
                    (*m).fetch_error += 1;
                    return fail(c"result_identity_or_encoding", PROTO);
                }
                (*m).empty_since = 0;
                (*m).no_delivery =
                    i32::from((*m).done_ids.contains(&u64::from_le((*m).result.result_id)));
                if (*m).no_delivery != 0 {
                    (*m).fetch_repeats += 1;
                }
                if u32::from_le((*m).result.producer) == a::SLIO_PRODUCER_DRIVER {
                    (*m).driver_unknown += 1;
                    close(c"driver_unknown", IO);
                } else if u32::from(u16::from_le((*m).result.status)) == a::SLIO_UNKNOWN {
                    close(c"pl_unknown", IO);
                }
                remember(r);
                (*m).started_ns = begin;
                (*m).stage = 1;
            }
            let result = (*m).result;
            let kind = u32::from(u16::from_le(result.result_kind));
            let status = u32::from(u16::from_le(result.status));
            let reason = u32::from_le(result.reason);
            let link = (*b).tx_lmac != 0
                && u32::from_le(result.valid_flags) & a::SLIO_VALID_LINK_STATE != 0;
            if (*m).stage == 1 {
                if kind == a::SLIO_RESULT_RX && (*m).no_delivery == 0 && link {
                    let rc = sle_pl_lmac_result(r, sle_pl_mirror_provider());
                    if rc != 0 {
                        return fail(c"lmac_mirror", rc);
                    }
                }
                if u32::from_le(result.producer) == a::SLIO_PRODUCER_DRIVER {
                    // Driver UNKNOWN carries no WAIT, TX or calibration facts.
                } else if kind == a::SLIO_RESULT_EVENT {
                    let rc = if (*b).terminal.size == 0 {
                        sle_io_event_wait((*r).fd, b, 0)
                    } else {
                        0
                    };
                    if rc != 0 {
                        if transient(rc) {
                            break;
                        }
                        return fail(c"event_wait", rc);
                    }
                    if (*b).terminal.status != status || (*b).terminal.reason != reason {
                        return fail(c"event_terminal_mismatch", PROTO);
                    }
                } else if kind != a::SLIO_RESULT_FAULT && (*m).no_delivery == 0 {
                    let slot = (((*m).head + (*m).queued) % 2) as usize;
                    if result.rx_frame_ref.id != 0 {
                        let object = &raw mut (*m).object;
                        let rc = sle_io_retained_fetch(
                            (*r).fd,
                            b,
                            a::SLIO_FETCH_OBJECT,
                            result.rx_frame_ref,
                            object.cast(),
                            size_of::<a::sle_pl_io_retained__bindgen_ty_1>() as u32,
                        );
                        if rc < 0 {
                            (*m).fetch_error += 1;
                            if transient(rc) {
                                break;
                            }
                            return fail(c"fetch_object", rc);
                        }
                        if sle_io_retained_frame_valid(&result, &raw const (*object).f, rc as u32)
                            == 0
                        {
                            (*m).fetch_error += 1;
                            return fail(c"frame_identity_or_encoding", PROTO);
                        }
                        let rc = audit(r, rc as u32);
                        if rc != 0 {
                            return rc;
                        }
                        if (*m).closing.is_null() {
                            if (*m).queued == 2 {
                                return fail(c"software_rx_capacity", NO_CREDIT);
                            }
                            let mut frame = a::sle_found_frame_t::default();
                            let rc = sle_pl_retained_frame(r, &mut frame);
                            if rc != 0 {
                                (*m).fetch_error += 1;
                                return fail(c"frame_decode", rc);
                            }
                            (*m).frames[slot] = frame;
                        }
                    } else if link {
                        if (*m).closing.is_null() {
                            if (*m).queued == 2 {
                                return fail(c"software_rx_capacity", NO_CREDIT);
                            }
                            let mut frame = a::sle_found_frame_t::default();
                            let rc = sle_pl_lmac_header(r, &mut frame);
                            if rc != 0 {
                                return fail(c"lmac_observation", rc);
                            }
                            (*m).frames[slot] = frame;
                        }
                    } else if status != a::SLIO_FAILED
                        || !(matches!(
                            reason,
                            a::SLIO_REASON_CRC_FAIL
                                | a::SLIO_REASON_TRUNCATED
                                | a::SLIO_REASON_STOPPED
                        ) || ((*b).rx_lmac != 0
                            && reason == a::SLIO_REASON_DUPLICATE
                            && crate::pl_receipts::discarded_duplicate(&result))
                            || (*b).security.id != 0
                                && matches!(
                                    reason,
                                    a::SLIO_REASON_MIC_FAIL | a::SLIO_REASON_MODE_DENIED
                                ))
                    {
                        return fail(c"rx_terminal", PROTO);
                    }
                }
                (*m).stage = 2;
            }
            if (*m).stage == 2 {
                let rc = sle_io_retained_dispose(
                    (*r).fd,
                    b,
                    a::SLIO_ACK_RESULT,
                    query_result(result.result_id),
                );
                if rc != 0 {
                    (*m).reclaim_error += 1;
                    (*m).ack_identity += u64::from(rc == STALE);
                    if transient(rc) {
                        break;
                    }
                    return fail(c"ack_result", rc);
                }
                if kind == a::SLIO_RESULT_EVENT {
                    (*m).event_acked = 1;
                    (*m).event = result;
                    (*m).event_valid = 1;
                    if (*b).event_action == a::SLIO_RX_ONLY {
                        scan_complete(r);
                    }
                    if (*b).terminal.status == a::SLIO_FAILED {
                        (*b).no_credit +=
                            u64::from((*b).terminal.reason == a::SLIO_REASON_NO_CREDIT);
                        (*m).event_expired +=
                            u64::from((*b).terminal.reason == a::SLIO_REASON_EVENT_EXPIRED);
                    }
                }
                (*m).stage = 3;
                if kind == a::SLIO_RESULT_FAULT {
                    close(c"session_fault", IO);
                }
            }
            if result.rx_frame_ref.id != 0 {
                let rc = sle_io_retained_dispose(
                    (*r).fd,
                    b,
                    a::SLIO_RELEASE_OBJECT,
                    result.rx_frame_ref,
                );
                if rc != 0 {
                    (*m).reclaim_error += 1;
                    (*m).release_identity += u64::from(rc == STALE);
                    if transient(rc) {
                        break;
                    }
                    return fail(c"release_object", rc);
                }
                if (*m).no_delivery == 0 {
                    (*m).observations += 1;
                    if (*m).closing.is_null() {
                        (*m).queued += 1;
                        (*m).deliveries += 1;
                    } else {
                        (*m).undelivered += 1;
                    }
                }
                (*m).sample_overflow += cost(&mut (*m).frame_cost, (*m).started_ns);
            } else if kind == a::SLIO_RESULT_RX {
                if link && (*m).no_delivery == 0 && (*m).closing.is_null() {
                    (*m).queued += 1;
                }
                (*m).rx_failed += u64::from(status == a::SLIO_FAILED);
            }
            (*m).stage = 0;
            (*m).done_ids[((*m).done_next % 8) as usize] = u64::from_le(result.result_id);
            (*m).done_next = (*m).done_next.wrapping_add(1);
            if kind == a::SLIO_RESULT_RX && (*b).security.id != 0 && status == a::SLIO_FAILED {
                let why = match reason {
                    a::SLIO_REASON_MIC_FAIL => Some(c"security_mic_failed"),
                    a::SLIO_REASON_MODE_DENIED => Some(c"security_mode_denied"),
                    _ => None,
                };
                if let Some(why) = why {
                    return close(why, -(a::EBADMSG as i32));
                }
            }
        }
        if (*b).event_pending != 0 && mono_ns() > (*r).event_deadline_ns {
            return fail(c"event_drain_timeout", -(a::ETIMEDOUT as i32));
        }
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_retained_finish(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe { finish_scan(r, false) }
}

pub unsafe fn finish_rejected_scan(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe { finish_scan(r, true) }
}

unsafe fn finish_scan(r: *mut a::sle_radio_pl_io, rejected: bool) -> i32 {
    unsafe {
        let mut rc = 0;
        (*r).retained.scan_repeat = 0;
        loop {
            if (*r).io_backend.event_pending == 0 {
                break;
            }
            rc = sle_pl_retained_collect(r);
            if rc != 0 {
                break;
            }
            if (*r).io_backend.event_pending != 0 {
                let waited =
                    sle_radio_pl_io_retained_idle(r, retained_wait_us((*r).event_deadline_ns));
                if waited < 0 {
                    rc = waited;
                    break;
                }
            }
        }
        if rc == 0 && (*r).io_backend.terminal.size != 0 {
            rc = sle_radio_pl_io_event_poll(r).min(0);
        }
        if rc != 0 {
            export(r);
        }
        let m = &mut (*r).retained;
        if rejected && rc == 0 {
            // Fetched, acknowledged and released, but the LO was not ready for this window.
            m.filtered += m.queued as u64;
        } else {
            m.stop_discarded += m.queued as u64;
            m.undelivered += m.queued as u64;
        }
        m.queued = 0;
        m.head = 0;
        rc
    }
}

unsafe fn scan_submit(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe {
        let context = a::pl_io_phy_tx_load {
            epoch: (*r).epoch,
            lid: (*r).lid,
            crc_init: (*r).crc_init,
            ..Default::default()
        };
        let rc = sle_io_context((*r).fd, &raw mut (*r).io_backend, &context);
        if rc != 0 {
            return sle_pl_retained_submit_error(r, rc);
        }
        let mut now = 0;
        let rc = sle_radio_pl_io_now(r, &mut now);
        if rc != 0 {
            return rc;
        }
        // Keep the original 500 us guard and 250 us PS preparation margin.
        let (open, close) = if (*r).retained.scan_repeat != 0 {
            (now + 3000, now + 5000)
        } else {
            ((*r).retained.scan_open, (*r).retained.scan_close)
        };
        let guard = a::SLE_PL_IO_EVENT_A1_GUARD;
        let event = a::slio_event {
            slot_origin_sample: (open as u64).to_le(),
            rx_open_sample: (open as u64).to_le(),
            rx_close_sample: (close as u64).to_le(),
            event_end_sample: ((close as u64) + u64::from(a::SLE_PL_IO_RETAINED_END_MARGIN))
                .to_le(),
            submit_by_sample: ((open - i64::from(guard)) as u64).to_le(),
            rx_seed: ((*r).seed as u16).to_le(),
            time_valid: 2u32.to_le(),
            schedule_gen: 1u64.to_le(),
            action: (a::SLIO_RX_ONLY as u16).to_le(),
            rx_limit: 1u16.to_le(),
            guard_samples: guard.to_le(),
            ..Default::default()
        };
        let rc = sle_radio_pl_io_event_submit(
            r,
            &event,
            &a::slio_event_metadata::default(),
            (*r).lid,
            (*r).crc_init,
            (*r).seed,
            0,
            ptr::null(),
            0,
        );
        if rc == 0 {
            (*r).retained.scan_current_open = open as u64;
            (*r).retained.scan_current_close = close as u64;
        }
        rc
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_retained_scan(
    r: *mut a::sle_radio_pl_io,
    open: i64,
    close: i64,
) -> i32 {
    unsafe {
        if (*r).io_backend.retained == 0
            || (*r).link & a::PL_IO_PHY_LINK_CONNECT != 0
            || open < 0
            || close <= open
        {
            return -(a::EINVAL as i32);
        }
        (*r).retained.scan_repeat = i32::from(close == i64::MAX);
        (*r).retained.scan_open = open;
        (*r).retained.scan_close = close;
        scan_submit(r)
    }
}

pub(super) unsafe fn retained_read(
    r: *mut a::sle_radio_pl_io,
    min_sample: i64,
    f: *mut a::sle_found_frame_t,
) -> i32 {
    unsafe {
        let rc = sle_pl_retained_collect(r);
        if rc != 0 {
            return rc;
        }
        let m = &raw mut (*r).retained;
        if !(*m).fatal.is_null() {
            return if (*m).closing.is_null() {
                IO
            } else {
                (*m).closing_error
            };
        }
        if (*r).io_backend.event_pending != 0 {
            return 0;
        }
        if (*r).io_backend.terminal.size != 0 {
            let rc = sle_radio_pl_io_event_poll(r);
            if rc < 0 {
                return rc;
            }
        }
        while (*m).queued != 0 {
            f.write((*m).frames[(*m).head as usize]);
            (*m).head = ((*m).head + 1) % 2;
            (*m).queued -= 1;
            (*r).reads += 1;
            if ((*f).sample_index as i64) < min_sample {
                (*r).stale += 1;
                (*m).filtered += 1;
                continue;
            }
            return 1;
        }
        if (*m).scan_repeat != 0 {
            let rc = scan_submit(r);
            return if matches!(rc, NO_CREDIT | TIME) {
                0
            } else {
                rc
            };
        }
        0
    }
}

unsafe fn cost_report(kind: &CStr, c: &mut a::sle_pl_io_fetch_cost) {
    unsafe {
        let n = c.count as usize;
        if n == 0 {
            os::printf(
                c"retained_fetch_cost kind=%s count=0 min_us=NA median_us=NA p99_us=NA max_us=NA\n"
                    .as_ptr(),
                kind.as_ptr(),
            );
            return;
        }
        let ns = &mut c.ns[..n];
        ns.sort_unstable();
        let median = (ns[(n - 1) / 2] as f64 / 2.0 + ns[n / 2] as f64 / 2.0) / 1000.0;
        os::printf(
            c"retained_fetch_cost kind=%s count=%u min_us=%.3f median_us=%.3f p99_us=%.3f max_us=%.3f\n".as_ptr(),
            kind.as_ptr(), c.count, ns[0] as f64 / 1000.0, median,
            ns[(n * 99).div_ceil(100) - 1] as f64 / 1000.0, ns[n - 1] as f64 / 1000.0,
        );
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_retained_report(r: *mut a::sle_radio_pl_io) {
    unsafe {
        let r = &mut *r;
        let m = &mut r.retained;
        if r.io_backend.retained == 0 || m.reported != 0 {
            return;
        }
        m.reported = 1;
        os::printf(
            c"retained_counters fetch_busy=%llu fetch_empty=%llu fetch_error=%llu ack_identity=%llu release_identity=%llu reclaim_error=%llu no_credit=%llu unexpected_self=%llu rx_failed=%llu filtered=%llu stop_discarded=%llu observations=%llu sample_overflow=%llu submit_late=%llu scan_failed=%llu event_expired=%llu hardware_drops=\"not available\"\n".as_ptr(),
            m.fetch_busy, m.empty, m.fetch_error, m.ack_identity,
            m.release_identity.wrapping_add(r.io_backend.release_identity), m.reclaim_error,
            r.io_backend.no_credit, m.unexpected_self, m.rx_failed, m.filtered,
            m.stop_discarded, m.observations, m.sample_overflow, m.submit_late,
            m.scan_failed, m.event_expired,
        );
        os::printf(
            c"retained_delivery fetch_calls=%llu fetch_repeats=%llu deliveries=%llu undelivered=%llu driver_unknown=%llu self_take=%llu self_legacy=%llu poll_ready=%llu poll_error=%llu trace_overflow=%llu\n".as_ptr(),
            m.fetch_calls, m.fetch_repeats, m.deliveries, m.undelivered, m.driver_unknown,
            m.self_take, m.self_legacy, m.poll_ready, m.poll_error, m.trace_overflow,
        );
        cost_report(c"empty", &mut m.empty_cost);
        cost_report(c"frame", &mut m.frame_cost);
        os::printf(
            c"retained_scan_summary count=%llu min_gap_us=%.3f max_gap_us=%.3f advertiser_wait_us=70000 miss_wait_us=90000 window_us=500 repeat_coverage=not_guaranteed\n".as_ptr(),
            m.scan_count, m.scan_gap_min as f64 / 4.0, m.scan_gap_max as f64 / 4.0,
        );
        let fatal = if m.fatal.is_null() {
            c"none".as_ptr()
        } else {
            m.fatal
        };
        os::printf(
            c"retained_exit fatal=%s outstanding=%d queued=%d\n".as_ptr(),
            fatal,
            r.io_backend.event_pending,
            m.queued,
        );
        if m.audit_requested != 0 {
            let w = &m.audit_observation;
            os::printf(
                c"retained_fetch_audit requested=%u completed=%u result=%llu frame=%llu session=%llu epoch=%llu profile=%u event=%llu\n".as_ptr(),
                m.audit_requested, m.audit_done, w.result_id, w.ref_, w.session, w.epoch, w.profile_gen, w.event_id,
            );
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_retained_cal_interval(
    cal: *const a::radio_cal,
    now: i64,
    origin: i64,
    end: i64,
    ttl: i64,
) -> i32 {
    let Some(cal) = (unsafe { cal.as_ref() }) else {
        return 0;
    };
    i32::from(
        cal.valid != 0
            && cal.last_sample >= 0
            && ttl >= 0
            && cal.last_sample <= i64::MAX - ttl
            && now >= cal.last_sample
            && now - cal.last_sample <= ttl
            && origin >= cal.last_sample
            && end >= origin
            && end <= cal.last_sample + ttl,
    )
}

#[cfg(test)]
mod tests {
    extern crate std;

    use super::*;
    use std::{boxed::Box, io::Write, os::fd::AsRawFd, os::unix::net::UnixStream};

    #[test]
    fn failed_duplicate_has_no_link_or_delivery_effects() {
        use crate::pl_receipts::discarded_duplicate;
        let duplicate = a::slio_result {
            result_kind: (a::SLIO_RESULT_RX as u16).to_le(),
            status: (a::SLIO_FAILED as u16).to_le(),
            reason: a::SLIO_REASON_DUPLICATE.to_le(),
            crc_state: 0x22,
            result_id: 13864u64.to_le(),
            ..Default::default()
        };
        assert!(discarded_duplicate(&duplicate));
        for bad in [
            a::slio_result {
                valid_flags: a::SLIO_VALID_LINK_STATE.to_le(),
                ..duplicate
            },
            a::slio_result {
                actual_length: 1,
                ..duplicate
            },
            a::slio_result {
                mic_state: a::SLIO_CHECK_FAIL as u8,
                ..duplicate
            },
            a::slio_result {
                reason: a::SLIO_REASON_MIC_FAIL.to_le(),
                ..duplicate
            },
            a::slio_result {
                rx_frame_ref: a::slio_ref {
                    id: 1,
                    ..Default::default()
                },
                ..duplicate
            },
            a::slio_result {
                peer_ack: 1,
                ..duplicate
            },
        ] {
            assert!(!discarded_duplicate(&bad));
        }
    }

    #[test]
    fn idle_rechecks_a_readable_fd_and_prioritizes_local_work() {
        let (reader, mut writer) = UnixStream::pair().unwrap();
        writer.write_all(&[1]).unwrap();
        let mut r = unsafe { Box::<a::sle_radio_pl_io>::new_zeroed().assume_init() };
        r.fd = reader.as_raw_fd();
        r.io_backend.retained = 1;
        r.io_backend.event_pending = 1;
        unsafe {
            assert_eq!(sle_radio_pl_io_retained_idle(&mut *r, 0), os::POLLIN as i32);
            assert_eq!(sle_radio_pl_io_retained_idle(&mut *r, 0), os::POLLIN as i32);
            r.retained.queued = 1;
            assert_eq!(sle_radio_pl_io_retained_idle(&mut *r, 0), os::POLLIN as i32);
            r.io_backend.event_pending = 0;
            r.retained.recovering = 1;
            assert_eq!(sle_radio_pl_io_retained_idle(&mut *r, 0), 0);
            r.retained.queued = 0;
            assert_eq!(sle_radio_pl_io_retained_idle(&mut *r, 0), os::POLLIN as i32);
            r.retained.stage = 1;
            assert_eq!(sle_radio_pl_io_retained_idle(&mut *r, 0), 0);
        }
        assert_eq!(r.retained.poll_ready, 4);
    }

    #[test]
    fn collect_skips_fetch_on_a_quiet_fd_before_deadline() {
        let (reader, _writer) = UnixStream::pair().unwrap();
        let mut r = unsafe { Box::<a::sle_radio_pl_io>::new_zeroed().assume_init() };
        r.fd = reader.as_raw_fd();
        r.io_backend.retained = 1;
        r.io_backend.event_pending = 1;
        r.event_deadline_ns = u64::MAX;
        assert_eq!(unsafe { sle_pl_retained_collect(&mut *r) }, 0);
        assert_eq!(r.retained.fetch_calls, 0);
        assert_eq!(r.io_backend.event_pending, 1);
        // The final deadline check bypasses readiness. The socket deliberately
        // has no device ioctl, so ENOTTY proves that FETCH was attempted.
        assert_eq!(
            unsafe { retained_collect_at_deadline(&mut *r) },
            -(a::ENOTTY as i32)
        );
        assert_eq!(r.retained.fetch_calls, 1);
        assert_eq!(r.io_backend.event_pending, 1);
    }
}
