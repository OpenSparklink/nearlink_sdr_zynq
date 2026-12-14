// SPDX-License-Identifier: AGPL-3.0-only

//! PL G process lifecycle and finite access/connection attempts.
const USAGE: &core::ffi::CStr = c"usage: %s [--lmac] [--ft2-pilot 4|16] [--fixed-16m (FT1 1M A1 and A2 at 16 MS/s)] [--peer-slot-reply (G FIRST FT2 receive window)] [--connection-format ft1|ft2 (ft2 requires --lmac)] [--connection-rate 1|2|4 (Msym/s, high rates require --lmac)] [--server aa:..] [--local aa:..] [--seconds N] [--attempts N]\n  --retained-fetch-repeat 10: finite --events audit of the first peer RESULT/FRAME before ACK; disabled by default\n  [--tx-lead-us N] [--tx-gain dB(-10..-89)] [--log path]\n  [--order 0(T FIRST)|1] [--g-to-t-max N] [--t-to-g-max N]\n  [--ifs-us N] [--inter-us N] [--event-period N] [--group-period N] [--start-us N]\n  [--timeout-10ms N] [--hop-map 20HEX] [--lid N] [--crc N] [--base-slot N] [--event0-only 0|1]\n  [--diag-events K (0..288000): first K event diagnostics plus anomalies; default all]\n  [--anchor-transfer 0|1: G follows T-first at LL; default 1]\n  [--compact-records 0|1: lossless compressed RAM/gzip; requires --diag-events]\n  [--events N (1..288000): bounded T FIRST / G empty reply, or G FIRST SSAP]\n  [--ssap-write-every E (default 8)] [--ssap-write-len L (8..48, default 16)]\n  [--ll-request feature,version,length,power[,param]: G FIRST SSAP; param must be last and requires --param-update]\n  [--hopmap-update K[:20HEX]: G FIRST SSAP, 0x0013 at K, apply K+6; omitted map keeps current map]\n  [--param-update K:PERIOD[:LATENCY[:TIMEOUT10MS]]: G FIRST SSAP, direct 0x003A at K; param selects 0x0020]\n  --lmac: PL bidirectional owner; G SECOND 1B/19B regression or G FIRST SSAP\n  [--validate-only 1: build/check configuration offline, without radio or scheduler setup]\n  --clock-sample: print CLOCK_MONOTONIC once and exit without setup\n  [--cpu -1|0|1 (default 1; -1: unchanged)] [--fifo-prio 0..99 (default 80; 0: unchanged; >0: FIFO + mlockall)]\n  --log /dev/null disables file logging.\n  [--connect-seconds N (0 = access only)] [--hold-seconds N]\n  [--witness-diag 1 : witness misses never terminate; diagnostic, never passes]\n  [--rx-gain-db N : required manual RX1 gain readback, default 15]\n  [--ssap-mtu N (>=23) [--ssap-write TEXT(1..48 B)] : with --connect-seconds,\n   CMTC + EXCHANGE_INFO, then optional FIND_STRUCTURE/WRITE; pass needs the RSP]\n  [--fastlock-access auto|CH[,CH...] : all 76 AUX profiles or fixed slots, calibrated dual fastlock, one request maximum;\n   with --connect-seconds, events then hop on ordinary LO tuning]\n";
use crate::{
    clock::sle_phys_to_mhz,
    g_access::{sle_ll_g_access_peer_with_calls, sle_ll_g_scan_with_calls},
    g_connection::sle_ll_g_connection_with_calls,
    iio::{sle_iio_now_ns, sle_iio_read, sle_iio_set, sle_iio_write},
    pl_event::sle_radio_pl_io_stop,
    pl_fastlock::{
        restore_access_pincontrol, sle_radio_pl_io_check_slot, sle_radio_pl_io_end_recall,
        sle_radio_pl_io_preload, sle_radio_pl_io_restore_lo,
    },
    pl_gateway_cli::w1,
    pl_node::{sle_pl_node_restore, sle_pl_node_start},
    pl_radio::sle_radio_pl_io_close,
    pl_retained::sle_radio_pl_io_retained_report,
    pl_storage::{sle_pl_io_log_open, sle_pl_io_store_close, sle_pl_io_store_open},
};
use core::{
    ffi::{CStr, c_char, c_void},
    mem::MaybeUninit,
    ptr, slice,
};
use sle_crypto::{engine_abi as alloc, pl_abi as pl, pl_gateway_abi as a, runtime_abi as os};

