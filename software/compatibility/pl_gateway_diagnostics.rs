// SPDX-License-Identifier: AGPL-3.0-only

//! G retained diagnostics and bounded per-event storage.
use crate::pl_storage::{begin_event, load_event, sle_pl_io_store_put};
use core::{
    ffi::{c_char, c_void},
    ptr,
};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_gateway_abi as a};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_g_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
unsafe fn retained_record(
    p: *mut a::pl_g_app,
    kind: *const c_char,
    w: &a::sle_pl_io_retained_word,
) {
    unsafe {
        crate::pl_retained::record_result(
            a::pl_g_record,
            p,
            kind,
            &*(core::ptr::from_ref(w).cast()),
        );
    }
}

unsafe extern "C" fn stop_trace(ctx: *mut c_void, s: *const a::slio_stop) {
    unsafe {
        crate::pl_retained::record_stop(a::pl_g_record, ctx.cast(), &*s.cast());
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_retained_startup(p: *mut a::pl_g_app) -> i32 {
    unsafe {
        (*p).r.trace_result = Some(retained_trace);
        (*p).r.trace_stop = Some(stop_trace);
        (*p).r.retained_trace_ctx = p.cast();
        (*p).r.retained.cal = &raw const (*p).cal;
        crate::pl_retained::recover_and_record(a::pl_g_record, p, (&raw mut (*p).r).cast())
    }
}

const CAL_TTL: i64 = (e::RADIO_FS / 4) as i64;
unsafe fn cal_record(p: *mut a::pl_g_app, e: &a::pl_g_event) {
    unsafe {
        trace!(p,c"retained_calibration_interval",c",\"reason\":\"calibration_interval_expired\",\"start\":%lld,\"end\":%lld,\"origin\":%lld,\"event_end\":%lld,\"now\":%lld,\"ttl\":%lld",e.cal_start,e.cal_end,e.cal_origin,e.cal_event_end,e.cal_now,CAL_TTL);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_retained_cal_guard(
    p: *mut a::pl_g_app,
    now: i64,
    origin: i64,
    end: i64,
) -> i32 {
    unsafe { crate::pl_retained::cal_guard!(p, now, origin, end, CAL_TTL, cal_record) }
}

unsafe fn event_at(p: *mut a::pl_g_app, k: u32) -> *const a::pl_g_event {
    unsafe {
        load_event!(
            p,
            k,
            a::pl_g_options_value.compact_records,
            &raw const (*p).decoded
        )
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_retained_record(
    p: *mut a::pl_g_app,
    kind: *const c_char,
    w: *const a::sle_pl_io_retained_word,
) {
    unsafe {
        retained_record(p, kind, &*w);
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn pl_g_retained_result_name(kind: u32) -> *const c_char {
    crate::pl_retained::result_name(kind).as_ptr()
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_retained_cal_record(
    p: *mut a::pl_g_app,
    event: *const a::pl_g_event,
) {
    unsafe {
        cal_record(p, &*event);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_tx_terminal_log(
    p: *mut a::pl_g_app,
    t: *const a::pl_g_tx_record,
    deferred: i32,
) {
    unsafe {
        let t = &*t;
        trace!(p,c"pl_io_tx_terminal",c",\"job\":%llu,\"state\":\"%s\",\"code\":%u,\"gate\":%lld,\"first_dac\":%lld,\"observed_mono_ns\":%lld,\"event_action\":%u,\"deferred_log\":%s",t.job,if t.state==pl::SLE_PL_IO_TX_DONE as i32{c"done"}else{c"late"}.as_ptr(),t.code,t.gate,t.first_dac,t.observed_ns,t.action,if deferred!=0{c"true"}else{c"false"}.as_ptr());
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_retained_access_observation(p: *const a::pl_g_app) -> i32 {
    unsafe {
        if (*p).r.link != 0 {
            return 0;
        }
        i32::from(
            ((*p).r.io_backend.event_action == pl::SLIO_RX_ONLY
                && (*p).r.retained.scan_close != i64::MAX)
                || ((*p).r.io_backend.event_action == pl::SLIO_TX_FIRST_RX
                    && (*p).r.retained.a1_open > 0),
        )
    }
}
unsafe extern "C" fn retained_trace(
    ctx: *mut c_void,
    kind: *const c_char,
    w: *const a::sle_pl_io_retained_word,
) {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        if (*p).quiet == 0 && pl_g_retained_access_observation(p) != 0 {
            if (*p).access_result_count < 4 {
                (*p).access_results[(*p).access_result_count as usize] = *w;
                (*p).access_result_count += 1;
                return;
            }
            (*p).r.retained.trace_overflow += 1;
            (*p).r.retained.fatal = c"access_result_export_capacity".as_ptr();
            return;
        }
        if (*p).quiet == 0 {
            retained_record(p, kind, &*w);
            return;
        }
        let n = (*p).active;
        if !n.is_null() && (*n).retained_count < 4 {
            (*n).retained_words[(*n).retained_count as usize] = *w;
            (*n).retained_count += 1;
            return;
        }
        (*p).r.retained.trace_overflow += 1;
        (*p).r.retained.fatal = c"result_export_capacity".as_ptr();
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_retained_access_flush(p: *mut a::pl_g_app) {
    unsafe {
        if (*p).access_tx_valid != 0 {
            pl_g_tx_terminal_log(p, &raw const (*p).access_tx, 1);
            (*p).access_tx_valid = 0;
        }
        for i in 0..(*p).access_result_count as usize {
            let w = &(*p).access_results[i];
            retained_record(
                p,
                crate::pl_retained::result_name(u32::from(w.kind)).as_ptr(),
                w,
            );
        }
        (*p).access_result_count = 0;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_event_at(p: *const a::pl_g_app, k: u32) -> *const a::pl_g_event {
    unsafe { event_at(p.cast_mut(), k) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_event_begin(
    p: *mut a::pl_g_app,
    tx: *const a::sle_link_tx_t,
) -> *mut a::pl_g_event {
    unsafe {
        let opt = (&raw const a::pl_g_options_value).read();
        let tx = &*tx;
        if (*p).n_started >= opt.events as u32 || tx.k != i64::from((*p).n_started) {
            return ptr::null_mut();
        }
        if opt.compact_records != 0 && !(*p).active.is_null() {
            let saved = (*p).active;
            if sle_pl_io_store_put((&raw mut (*p).store).cast(), saved.cast()) != 0 {
                (*p).err = -(pl::ENOSPC as i32);
                return ptr::null_mut();
            }
        }
        let n = begin_event!(p, tx, opt.compact_records);
        (*n).write_seq = -1;
        (*n).reply_offset = i64::MIN;
        (*p).active = n;
        n
    }
}
