// SPDX-License-Identifier: AGPL-3.0-only

//! Bounded PL T timing capture and post-STOP diagnostic export.
use crate::{
    iio::sle_iio_now_ns as mono,
    pl_recovery::sle_radio_pl_io_retained_recover,
    pl_storage::{sle_pl_io_store_get, sle_pl_io_store_put},
};
use core::{
    ffi::{CStr, c_char, c_void},
    ptr,
};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_terminal_abi as a, runtime_abi as os};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_t_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
const TX_CAP: usize = a::TX_TRACE_CAP as usize;
const ADV_CAP: usize = a::ADV_TRACE_CAP as usize;
const PHASES: [&CStr; 14] = [
    c"ensure",
    c"heal_rx_tune",
    c"rx_tune",
    c"tx_tune",
    c"ensure_settle",
    c"stop_start2",
    c"record",
    c"pre_settle",
    c"schedule_head",
    c"head",
    c"index",
    c"submit_settle",
    c"submit",
    c"post_settle",
];
const STARTUP: [&CStr; 9] = [
    c"main",
    c"args",
    c"log",
    c"rx_check",
    c"open_begin",
    c"open_end",
    c"gain_begin",
    c"gain_end",
    c"cal_begin",
];
#[unsafe(no_mangle)]
pub static mut pl_t_options_value: a::pl_t_options = a::pl_t_options {
    local: [0xc2, 0x53, 0x4c, 0x45, 0, 0x20],
    seconds: 60,
    connect_seconds: 30,
    hold_seconds: 6,
    tx_lead_us: 400,
    rx_gain_db: 20,
    access_response_us: a::T_RSP_US as i32,
    tx_gain: c"-10".as_ptr(),
    prepare_us: 1000,
    fire_us: 400,
    guard_us: 100,
    recover_us: 4500,
    diag_events: -1,
    cpu: 1,
    fifo_prio: 80,
    // This C ABI options record consists only of integers and nullable pointers.
    ..unsafe { core::mem::zeroed() }
};
#[unsafe(no_mangle)]
pub static mut pl_t_interrupted: i32 = 0;
#[allow(clippy::unnecessary_cast)] // libc long is 32 bits on ARM and 64 bits on the host.
unsafe fn usage() -> Option<(i64, i64, i64)> {
    unsafe {
        let mut cpu = os::timespec::default();
        let mut usage = os::rusage::default();
        if os::clock_gettime(os::CLOCK_THREAD_CPUTIME_ID as i32, &mut cpu) != 0
            || os::getrusage(os::__rusage_who_RUSAGE_THREAD, &mut usage) != 0
        {
            return None;
        }
        Some((
            cpu.tv_sec as i64 * 1_000_000_000 + cpu.tv_nsec as i64,
            usage.__bindgen_anon_13.ru_nvcsw as i64,
            usage.__bindgen_anon_14.ru_nivcsw as i64,
        ))
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_tx_phase_edge(t: *mut a::pl_t_tx_trace, phase: u32, edge: u32) {
    unsafe {
        if t.is_null() {
            return;
        }
        let saved = *os::__errno_location();
        let p = &mut (*t).phase[phase as usize];
        let edge = edge as usize;
        if edge == 0 {
            p.ns[edge] = mono();
        }
        if matches!(
            phase,
            a::JT_HEAL_RX | a::JT_RX_TUNE | a::JT_TX_TUNE | a::JT_RESTART | a::JT_SUBMIT
        ) && let Some((cpu, nv, niv)) = usage()
        {
            p.cpu_ns[edge] = cpu;
            p.nvcsw[edge] = nv;
            p.nivcsw[edge] = niv;
            p.usage_valid[edge] = 1;
        }
        if edge != 0 {
            p.ns[edge] = mono();
        }
        *os::__errno_location() = saved;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_tx_trace_begin(
    p: *mut a::pl_t_app,
    class: *const c_char,
    advertisement: u32,
) -> *mut a::pl_t_tx_trace {
    unsafe {
        let t = (*p).tx_traces.add((*p).tx_trace_total as usize % TX_CAP);
        (*p).tx_trace_total += 1;
        t.write(a::pl_t_tx_trace {
            sequence: (*p).tx_trace_total,
            class,
            advertisement,
            head: -1,
            schedule_head: -1,
            first: -1,
            actual: -1,
            code: -1,
            terminal: c"not_submitted".as_ptr(),
            begin_ns: mono(),
            ..Default::default()
        });
        (*p).tx_active = t;
        t
    }
}
unsafe fn adv_usage(t: *mut a::pl_t_adv_trace, edge: usize) {
    unsafe {
        let saved = *os::__errno_location();
        if let Some((cpu, nv, niv)) = usage() {
            (*t).cpu_ns[edge] = cpu;
            (*t).nvcsw[edge] = nv;
            (*t).nivcsw[edge] = niv;
            (*t).usage_valid[edge] = 1;
        }
        *os::__errno_location() = saved;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_adv_trace_begin(
    p: *mut a::pl_t_app,
    sync: i64,
    witness: i32,
) -> *mut a::pl_t_adv_trace {
    unsafe {
        let mut i = (*p).adv_trace_count as usize;
        if i < ADV_CAP {
            (*p).adv_trace_count += 1;
        } else {
            i = ADV_CAP - 1;
            (*p).adv_trace_dropped += 1;
        }
        let t = (*p).adv_traces.add(i);
        t.write(a::pl_t_adv_trace {
            advertisement: (*p).adverts,
            witness,
            miss_run: (*p).adv_miss_run,
            rx_sync: sync + 80000,
            offset: (*p).cal.offset,
            head: -1,
            first: -1,
            required_lead: i64::from(a::pl_t_options_value.tx_lead_us) * 4,
            ..Default::default()
        });
        (*t).ns[a::AT_BEGIN as usize] = mono();
        adv_usage(t, 0);
        (*p).adv_active = t;
        t
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_adv_trace_end(p: *mut a::pl_t_app) {
    unsafe {
        let t = (*p).adv_active;
        if t.is_null() {
            return;
        }
        adv_usage(t, 1);
        (*t).ns[a::AT_END as usize] = mono();
        (*p).adv_active = ptr::null_mut();
    }
}
unsafe fn retained_record(
    p: *mut a::pl_t_app,
    kind: *const c_char,
    w: &a::sle_pl_io_retained_word,
) {
    unsafe {
        crate::pl_retained::record_result(
            a::pl_t_record,
            p,
            kind,
            &*(core::ptr::from_ref(w).cast()),
        );
    }
}

unsafe extern "C" fn retained_trace(
    ctx: *mut c_void,
    kind: *const c_char,
    w: *const a::sle_pl_io_retained_word,
) {
    unsafe {
        let p = ctx.cast::<a::pl_t_app>();
        if a::pl_t_options_value.phy_instant != 0 && !(*p).link.is_null() {
            match u32::from((*w).kind) {
                pl::SLIO_RESULT_EVENT => (*p).phy_event_receipt = *w,
                pl::SLIO_RESULT_RX if (*w).valid & pl::SLIO_VALID_LINK_STATE != 0 => {
                    (*p).phy_peer_receipt = *w;
                }
                _ => {}
            }
        }
        if (*p).quiet == 0 {
            retained_record(p, kind, &*w);
            return;
        }
        let active = (*p).active;
        if !active.is_null() && (*active).retained_count < 4 {
            (*active).retained_words[(*active).retained_count as usize] = *w;
            (*active).retained_count += 1;
            return;
        }
        (*(*p).r).retained.trace_overflow += 1;
        (*(*p).r).retained.fatal = c"result_export_capacity".as_ptr();
    }
}
unsafe extern "C" fn stop_trace(ctx: *mut c_void, s: *const a::slio_stop) {
    unsafe {
        crate::pl_retained::record_stop(a::pl_t_record, ctx.cast(), &*s.cast());
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_retained_startup(p: *mut a::pl_t_app) -> i32 {
    unsafe {
        (*(*p).r).trace_result = Some(retained_trace);
        (*(*p).r).trace_stop = Some(stop_trace);
        (*(*p).r).retained_trace_ctx = p.cast();
        (*(*p).r).retained.cal = &raw const (*p).cal;
        let mut rec = pl::sle_pl_io_retained_recovery::default();
        let err = sle_radio_pl_io_retained_recover((*p).r.cast(), &mut rec);
        let why = if !rec.reason.is_null() {
            rec.reason
        } else if rec.retained != 0 {
            c"recovered".as_ptr()
        } else {
            c"ordinary_open".as_ptr()
        };
        trace!(p,c"retained_recovery",c",\"retained\":%d,\"session\":%llu,\"epoch\":%llu,\"profile_gen\":%u,\"command_high\":%llu,\"results\":%u,\"frames\":%u,\"unknown\":%u,\"end\":%d,\"error\":%d,\"reason\":\"%s\"",rec.retained,rec.session,rec.epoch,rec.profile_gen,rec.command,rec.results,rec.frames,rec.unknown,rec.end,err,why);
        err
    }
}
unsafe fn cal_record(p: *mut a::pl_t_app, e: &a::pl_t_event) {
    unsafe {
        trace!(p,c"retained_calibration_interval",c",\"reason\":\"calibration_interval_expired\",\"start\":%lld,\"end\":%lld,\"origin\":%lld,\"event_end\":%lld,\"now\":%lld,\"ttl\":%lld",e.cal_start,e.cal_end,e.cal_origin,e.cal_event_end,e.cal_now,i64::from(a::CAL_TTL));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_retained_cal_guard(
    p: *mut a::pl_t_app,
    now: i64,
    origin: i64,
    end: i64,
) -> i32 {
    unsafe {
        if crate::pl_retained::sle_pl_io_retained_cal_interval(
            (&raw const (*p).cal).cast(),
            now,
            origin,
            end,
            i64::from(a::CAL_TTL),
        ) != 0
        {
            return 1;
        }
        let mut scratch = a::pl_t_event::default();
        let active = (*p).active;
        let e = if active.is_null() {
            &mut scratch
        } else {
            &mut *active
        };
        e.cal_rejected = 1;
        e.cal_start = (*p).cal.last_sample;
        e.cal_end = (*p)
            .cal
            .last_sample
            .checked_add(i64::from(a::CAL_TTL))
            .unwrap_or(-1);
        e.cal_origin = origin;
        e.cal_event_end = end;
        e.cal_now = now;
        if (*p).quiet == 0 {
            cal_record(p, e);
        }
        0
    }
}
unsafe fn tx_record(p: *mut a::pl_t_app, t: &a::pl_t_tx_trace) {
    unsafe {
        trace!(p,c"tx_trace",c",\"sequence\":%llu,\"class\":\"%s\",\"job\":%llu,\"adv\":%u,\"terminal\":\"%s\",\"tx_code\":%d,\"schedule_head\":%lld,\"head\":%lld,\"first\":%lld,\"tx_actual\":%lld,\"first_dac\":%lld,\"index_checked\":%d,\"index_result\":%d,\"index_reason\":\"%s\",\"submit_result\":%d,\"poll_result\":%d,\"polls\":%u,\"begin_ns\":%lld,\"submit_end_ns\":%lld,\"terminal_poll_ns\":[%lld,%lld]",t.sequence,t.class,t.job,t.advertisement,t.terminal,t.code,t.schedule_head,t.head,t.first,t.actual,t.actual,t.index_checked,t.index_result,if t.index_checked!=0{e::radio_result_name(t.index_result)}else{c"not_checked".as_ptr()},t.submit_result,t.poll_result,t.polls,t.begin_ns,t.submit_end_ns,t.poll_ns[0],t.poll_ns[1]);
        for (phase, name) in t.phase.iter().zip(PHASES) {
            if phase.ns[0] == 0 {
                continue;
            }
            trace!(p,c"tx_phase",c",\"sequence\":%llu,\"phase\":\"%s\",\"stamps_ns\":[%lld,%lld],\"usage_valid\":[%d,%d],\"cpu_ns\":[%lld,%lld],\"nvcsw\":[%lld,%lld],\"nivcsw\":[%lld,%lld]",t.sequence,name.as_ptr(),phase.ns[0],phase.ns[1],phase.usage_valid[0],phase.usage_valid[1],phase.cpu_ns[0],phase.cpu_ns[1],phase.nvcsw[0],phase.nvcsw[1],phase.nivcsw[0],phase.nivcsw[1]);
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_tx_trace_records(p: *mut a::pl_t_app, stopped: i32) {
    unsafe {
        let quiet = (*p).quiet;
        (*p).quiet = 0;
        let count = (*p).tx_trace_total.min(TX_CAP as u64);
        trace!(p,c"tx_trace_summary",c",\"version\":1,\"count\":%u,\"capacity\":%u,\"dropped\":%llu,\"stop\":%d,\"clock\":\"CLOCK_MONOTONIC\",\"cpu_clock\":\"CLOCK_THREAD_CPUTIME_ID\",\"usage_scope\":\"RUSAGE_THREAD\",\"storage_bytes\":%zu,\"usage_calls_per_phase\":4,\"sampling_note\":\"Each measured phase adds 2 wall clocks, 2 thread CPU clocks and 2 getrusage calls; wall includes sampling, endpoints are not atomic; target overhead unmeasured. Polls add one wall clock before each pending poll and one on detection/error, no usage sampling.\"",count as u32,TX_CAP as u32,(*p).tx_trace_total-count,stopped,size_of::<[a::pl_t_tx_trace;TX_CAP]>());
        for (j, name) in STARTUP.iter().enumerate() {
            trace!(
                p,
                c"tx_startup",
                c",\"phase\":\"%s\",\"stamp_ns\":%lld",
                name.as_ptr(),
                (*p).startup_ns[j]
            );
        }
        for i in (*p).tx_trace_total - count..(*p).tx_trace_total {
            tx_record(p, &*(*p).tx_traces.add(i as usize % TX_CAP));
        }
        (*p).quiet = quiet;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_adv_trace_records(p: *mut a::pl_t_app, stopped: i32) {
    unsafe {
        let quiet = (*p).quiet;
        (*p).quiet = 0;
        trace!(
            p,
            c"adv_trace_summary",
            c",\"count\":%u,\"capacity\":%u,\"dropped\":%u,\"stop\":%d",
            (*p).adv_trace_count,
            ADV_CAP as u32,
            (*p).adv_trace_dropped,
            stopped
        );
        for i in 0..(*p).adv_trace_count as usize {
            let t = &*(*p).adv_traces.add(i);
            trace!(p,c"adv_trace",c",\"adv\":%u,\"clock\":\"CLOCK_MONOTONIC\",\"cpu_clock\":\"CLOCK_THREAD_CPUTIME_ID\",\"usage_scope\":\"RUSAGE_THREAD\",\"logging\":\"existing_record\",\"witness\":%d,\"miss_run\":%u,\"rx_sync\":%lld,\"cal_offset\":%lld,\"head\":%lld,\"first\":%lld,\"required_lead\":%lld,\"restarted\":%d,\"index_checked\":%d,\"index_result\":%d,\"index_reason\":\"%s\",\"usage_valid\":[%d,%d],\"cpu_ns\":[%lld,%lld],\"nvcsw\":[%lld,%lld],\"nivcsw\":[%lld,%lld],\"stamps_ns\":[%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld]",t.advertisement,t.witness,t.miss_run,t.rx_sync,t.offset,t.head,t.first,t.required_lead,t.restarted,t.index_checked,t.index_result,if t.index_checked!=0{e::radio_result_name(t.index_result)}else{c"not_checked".as_ptr()},t.usage_valid[0],t.usage_valid[1],t.cpu_ns[0],t.cpu_ns[1],t.nvcsw[0],t.nvcsw[1],t.nivcsw[0],t.nivcsw[1],t.ns[0],t.ns[1],t.ns[2],t.ns[3],t.ns[4],t.ns[5],t.ns[6],t.ns[7],t.ns[8],t.ns[9],t.ns[10],t.ns[11],t.ns[12],t.ns[13],t.ns[14]);
        }
        (*p).quiet = quiet;
    }
}
unsafe fn counter_at(p: *mut a::pl_t_app, i: u32) -> *mut a::pl_t_counter {
    unsafe {
        if a::pl_t_options_value.events != 0 {
            (*p).n_counters
                .add(if a::pl_t_options_value.compact_records != 0 && i >= 2 {
                    2 + i as usize % 2
                } else {
                    i as usize
                })
        } else {
            (&raw mut (*p).counters)
                .cast::<a::pl_t_counter>()
                .add(i as usize)
        }
    }
}
unsafe fn event_at(p: *mut a::pl_t_app, k: u32) -> *const a::pl_t_event {
    unsafe {
        if a::pl_t_options_value.compact_records == 0 {
            return (*p).n_events.add(k as usize);
        }
        if !(*p).active.is_null() && k == (*(*p).active).k as u32 {
            return (*p).active;
        }
        let decoded = &raw mut (*p).decoded;
        decoded.write_bytes(0, 1);
        if k < (*p).n_started
            && sle_pl_io_store_get((&raw mut (*p).store).cast(), k, decoded.cast()) != 0
        {
            decoded.write_bytes(0, 1);
            (*p).err = -(pl::EIO as i32);
        }
        &raw const (*decoded).event
    }
}
unsafe fn counter_record_at(p: *mut a::pl_t_app, i: u32) -> *const a::pl_t_counter {
    unsafe {
        if a::pl_t_options_value.compact_records == 0
            || i < 2
            || (!(*p).active.is_null() && (i - 2) / 2 == (*(*p).active).k as u32)
        {
            return counter_at(p, i);
        }
        event_at(p, (i - 2) / 2);
        &raw const (*p).decoded.counters[i as usize % 2]
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_event_begin(
    p: *mut a::pl_t_app,
    tx: *const a::sle_link_tx_t,
) -> *mut a::pl_t_event {
    unsafe {
        let opt = (&raw const a::pl_t_options_value).read();
        let tx = &*tx;
        if (*p).n_started >= opt.events as u32 || tx.k != i64::from((*p).n_started) {
            return ptr::null_mut();
        }
        if opt.compact_records != 0 && !(*p).active.is_null() {
            let saved = a::pl_t_saved {
                event: *(*p).active,
                counters: [*counter_at(p, 2), *counter_at(p, 3)],
            };
            if sle_pl_io_store_put((&raw mut (*p).store).cast(), (&raw const saved).cast()) != 0 {
                (*p).err = -(pl::ENOSPC as i32);
                return ptr::null_mut();
            }
        }
        let e = (*p).n_events.add(if opt.compact_records != 0 {
            0
        } else {
            (*p).n_started as usize
        });
        (*p).n_started += 1;
        if opt.compact_records != 0 {
            e.write_bytes(0, 1);
            (*p).n_counters.add(2).write_bytes(0, 2);
        }
        (*e).present = 1;
        (*e).k = tx.k;
        (*e).phys = tx.ev.phys as u32;
        (*e).mhz = tx.ev.mhz as u32;
        (*e).seed = u32::from(tx.ev.white_seed);
        (*e).sync = crate::clock::sle_ns_to_samples(tx.ev.t_ns, e::RADIO_FS);
        (*e).gate = -1;
        (*e).anchor = -1;
        (*e).first_dac = -1;
        (*e).peer_rx_tag = -1;
        (*e).peer_sync = (*e).sync;
        (*e).peer_error = i64::MIN;
        (*e).peer_tracking = (*p).peer_tracking;
        (*e).peer_offset = (*p).peer_clock.offset;
        (*e).peer_offset_next = (*p).peer_clock.offset;
        (*e).submit_slack = i64::MIN;
        (*e).selected_ns = mono();
        (*e).outcome = c"incomplete".as_ptr();
        (*e).tx.class = c"event".as_ptr();
        (*e).tx.terminal = c"not_submitted".as_ptr();
        (*e).tx.sequence = (*p).tx_trace_total + 1 + (*e).k as u64;
        (*e).tx.begin_ns = (*e).selected_ns;
        (*e).tx.head = -1;
        (*e).tx.schedule_head = -1;
        (*e).tx.first = -1;
        (*e).tx.actual = -1;
        (*e).tx.code = -1;
        (*p).tx_active = &raw mut (*e).tx;
        (*p).active = e;
        e
    }
}
fn diagnostic(opt: &a::pl_t_options, k: i32, e: &a::pl_t_event) -> bool {
    opt.diag_events < 0
        || k < opt.diag_events
        || e.complete == 0
        || e.retx != 0
        || unsafe { CStr::from_ptr(e.outcome) != c"acked" }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_bounded_records(
    p: *mut a::pl_t_app,
    stopped: i32,
    reason: *const c_char,
) {
    unsafe {
        let opt = (&raw const a::pl_t_options_value).read();
        (*p).quiet = 0;
        let first = &*event_at(p, 0);
        if !(*p).deferred_error.is_null() {
            trace!(
                p,
                c"pl_io_error",
                c",\"reason\":\"%s\",\"errno\":%d",
                (*p).deferred_error,
                -(*p).deferred_errno
            );
        }
        trace!(p,c"bounded_events_timing",c",\"clock\":\"CLOCK_MONOTONIC\",\"accepted_ns\":%lld,\"recall_applied\":%d,\"recall_start_ns\":%lld,\"recall_end_ns\":%lld,\"first_event_prepare_ns\":%lld,\"tune_start_ns\":%lld,\"tune_end_ns\":%lld,\"rx_start_ns\":%lld,\"rx_end_ns\":%lld,\"connection_begin_ns\":%lld,\"period_ns\":%lld,\"requested_events\":%d,\"diag_events\":%d,\"stop\":%d,\"reason\":\"%s\"",(*p).accepted_ns,(*p).recall_applied,(*p).recall_start_ns,(*p).recall_end_ns,first.prepare_ns,first.tune_start_ns,first.tune_end_ns,first.rx_start_ns,first.rx_end_ns,(*p).connection_ns,(*p).period_ns,opt.events,opt.diag_events,stopped,if reason.is_null(){c"".as_ptr()}else{reason});
        let mut count = 0u32;
        for k in 0..opt.events {
            let e = &*event_at(p, k as u32);
            count += u32::from(e.present != 0 && diagnostic(&opt, k, e));
        }
        trace!(p,c"bounded_events_diag_summary",c",\"requested_events\":%d,\"started\":%u,\"emitted\":%u,\"omitted\":%u,\"diag_events\":%d",opt.events,(*p).n_started,count,(*p).n_started-count,opt.diag_events);
        for k in 0..opt.events {
            let e = &*event_at(p, k as u32);
            if e.present == 0 {
                trace!(p, c"bounded_events_event_missing", c",\"k\":%d", k);
                continue;
            }
            if e.reverse_valid != 0 {
                trace!(
                    p,
                    c"lmac_reverse",
                    c",\"k\":%lld,\"id\":%u,\"byte\":%u,\"played\":%u",
                    e.k,
                    e.reverse_id,
                    e.reverse_byte,
                    e.played
                );
            }
            for word in &e.retained_words[..e.retained_count as usize] {
                retained_record(
                    p,
                    crate::pl_retained::result_name(u32::from(word.kind)).as_ptr(),
                    word,
                );
            }
            if e.cal_rejected != 0 {
                cal_record(p, e);
            }
            let mut payload = [0; 39];
            crate::g_engine::hex(&mut payload, e.payload.as_ptr(), 19);
            let mut slack = [0; 192];
            os::snprintf(slack.as_mut_ptr(),slack.len() as _,c",\"event_backend\":\"v1\",\"submit_slack\":%lld,\"submit_slack_basis\":\"software\",\"submit_slack_valid\":%d".as_ptr(),e.submit_slack,i32::from(e.submit_slack!=i64::MIN));
            trace!(p,c"bounded_events_event",c",\"k\":%lld,\"phys\":%u,\"mhz\":%u,\"seed\":%u,\"sync\":%lld,\"gate\":%lld,\"anchor\":%lld,\"first_dac\":%lld,\"peer_rx_tag\":%lld,\"peer_tracking\":%d,\"peer_sync\":%lld,\"peer_offset\":%lld,\"peer_offset_next\":%lld,\"peer_error\":%lld,\"peer_error_valid\":%d,\"peer_slew_limited\":%d,\"tx_sn\":%u,\"tx_nesn\":%u,\"rx_sn\":%u,\"rx_nesn\":%u,\"tx_empty\":%u,\"rx_empty\":%u,\"length\":%u,\"retx\":%u,\"played\":%u,\"peer\":%u,\"acked\":%u,\"delivered\":%u,\"duplicates\":%u,\"identity\":%u,\"payload_valid\":%d,\"payload\":\"%s\",\"complete\":%d,\"outcome\":\"%s\",\"selected_ns\":%lld,\"prepare_ns\":%lld,\"tune_start_ns\":%lld,\"tune_end_ns\":%lld,\"rx_start_ns\":%lld,\"rx_end_ns\":%lld,\"rx_restarted\":%u,\"done_ns\":%lld%s,\"tx_tune_ns\":%lld",e.k,e.phys,e.mhz,e.seed,e.sync,e.gate,e.anchor,e.first_dac,e.peer_rx_tag,e.peer_tracking,e.peer_sync,e.peer_offset,e.peer_offset_next,e.peer_error,e.peer_error_valid,e.peer_slew_limited,e.tx_sn,e.tx_nesn,e.rx_sn,e.rx_nesn,e.tx_empty,e.rx_empty,e.len,e.retx,e.played,e.peer,e.acked,e.delivered,e.duplicates,e.identity,e.payload_valid,payload.as_ptr(),e.complete,e.outcome,e.selected_ns,e.prepare_ns,e.tune_start_ns,e.tune_end_ns,e.rx_start_ns,e.rx_end_ns,e.rx_restarted,e.done_ns,slack.as_ptr(),e.tx.phase[a::JT_TX_TUNE as usize].ns[1]-e.tx.phase[a::JT_TX_TUNE as usize].ns[0]);
            if diagnostic(&opt, k, e) {
                tx_record(p, &e.tx);
                trace!(
                    p,
                    c"pl_io_tx",
                    c",\"k\":%d,\"job\":%llu,\"gate\":%lld,\"seed\":%u,\"length\":%u,\"result\":%d",
                    k,
                    e.tx.job,
                    e.gate,
                    e.seed,
                    e.len,
                    e.tx.submit_result
                );
                trace!(
                    p,
                    c"pl_io_tx_terminal",
                    c",\"k\":%d,\"job\":%llu,\"state\":\"%s\",\"code\":%d,\"first_dac\":%lld",
                    k,
                    e.tx.job,
                    e.tx.terminal,
                    e.tx.code,
                    e.first_dac
                );
            }
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_counter_poll(p: *mut a::pl_t_app, i: u32, _boundary: i64) {
    unsafe {
        let c = &mut *counter_at(p, i);
        c.valid = 0;
        c.error = -(pl::EOPNOTSUPP as i32);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_counter_records(p: *mut a::pl_t_app) {
    unsafe {
        if a::pl_t_options_value.events != 0 {
            for i in 0..2 + 2 * a::pl_t_options_value.events as u32 {
                let c = &*counter_record_at(p, i);
                trace!(p,if c.valid!=0{c"bounded_events_counters"}else{c"bounded_events_counters_missing"},c",\"scope\":\"%s\",\"k\":%d,\"edge\":\"%s\",\"error\":%d,\"epoch\":%llu,\"base\":%llu,\"sample\":%llu,\"boundary\":%lld,\"gap\":%u,\"overflow\":%u,\"unsupported\":%u,\"cfg_rejected\":%u,\"crc12\":%u,\"crc24\":%u,\"duplicates\":%u",if i<2{c"access"}else{c"event"}.as_ptr(),if i<2{-1}else{((i-2)/2) as i32},if i%2!=0{c"after"}else{c"before"}.as_ptr(),c.error,c.epoch,c.base,c.sample,c.boundary,c.gap,c.overflow,c.unsupported,c.cfg_rejected,c.crc12,c.crc24,c.duplicates);
            }
            return;
        }
        for i in 0..4 {
            let c = &(*p).counters[i];
            let scope = if i < 2 { c"access" } else { c"event0" };
            let edge = if i % 2 != 0 { c"after" } else { c"before" };
            if c.valid == 0 {
                trace!(
                    p,
                    c"anchor_follow_counters_missing",
                    c",\"scope\":\"%s\",\"edge\":\"%s\",\"error\":%d",
                    scope.as_ptr(),
                    edge.as_ptr(),
                    c.error
                );
                continue;
            }
            trace!(p,c"anchor_follow_counters",c",\"scope\":\"%s\",\"edge\":\"%s\",\"epoch\":%llu,\"base\":%llu,\"sample\":%llu,\"boundary\":%lld,\"gap\":%u,\"overflow\":%u,\"unsupported\":%u,\"cfg_rejected\":%u,\"crc12\":%u,\"crc24\":%u,\"duplicates\":%u",scope.as_ptr(),edge.as_ptr(),c.epoch,c.base,c.sample,c.boundary,c.gap,c.overflow,c.unsupported,c.cfg_rejected,c.crc12,c.crc24,c.duplicates);
        }
    }
}