static mut OWNER: MaybeUninit<a::pl_g_app> = MaybeUninit::zeroed();
const GAIN_PATH: &CStr = c"/sys/bus/iio/devices/iio:device0/out_voltage0_hardwaregain";
macro_rules! trace {
    ($p:expr, $kind:expr, $fmt:expr $(, $arg:expr)* $(,)?) => {
        a::pl_g_record($p, $kind.as_ptr(), $fmt.as_ptr() $(, $arg)*)
    };
}
fn owner() -> *mut a::pl_g_app {
    (&raw mut OWNER).cast()
}
fn interrupted() -> i32 {
    unsafe { (&raw const a::pl_g_interrupted).read_volatile() }
}
fn boolean(v: bool) -> *const c_char {
    if v { c"true" } else { c"false" }.as_ptr()
}
fn or_text(p: *const c_char, alternative: &CStr) -> *const c_char {
    if p.is_null() { alternative.as_ptr() } else { p }
}
unsafe extern "C" fn signal(s: i32) {
    unsafe {
        if interrupted() == 0 {
            (&raw mut a::pl_g_interrupted).write_volatile(s);
        }
    }
}
unsafe extern "C" fn recover(p: *mut c_void) -> i32 {
    unsafe { a::pl_g_retained_startup(p.cast()) }
}
unsafe extern "C" fn check_gain() -> i32 {
    unsafe { crate::pl_node::rx_gain_check(a::pl_g_options_value.rx_gain_db) }
}
unsafe extern "C" fn exit_report() {
    unsafe {
        let p = owner();
        if a::pl_g_options_value.validate_only == 0 {
            (*p).r.io_backend.retained = 1;
            if (*p).r.retained.reported == 0 && (*p).r.retained.fatal.is_null() {
                (*p).r.retained.fatal = c"no_final_report".as_ptr();
            }
            sle_radio_pl_io_retained_report((&raw mut (*p).r).cast());
        }
        if a::pl_g_options_value.events != 0 {
            os::printf(c"error_counts no_reply=%u bodyfail=%u other=%u duplicate=%u prepare_late=%u mismatch=%u\n".as_ptr(), (*p).no_reply, (*p).bodyfail, (*p).other, (*p).duplicate, (*p).prepare_late, (*p).mismatch);
        }
    }
}

unsafe fn close_log(p: *mut a::pl_g_app) {
    unsafe {
        if !(*p).log.is_null() {
            if os::ferror((*p).log.cast()) != 0 {
                (*p).err = -(os::EIO as i32);
            }
            if os::fclose((*p).log.cast()) != 0 {
                (*p).err = -(os::EIO as i32);
            }
            (*p).log = ptr::null_mut();
        }
    }
}
unsafe fn release_storage(p: *mut a::pl_g_app) {
    unsafe {
        sle_pl_io_store_close((&raw mut (*p).store).cast());
        alloc::free((*p).writes.cast());
        (*p).writes = ptr::null_mut();
        alloc::free((*p).n_events.cast());
        (*p).n_events = ptr::null_mut();
    }
}
unsafe fn allocate(p: *mut a::pl_g_app, opt: &a::pl_g_options) -> bool {
    unsafe {
        (*p).hopmap.k_requested = -1;
        (*p).hopmap.k_sent = -1;
        (*p).hopmap.k_acked = -1;
        (*p).hopmap.k_apply = -1;
        if opt.events != 0 {
            let n = if opt.compact_records != 0 {
                1
            } else {
                opt.events as usize
            };
            (*p).n_events = alloc::calloc(n as _, size_of::<a::pl_g_event>() as _).cast();
            if (*p).n_events.is_null()
                || (opt.compact_records != 0
                    && sle_pl_io_store_open(
                        (&raw mut (*p).store).cast(),
                        opt.events as u32,
                        size_of::<a::pl_g_event>(),
                    ) != 0)
            {
                os::fprintf(os::stderr, c"ANCHOR_FOLLOW-N allocation failed\n".as_ptr());
                return false;
            }
            if w1(opt) {
                (*p).writes = alloc::calloc(
                    (opt.events as usize).div_ceil(opt.write_every as usize) as _,
                    size_of::<a::sle_g_ssap_write_record>() as _,
                )
                .cast();
                if (*p).writes.is_null() {
                    os::fprintf(os::stderr, c"G FIRST SSAP allocation failed\n".as_ptr());
                    return false;
                }
            }
            for k in 0..n {
                (&raw mut (*(*p).n_events.add(k)).present).write_volatile(0);
            }
        }
        (*p).log = sle_pl_io_log_open(
            opt.log,
            if opt.compact_records != 0 {
                opt.events as u32
            } else {
                0
            },
        )
        .cast();
        if (*p).log.is_null() {
            os::perror(c"setup".as_ptr());
            return false;
        }
        os::setvbuf((*p).log.cast(), ptr::null_mut(), os::_IOFBF as i32, 1 << 20);
        true
    }
}

struct Attempt {
    rc: i32,
    attempts: i32,
    slot: i32,
    slot_check: i32,
    tx_slot: i32,
    connection: i32,
    saved_gain: [c_char; 64],
    restore_gain: [c_char; 64],
    gain_touched: bool,
    gain_check: i32,
}
impl Default for Attempt {
    fn default() -> Self {
        Self {
            rc: 1,
            attempts: 0,
            slot: -1,
            slot_check: -(pl::ENODATA as i32),
            tx_slot: -(pl::ENODATA as i32),
            connection: -(pl::ENODATA as i32),
            saved_gain: [0; 64],
            restore_gain: [0; 64],
            gain_touched: false,
            gain_check: 0,
        }
    }
}

unsafe fn scan(
    p: *mut a::pl_g_app,
    plan: &mut a::sle_access_plan_t,
    calls: *const a::sle_ll_g_calls,
) -> i32 {
    unsafe {
        sle_ll_g_scan_with_calls(
            (&raw mut (*p).g).cast(),
            (plan as *mut a::sle_access_plan_t).cast(),
            calls.cast(),
        )
    }
}
unsafe fn access(
    p: *mut a::pl_g_app,
    plan: &a::sle_access_plan_t,
    calls: *const a::sle_ll_g_calls,
) -> i32 {
    unsafe {
        sle_ll_g_access_peer_with_calls(
            (&raw mut (*p).g).cast(),
            (plan as *const a::sle_access_plan_t).cast(),
            calls.cast(),
        )
    }
}
unsafe fn connect(
    p: *mut a::pl_g_app,
    plan: &a::sle_access_plan_t,
    calls: *const a::sle_ll_g_calls,
) -> i32 {
    unsafe {
        sle_ll_g_connection_with_calls(
            (&raw mut (*p).g).cast(),
            (plan as *const a::sle_access_plan_t).cast(),
            calls.cast(),
        )
    }
}

unsafe fn fastlock(
    p: *mut a::pl_g_app,
    opt: &a::pl_g_options,
    state: &mut Attempt,
    calls: *const a::sle_ll_g_calls,
) {
    unsafe {
        let probe = &raw mut a::pl_g_probe;
        let radio = (&raw mut (*p).r).cast();
        let mut mhz = [0; 7];
        for (i, value) in mhz.iter_mut().enumerate().take((*probe).count as usize) {
            *value = sle_phys_to_mhz(i32::from((*probe).channels[i]));
        }
        (*p).deadline_ns = sle_iio_now_ns() + i64::from(opt.seconds) * 1_000_000_000;
        (*p).r.dynamic_aux = (*probe).dynamic_aux;
        let e = sle_radio_pl_io_preload(radio, mhz.as_ptr(), (*probe).count);
        if e != 0 {
            a::pl_g_fail(p, c"rx_preload".as_ptr(), e);
            os::fprintf(os::stderr, c"RX preload: %s\n".as_ptr(), os::strerror(-e));
            return;
        }
        if a::pl_g_svc_live(p.cast()) == 0 {
            return;
        }
        if sle_iio_read(
            GAIN_PATH.as_ptr(),
            state.saved_gain.as_mut_ptr(),
            state.saved_gain.len(),
        ) != 0
        {
            return;
        }
        let mut suffix = ptr::null_mut();
        let prior = os::strtod(state.saved_gain.as_ptr(), &mut suffix);
        if suffix.cast_const() == state.saved_gain.as_ptr()
            || (*suffix != 0 && os::strcmp(suffix, c" dB".as_ptr()) != 0)
            || !prior.is_finite()
            || !(-90.0..=0.0).contains(&prior)
        {
            a::pl_g_fail(p, c"gain_snapshot".as_ptr(), -(os::EIO as i32));
            return;
        }
        let len = suffix.offset_from(state.saved_gain.as_ptr()) as usize;
        state.restore_gain[..len].copy_from_slice(&state.saved_gain[..len]);
        state.gain_touched = true;
        let mut final_gain = [0; 64];
        if sle_iio_write(GAIN_PATH.as_ptr(), opt.tx_gain) != 0
            || sle_iio_read(
                GAIN_PATH.as_ptr(),
                final_gain.as_mut_ptr(),
                final_gain.len(),
            ) != 0
            || os::atof(final_gain.as_ptr()) != os::atof(opt.tx_gain)
        {
            a::pl_g_fail(p, c"tx_gain".as_ptr(), -(os::EIO as i32));
            return;
        }
        let mut plan = a::sle_access_plan_t::default();
        state.attempts += 1;
        trace!(p, c"attempt", c",\"n\":%d", state.attempts);
        if scan(p, &mut plan, calls) != 0 || a::pl_g_svc_live(p.cast()) == 0 {
            return;
        }
        let mhz = sle_phys_to_mhz((*probe).channel);
        state.slot = (*p)
            .r
            .slot_mhz
            .iter()
            .position(|&slot| slot == mhz)
            .map_or(-1, |i| i as i32);
        (*p).g.command_submitted = 0;
        let accepted = access(p, &plan, calls) == 0;
        a::pl_g_retained_access_flush(p);
        if (*p).r.requests_fired != 0 {
            state.tx_slot = sle_radio_pl_io_check_slot(1, state.slot);
        }
        state.slot_check = sle_radio_pl_io_check_slot(0, state.slot);
        if state.slot_check != 0 {
            a::pl_g_fail(p, c"rx_slot_readback".as_ptr(), state.slot_check);
        } else if accepted
            && state.tx_slot == 0
            && (*p).r.requests_fired == 1
            && a::pl_g_tx_settle(p) == 0
            && (*p).r.tx_state == pl::SLE_PL_IO_TX_DONE as i32
            && (*p).r.tx_actual == (*p).r.tx_first
            && (*p).g.access_timing_verified != 0
            && (*probe).rsp_sync >= 0
        {
            state.rc = 0;
        } else if (*p).g.reason.is_null() && accepted {
            (*p).g.reason = if (*p).g.access_timing_verified == 0 {
                c"request_leak_missing"
            } else if state.tx_slot != 0 {
                c"tx_slot_readback"
            } else {
                c"request_dac_mismatch"
            }
            .as_ptr();
        }
        if state.rc == 0 && opt.connect_seconds != 0 {
            if opt.events != 0 {
                (*p).recall_applied = 1;
                (*p).recall_start_ns = sle_iio_now_ns();
            }
            state.connection = sle_radio_pl_io_end_recall(radio);
            if opt.events != 0 {
                (*p).recall_end_ns = sle_iio_now_ns();
            }
            if state.connection != 0 {
                a::pl_g_fail(p, c"end_recall".as_ptr(), state.connection);
            } else {
                state.connection = connect(p, &plan, calls);
            }
        }
    }
}

unsafe fn ordinary(
    p: *mut a::pl_g_app,
    opt: &a::pl_g_options,
    state: &mut Attempt,
    calls: *const a::sle_ll_g_calls,
) {
    unsafe {
        if sle_iio_set(GAIN_PATH.as_ptr(), opt.tx_gain) != 0 {
            os::fprintf(os::stderr, c"tx gain\n".as_ptr());
            return;
        }
        (*p).deadline_ns = sle_iio_now_ns() + i64::from(opt.seconds) * 1_000_000_000;
        while state.attempts < opt.attempts && a::pl_g_svc_live(p.cast()) != 0 {
            let mut plan = a::sle_access_plan_t::default();
            (*p).g.reason = ptr::null();
            state.attempts += 1;
            trace!(p, c"attempt", c",\"n\":%d", state.attempts);
            if scan(p, &mut plan, calls) != 0 {
                break;
            }
            let access = access(p, &plan, calls);
            a::pl_g_retained_access_flush(p);
            if access == 0 {
                state.rc = if opt.connect_seconds != 0 {
                    connect(p, &plan, calls)
                } else {
                    0
                };
                break;
            }
            if (*p).g.cleanup_failed != 0 || (*p).err != 0 {
                break;
            }
        }
    }
}

unsafe fn restore_fastlock(
    p: *mut a::pl_g_app,
    opt: &a::pl_g_options,
    state: &mut Attempt,
    stopped: i32,
) {
    unsafe {
        let radio = (&raw mut (*p).r).cast();
        let probe = &raw const a::pl_g_probe;
        let restored = if (stopped != 0 || (*p).r.tx_state == pl::SLE_PL_IO_TX_PENDING as i32)
            && (*p).r.restore_lo != 0
        {
            // An unproven STOP forbids LO writes. The driver flags only
            // affect future recalls, so still restore them before close.
            restore_access_pincontrol(&mut *radio)
                .err()
                .unwrap_or(-(pl::ECANCELED as i32))
        } else {
            sle_radio_pl_io_restore_lo(radio)
        };
        if state.gain_touched && stopped != 0 {
            state.gain_check = -(pl::ECANCELED as i32);
        } else if state.gain_touched {
            let mut final_gain = [0; 64];
            state.gain_check = i32::from(
                sle_iio_write(GAIN_PATH.as_ptr(), state.restore_gain.as_ptr()) != 0
                    || sle_iio_read(
                        GAIN_PATH.as_ptr(),
                        final_gain.as_mut_ptr(),
                        final_gain.len(),
                    ) != 0
                    || os::strcmp(final_gain.as_ptr(), state.saved_gain.as_ptr()) != 0,
            );
        }
        state.rc = i32::from(
            state.rc != 0
                || (opt.connect_seconds != 0 && state.connection != 0)
                || stopped != 0
                || restored != 0
                || state.gain_check != 0
                || interrupted() != 0
                || (*p).err != 0,
        );
        if opt.connection_bw != 0 || opt.connection_format == 1 {
            state.rc = sle_pl_node_restore(stopped, 1, &raw mut (*p).g.reason, state.rc);
        }
        os::printf(c"access_pass=%d markers=%u cal_offset=%lld requests=%u tx_begin=%lld tx_ready=%lld req_expected=%lld gate=%lld dac=%lld tx_state=%d tx_code=%u leak=%lld rsp_expected=%lld rsp=%lld tx_slot_check=%d gain_restore=%d connect=%d\n".as_ptr(),
                i32::from(state.rc == 0), (*p).r.markers_fired, (*p).cal.offset, (*p).r.requests_fired, (*probe).tx_begin, (*probe).tx_ready, (*probe).request,
                if (*p).r.requests_fired != 0 {(*p).r.tx_first} else {-1}, if (*p).r.requests_fired != 0 {(*p).r.tx_actual} else {-1}, (*p).r.tx_state, (*p).r.tx_code, (*probe).leak_sync, (*probe).response, (*probe).rsp_sync, state.tx_slot, state.gain_check, state.connection);
        for (channel, count) in (*probe).miss_by_channel.into_iter().enumerate() {
            if count != 0 {
                os::printf(
                    c"aux_slot_miss channel=%u mhz=%d count=%u\n".as_ptr(),
                    channel as u32,
                    sle_phys_to_mhz(channel as i32),
                    count,
                );
            }
        }
        os::printf(c"aux_received=%d hits=%u slot_miss=%u tune_late=%u epoch_late=%u rx_not_admitted=%u timeout=%u rejected=%u last_channel=%d tune_start=%lld recall_done=%lld epoch_ready=%lld window_start=%lld aux_sync=%lld primary_sync=%lld slot=%d slot_check=%d aux_epoch=%llu aux_base=%llu stop=%d restore_lo=%d reason=%s\n".as_ptr(),
            i32::from((*probe).sync >= 0), (*probe).hits, (*probe).misses, (*probe).tune_late, (*probe).arm_late, (*probe).rx_not_admitted, (*probe).timeouts, (*probe).rejected, (*probe).channel, (*probe).tune_start, (*probe).recalled, (*probe).armed, (*probe).deadline, (*probe).sync,
            if (*probe).hits != 0 {(*p).g.primary_sample} else {-1}, state.slot, state.slot_check,
            if (*probe).sync >= 0 {(*p).r.epoch} else {0}, if (*probe).sync >= 0 {(*p).r.base} else {0}, stopped, restored, or_text((*p).g.reason, if interrupted() != 0 {c"interrupted"} else {c""}));
        if stopped != 0 {
            (*p).g.reason = c"stop_unproven".as_ptr();
        } else if restored != 0 || state.gain_check != 0 {
            (*p).g.reason = c"restore_failed".as_ptr();
        }
    }
}

unsafe extern "C" fn stop_gateway(ctx: *mut c_void) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let radio = (&raw mut (*p).r).cast();
        // QUIESCE, verify freeze/drain and consume the STOP receipt before
        // END_SESSION clears the binding. A second stop has no live session.
        let rc = crate::pl_terminal_fastlock::stop(&mut *radio);
        if rc != 0 {
            a::pl_g_fail(p, c"quiesce_stop".as_ptr(), rc);
        }
        let ended = sle_radio_pl_io_stop(radio);
        if rc != 0 { rc } else { ended }
    }
}

unsafe extern "C" fn stop_service(ctx: *mut c_void) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let rc = stop_gateway(ctx);
        (*p).quiet = 0;
        trace!(p, c"pl_io_stop", c",\"result\":%d", rc);
        rc
    }
}

unsafe fn finish(p: *mut a::pl_g_app, opt: &a::pl_g_options, mut state: Attempt) -> i32 {
    unsafe {
        let radio = (&raw mut (*p).r).cast();
        let stopped = stop_gateway(p.cast());
        if stopped != 0 || !(*p).r.retained.fatal.is_null() {
            state.rc = 1;
        }
        if opt.events != 0
            && stopped == 0
            && state.rc == 0
            && (a::pl_g_probe.count == 0 || state.connection == 0)
            && (*p).err == 0
            && interrupted() == 0
            && !(*p).g.reason.is_null()
            && CStr::from_ptr((*p).g.reason) == c"events_sustained_complete"
        {
            os::printf(
                c"connection_events_complete role=G events=%u stop=0\n".as_ptr(),
                (*p).n_started,
            );
            os::fflush(os::stdout);
        }
        (*p).quiet = 0;
        a::pl_g_retained_access_flush(p);
        a::pl_g_peer_summary(p);
        if opt.compact_records != 0 {
            trace!(p, c"long_run_storage", c",\"compressed_events\":%u,\"arena_used\":%zu,\"arena_capacity\":%zu,\"control_first\":%u,\"control_last\":%u,\"control_first_sample\":%lld,\"control_last_sample\":%lld",
                (*p).store.count, (*p).store.used, (*p).store.capacity, (*p).r.control_first, (*p).r.control_last, (*p).r.control_first_sample, (*p).r.control_last_sample);
        }
        let observed = (*p).cal_refreshes != 0 || (*p).cal_drifts != 0;
        trace!(p, c"calibration_refresh_summary", c",\"refresh_count\":%llu,\"drift_count\":%llu,\"last_refreshed_sample\":%lld,\"self_error_min\":%lld,\"self_error_max\":%lld",
            (*p).cal_refreshes, (*p).cal_drifts, if (*p).cal_refreshes != 0 {(*p).cal_refresh_last} else {-1}, if observed {(*p).cal_self_min} else {i64::MIN}, if observed {(*p).cal_self_max} else {i64::MIN});
        if opt.events != 0 {
            a::pl_g_bounded_records(p, stopped, (*p).g.reason);
        }
        a::pl_g_sustained_records(p, stopped);
        if a::pl_g_probe.count != 0 {
            restore_fastlock(p, opt, &mut state, stopped);
        } else {
            state.rc = sle_pl_node_restore(
                stopped,
                i32::from(
                    opt.events != 0 || (opt.connection_bw != 0 || opt.connection_format == 1),
                ),
                &raw mut (*p).g.reason,
                state.rc,
            );
        }
        if stopped == 0
            && (opt.connection_bw != 0 || opt.connection_format == 1)
            && !crate::pl_connection_rate::restored(&*radio)
        {
            state.rc = 1;
            (*p).g.reason = c"rate_restore_failed".as_ptr();
        }
        trace!(p, c"end", c",\"accepted\":%s,\"attempts\":%d,\"reason\":\"%s\",\"timing_verified\":%s,\"stop\":%d,\"reads\":%u,\"stale\":%u,\"foreign\":%u,\"signal\":%d",
            boolean(state.rc == 0), state.attempts, or_text((*p).g.reason, c""), boolean((*p).g.access_timing_verified != 0), stopped, (*p).r.reads, (*p).r.stale, (*p).r.foreign, interrupted());
        os::printf(
            c"accepted=%d attempts=%d reason=%s timing_verified=%d stop=%d\n".as_ptr(),
            i32::from(state.rc == 0),
            state.attempts,
            or_text((*p).g.reason, c""),
            (*p).g.access_timing_verified,
            stopped,
        );
        close_log(p);
        sle_radio_pl_io_close(radio);
        release_storage(p);
        if (a::pl_g_probe.count != 0 || opt.compact_records != 0 || opt.events != 0)
            && ((*p).err != 0 || interrupted() != 0)
        {
            state.rc = 1;
        }
        // A clean refusal can be retried by the operator; UNKNOWN and
        // outstanding ownership still forbid recovery. rc remains failure.
        let access_refusal = if (*p).g.reason.is_null() {
            false
        } else {
            match CStr::from_ptr((*p).g.reason).to_bytes() {
                b"first_event_remaining_budget" => true,
                b"access_tx_budget" => (*p).g.request_submitted == 0,
                b"access_marker_budget" => {
                    (*p).g.request_submitted == 0
                        && (*p).r.requests_fired == 0
                        && (*p).n_started == 0
                }
                b"access_response_timeout" => (*p).g.request_submitted != 0 && (*p).n_started == 0,
                _ => false,
            }
        };
        let recoverable = state.rc != 0
            && access_refusal
            && (*p).err == 0
            && interrupted() == 0
            && stopped == 0
            && (*p).g.cleanup_failed == 0
            && (*p).r.retained.fatal.is_null()
            && (*p).r.retained.closing_error == 0
            && (*p).r.io_backend.event_pending == 0
            && (*p).r.retained.queued == 0;
        if state.rc != 0 && (*p).r.retained.fatal.is_null() && !recoverable {
            (*p).r.retained.fatal = or_text(
                (*p).g.reason,
                if interrupted() != 0 {
                    c"interrupted"
                } else {
                    c"node_io"
                },
            );
        }
        sle_radio_pl_io_retained_report(radio);
        os::printf(
            c"retained_node_exit role=G status=%d reason=%s error=%d stop=%d recoverable=%d\n"
                .as_ptr(),
            state.rc,
            or_text((*p).g.reason, c"none"),
            (*p).err,
            stopped,
            i32::from(recoverable),
        );
        state.rc
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_gateway_main(
    argc: i32,
    argv: *const *const c_char,
    lmac_available: i32,
    calls: *const a::sle_ll_g_calls,
) -> i32 {
    unsafe {
        let p = owner();
        os::atexit(Some(exit_report));
        let args = slice::from_raw_parts(argv, argc as usize);
        if args.len() == 2 && CStr::from_ptr(args[1]) == c"--clock-sample" {
            os::printf(c"{\"mono_ns\":%lld}\n".as_ptr(), sle_iio_now_ns());
            return 0;
        }
        let Some((opt, probe)) = crate::pl_gateway_cli::parse(args, lmac_available != 0) else {
            os::fprintf(os::stderr, USAGE.as_ptr(), args[0]);
            return 2;
        };
        (&raw mut a::pl_g_options_value).write(opt);
        (&raw mut a::pl_g_probe).write(probe);
        if !allocate(p, &opt) {
            close_log(p);
            release_storage(p);
            return 1;
        }
        let mut sa = os::sigaction::default();
        sa.__sigaction_handler.sa_handler = Some(signal);
        os::sigaction(os::SIGINT as i32, &sa, ptr::null_mut());
        os::sigaction(os::SIGTERM as i32, &sa, ptr::null_mut());
        os::sigaction(os::SIGHUP as i32, &sa, ptr::null_mut());
        if !crate::pl_gateway_setup::prepare(p, &opt) {
            os::fprintf(os::stderr, c"prepare failed\n".as_ptr());
            close_log(p);
            release_storage(p);
            return 1;
        }
        if !crate::pl_gateway_setup::validate(p, &opt) {
            close_log(p);
            release_storage(p);
            return 2;
        }
        if opt.validate_only != 0 {
            os::printf(c"config_ok connection_rate=%u connection_format=ft%u order=%d backend=%d explicit=1 events=%d mode=%s start_us=%u ll_request=%s param_update=%s param_mode=%s\n".as_ptr(), 1u32 << opt.connection_bw, opt.connection_format + 1, opt.order, opt.backend, opt.events,
                if opt.connect_seconds != 0 {c"lmac_bidirectional"} else {c"access"}.as_ptr(), (*p).g.peer.txi.start_offset_us, or_text(opt.ll_request, c"none"), or_text(opt.param_update, c"none"), if opt.param_negotiated != 0 {c"request"} else {c"direct"}.as_ptr());
            close_log(p);
            release_storage(p);
            return i32::from((opt.compact_records != 0 || opt.events != 0) && (*p).err != 0);
        }
        let config = pl::sle_pl_node_config {
            connection_bw: opt.connection_bw,
            connection_format: opt.connection_format,
            fixed_16m: opt.fixed_16m,
            cpu: opt.cpu,
            fifo_prio: opt.fifo_prio,
            rx_gain_db: opt.rx_gain_db,
            role: pl::SLIO_ROLE_G,
            fetch_audit: opt.retained_fetch_repeat as u32,
        };
        let startup = pl::sle_pl_node_startup {
            check_gain: Some(check_gain),
            recover: Some(recover),
            ..Default::default()
        };
        let mut actual = pl::sle_pl_node_schedule::default();
        if sle_pl_node_start(
            p.cast(),
            (&raw mut (*p).r).cast(),
            &config,
            &startup,
            &mut actual,
        ) != 0
        {
            close_log(p);
            release_storage(p);
            return 1;
        }
        // The LL closes the session before returning from a connection.
        // Install the same stop contract for its callback and final cleanup.
        let original = (*p).g.services;
        let mut services = *original;
        services.stop_radio = Some(stop_service);
        (*p).g.services = &services;
        let mut state = Attempt::default();
        let server = opt.server.map(u32::from);
        trace!(p, c"start", c",\"server\":\"%02x:%02x:%02x:%02x:%02x:%02x\",\"tx_gain\":\"%s\",\"tx_lead_us\":%d,\"access_lead_us\":%.2f,\"response_lead_us\":%.2f,\"sync_in_wave\":%lld,\"requested_cpu\":%d,\"requested_fifo_prio\":%d,\"cpu\":%d,\"policy\":%d,\"priority\":%d",
                server[0], server[1], server[2], server[3], server[4], server[5], opt.tx_gain, opt.tx_lead_us,
                crate::radio_core::radio_access_lead_for_config(alloc::RADIO_BLOCK, a::RADIO_ACCESS_DEPTH) as f64 / 4.0,
                crate::radio_core::radio_access_response_lead_for_block(1, alloc::RADIO_BLOCK) as f64 / 4.0,
                crate::wave::radio_sync_in_wave(), opt.cpu, opt.fifo_prio, actual.cpu, actual.policy, actual.priority);
        if a::pl_g_probe.count != 0 {
            fastlock(p, &opt, &mut state, calls);
        } else {
            ordinary(p, &opt, &mut state, calls);
        }
        (*p).g.services = original;
        finish(p, &opt, state)
    }
}
