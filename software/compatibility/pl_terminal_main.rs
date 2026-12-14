// SPDX-License-Identifier: AGPL-3.0-only

//! PL terminal process lifecycle. The static owner remains valid through the
//! exit report, and no radio buffer is released before the STOP result.
use crate::{
    iio::{sle_iio_now_ns, sle_iio_set},
    pair_runtime::{PlPairing, terminal_runtime_destroy, terminal_runtime_init_pl},
    pl_event::sle_radio_pl_io_stop,
    pl_node::{sle_pl_node_restore, sle_pl_node_start},
    pl_radio::sle_radio_pl_io_close,
    pl_retained::sle_radio_pl_io_retained_report,
    pl_storage::{sle_pl_io_log_open, sle_pl_io_store_close, sle_pl_io_store_open},
    pl_terminal_fastlock::{self, RollingFastlock},
};
use core::{
    ffi::{c_char, c_void},
    mem::MaybeUninit,
    ptr, slice,
};
use sle_crypto::{engine_abi as alloc, pl_abi as pl, pl_terminal_abi as a, runtime_abi as os};

static mut OWNER: MaybeUninit<a::pl_t_app> = MaybeUninit::zeroed();
static mut PAIR_HANDLE: Option<crate::pl_security::SecHandle> = None;

pub(super) unsafe fn pair_security(p: *mut a::pl_t_app) -> PlPairing {
    unsafe {
        PlPairing {
            fd: (*(*p).r).fd,
            ecdh: if a::pl_t_options_value.dual_peer != 0 {
                crate::pair_runtime::Ecdh::Deferred
            } else {
                crate::pair_runtime::Ecdh::Synchronous
            },
            handle: if a::pl_t_options_value.dual_peer != 0 {
                crate::pl_terminal_dual::handle(p).read()
            } else {
                (&raw const PAIR_HANDLE).read()
            },
        }
    }
}

pub(super) unsafe fn bind_pair_security(
    p: *mut a::pl_t_app,
    handle: crate::pl_security::SecHandle,
) {
    unsafe {
        if a::pl_t_options_value.dual_peer != 0 {
            crate::pl_terminal_dual::handle(p).write(Some(handle));
        } else {
            (&raw mut PAIR_HANDLE).write(Some(handle));
        }
    }
}

static mut RADIO: MaybeUninit<a::sle_radio_pl_io> = MaybeUninit::zeroed();
static mut TX_TRACES: MaybeUninit<[a::pl_t_tx_trace; a::TX_TRACE_CAP as usize]> =
    MaybeUninit::zeroed();
static mut ADV_TRACES: MaybeUninit<[a::pl_t_adv_trace; a::ADV_TRACE_CAP as usize]> =
    MaybeUninit::zeroed();

macro_rules! trace {
    ($p:expr, $kind:expr, $fmt:expr $(, $arg:expr)* $(,)?) => {
        a::pl_t_record($p, $kind.as_ptr(), $fmt.as_ptr() $(, $arg)*)
    };
}

fn owner() -> *mut a::pl_t_app {
    (&raw mut OWNER).cast()
}
fn interrupted() -> i32 {
    unsafe { (&raw const a::pl_t_interrupted).read_volatile() }
}
unsafe extern "C" fn signal(s: i32) {
    unsafe {
        if interrupted() == 0 {
            (&raw mut a::pl_t_interrupted).write_volatile(s);
        }
    }
}
unsafe fn mark(p: *mut a::pl_t_app, stage: u32) {
    unsafe {
        (*p).startup_ns[stage as usize] = sle_iio_now_ns();
    }
}
unsafe extern "C" fn rx_checked(p: *mut c_void) {
    unsafe {
        mark(p.cast(), a::ST_RX_CHECK);
    }
}
unsafe extern "C" fn opening(p: *mut c_void) {
    unsafe {
        mark(p.cast(), a::ST_OPEN_BEGIN);
    }
}
unsafe extern "C" fn opened(p: *mut c_void) {
    unsafe {
        mark(p.cast(), a::ST_OPEN_END);
    }
}
unsafe extern "C" fn recover(p: *mut c_void) -> i32 {
    unsafe {
        let p = p.cast::<a::pl_t_app>();
        let rc = a::pl_t_retained_startup(p);
        if rc != 0 || a::pl_t_options_value.phy_instant == 0 {
            return rc;
        }
        let r = &mut *(*p).r;
        let rc = crate::pl_radio::phy_instant_probe(r.fd);
        if rc != 0 {
            r.retained.fatal = c"phy_instant_capability".as_ptr();
        }
        rc
    }
}

unsafe extern "C" fn check_gain() -> i32 {
    unsafe { crate::pl_node::rx_gain_check(a::pl_t_options_value.rx_gain_db) }
}

unsafe extern "C" fn exit_report() {
    unsafe {
        let p = owner();
        (*(*p).r).io_backend.retained = 1;
        if (*(*p).r).retained.reported == 0 && (*(*p).r).retained.fatal.is_null() {
            (*(*p).r).retained.fatal = c"no_final_report".as_ptr();
        }
        sle_radio_pl_io_retained_report((*p).r.cast());
        if a::pl_t_options_value.events != 0 {
            os::printf(
                c"error_counts no_reply=%u bodyfail=%u mismatch=%u duplicate=%u prepare_late=%u\n"
                    .as_ptr(),
                (*p).no_reply,
                (*p).bodyfail,
                (*p).mismatch,
                (*p).duplicate,
                (*p).prepare_late,
            );
        }
    }
}

// These allocations are made before radio startup and outlive every event.
unsafe fn release_storage(p: *mut a::pl_t_app) {
    unsafe {
        sle_pl_io_store_close((&raw mut (*p).store).cast());
        alloc::free((*p).n_events.cast());
        alloc::free((*p).n_counters.cast());
        (*p).n_events = ptr::null_mut();
        (*p).n_counters = ptr::null_mut();
    }
}
unsafe fn close_log(p: *mut a::pl_t_app) {
    unsafe {
        let log = (*p).log.cast();
        if !(*p).log.is_null() {
            if os::ferror(log) != 0 {
                (*p).err = -(os::EIO as i32);
            }
            if os::fclose(log) != 0 {
                (*p).err = -(os::EIO as i32);
            }
            (*p).log = ptr::null_mut();
        }
    }
}

unsafe fn run(
    p: *mut a::pl_t_app,
    opt: &a::pl_t_options,
    actual: &pl::sle_pl_node_schedule,
    rolling: Option<&mut RollingFastlock>,
) -> i32 {
    unsafe {
        if opt.secure_terminal != 0 && opt.dual_peer == 0 {
            let fd = (*(*p).r).fd;
            let runtime = (&raw mut (*p).pairing).cast();
            let status = terminal_runtime_init_pl(fd, runtime, opt.local.as_ptr());
            if status != 0 {
                os::fprintf(
                    os::stderr,
                    c"on-chip pairing initialization failed: %d\n".as_ptr(),
                    status,
                );
                (*p).reason = c"pair_init".as_ptr();
                return 1;
            }
        }
        mark(p, a::ST_GAIN_BEGIN);
        if sle_iio_set(
            c"/sys/bus/iio/devices/iio:device0/out_voltage0_hardwaregain".as_ptr(),
            opt.tx_gain,
        ) != 0
        {
            os::fprintf(os::stderr, c"tx gain\n".as_ptr());
            return 1;
        }
        mark(p, a::ST_GAIN_END);
        trace!(p, c"start", c",\"local\":\"%02x:%02x:%02x:%02x:%02x:%02x\",\"tx_gain\":\"%s\",\"tx_lead_us\":%d,\"sync_in_wave\":%lld,\"requested_cpu\":%d,\"requested_fifo_prio\":%d,\"cpu\":%d,\"policy\":%d,\"priority\":%d",
            u32::from(opt.local[0]), u32::from(opt.local[1]), u32::from(opt.local[2]), u32::from(opt.local[3]), u32::from(opt.local[4]), u32::from(opt.local[5]),
            opt.tx_gain, opt.tx_lead_us, crate::wave::radio_sync_in_wave(), opt.cpu, opt.fifo_prio, actual.cpu, actual.policy, actual.priority);
        (*p).deadline_ns = sle_iio_now_ns() + i64::from(opt.seconds) * 1_000_000_000;
        mark(p, a::ST_CAL);
        if opt.dual_peer != 0 {
            return crate::pl_terminal_dual::run(p, opt);
        }
        let mut rc = 1;
        if a::pl_t_calibrate(p) == 0 && a::pl_t_advertise(p) == 0 {
            (*p).tx_active = ptr::null_mut();
            rc = i32::from(crate::pl_terminal_connection::pl_t_connection(p, rolling) != 0);
        }
        rc
    }
}

unsafe fn finish(p: *mut a::pl_t_app, opt: &a::pl_t_options, mut rc: i32, rolling: bool) -> i32 {
    unsafe {
        let radio = (*p).r.cast();
        let radio_stop = if rolling {
            pl_terminal_fastlock::stop(&mut *radio)
        } else {
            0
        };
        let stopped = if radio_stop == 0 {
            sle_radio_pl_io_stop(radio)
        } else {
            radio_stop
        };
        if opt.dual_peer != 0 {
            let r = &*(*p).r;
            if r.io_backend.event_pending != 0 || r.retained.queued != 0 {
                (*p).reason = c"dual_not_drained".as_ptr();
                rc = 1;
            }
            if crate::pl_terminal_dual::destroy() != 0 {
                (*p).reason = c"dual_destroy".as_ptr();
                rc = 1;
            }
        }
        if stopped != 0 || !(*(*p).r).retained.fatal.is_null() {
            rc = 1;
        }
        (*p).quiet = 0;
        a::pl_t_peer_summary(p);
        if opt.compact_records != 0 {
            trace!(p, c"long_run_storage", c",\"compressed_events\":%u,\"arena_used\":%zu,\"arena_capacity\":%zu,\"control_first\":%u,\"control_last\":%u,\"control_first_sample\":%lld,\"control_last_sample\":%lld",
                (*p).store.count, (*p).store.used, (*p).store.capacity, (*(*p).r).control_first, (*(*p).r).control_last, (*(*p).r).control_first_sample, (*(*p).r).control_last_sample);
        }
        let observed = (*p).cal_refreshes != 0 || (*p).cal_drifts != 0;
        trace!(p, c"calibration_refresh_summary", c",\"refresh_count\":%llu,\"drift_count\":%llu,\"last_refreshed_sample\":%lld,\"self_error_min\":%lld,\"self_error_max\":%lld",
            (*p).cal_refreshes, (*p).cal_drifts, if (*p).cal_refreshes != 0 { (*p).cal_refresh_last } else { -1 },
            if observed { (*p).cal_self_min } else { i64::MIN }, if observed { (*p).cal_self_max } else { i64::MIN });
        a::pl_t_tx_trace_records(p, stopped);
        a::pl_t_adv_trace_records(p, stopped);
        if opt.events != 0 {
            a::pl_t_bounded_records(p, stopped, (*p).reason);
        }
        if opt.event0_19b != 0 || opt.events != 0 {
            a::pl_t_counter_records(p);
        }
        let rate_changed = (*(*p).r).access_rx_bw[0] != 0;
        rc = sle_pl_node_restore(
            stopped,
            i32::from(opt.events != 0 || rate_changed),
            &raw mut (*p).reason,
            rc,
        );
        if stopped == 0
            && (if rolling {
                pl_terminal_fastlock::restore(&mut *(*p).r)
            } else {
                crate::pl_fastlock::sle_radio_pl_io_restore_lo(radio)
            }) != 0
        {
            rc = 1;
            (*p).reason = c"lo_restore_failed".as_ptr();
        }
        if stopped == 0 && rate_changed && !crate::pl_connection_rate::restored(&*radio) {
            rc = 1;
            (*p).reason = c"rate_restore_failed".as_ptr();
        }
        let why = if (*p).reason.is_null() {
            c"".as_ptr()
        } else {
            (*p).reason
        };
        trace!(p, c"end", c",\"accepted\":%s,\"reason\":\"%s\",\"stop\":%d,\"adverts\":%u,\"reads\":%u,\"stale\":%u,\"foreign\":%u,\"signal\":%d,\"requests\":%u",
            if rc == 0 { c"true" } else { c"false" }.as_ptr(), why, stopped, (*p).adverts, (*(*p).r).reads, (*(*p).r).stale, (*(*p).r).foreign, interrupted(), (*p).requests);
        os::printf(c"accepted=%d reason=%s adverts=%u events=%u valid=%u played=%u flipped=%u mismatch=%u expired=%u self=%u/%u cmtc_peer_rsp=%d stop=%d\n".as_ptr(),
            i32::from(rc == 0), why, (*p).adverts, (*p).events, (*p).valid, (*p).played, (*p).flipped, (*p).silent_mismatch, (*p).expired, (*p).self_witness, (*p).self_witness + (*p).self_missing, (*p).cmtc_peer_rsp, stopped);
        if opt.secure_terminal != 0 && opt.dual_peer == 0 {
            // Emit only after STOP. A failed peer may cause the supervisor to
            // interrupt us, even when the regular trace goes to /dev/null.
            let f = &(*p).ft2;
            if f.planned != 0 {
                os::printf(
                    c"ft2_schedule planned=%u missed_arm=%u missed_ready=%u missed_lead=%u submit_late=%u submit_busy=%u prepare_late=%u no_credit=%u silent=%u\n".as_ptr(),
                    f.planned, f.missed_arm, f.missed_ready, f.missed_lead, f.submit_late,
                    f.submit_busy, f.prepare_late, f.no_credit, f.silent,
                );
                os::printf(
                    c"ft2_losses no_rx=%u consecutive_no_rx=%u lead_after_calibration=%u lead_full_guard=%u late_primary=%u late_alternate=%u late_unsealed=%u\n".as_ptr(),
                    f.no_rx, f.consecutive_no_rx, f.missed_after_calibration, f.missed_full_guard,
                    f.late_primary, f.late_alternate, f.late_unsealed,
                );
                os::printf(
                    c"ft2_timing max_no_rx_run=%u retry_after_no_rx=%u max_cal_age_us=%u late_before_submit=%u late_at_submit=%u\n".as_ptr(),
                    f.max_no_rx_run, f.retry_after_no_rx, f.max_cal_age_us,
                    f.late_before_submit, f.late_at_submit,
                );
                os::printf(
                    c"ft2_replies empty=%u calibration_due=%u data=%u retries=%u control=%u queued_pdus=%u queued_sdus=%u mic_failed=%llu\n".as_ptr(),
                    f.empty, f.calibration_due, f.data, f.retries, f.control, f.aggregate_pdus,
                    f.aggregate_sdus, (*p).pairing.mic_failed,
                );
            }
            if rc != 0 && (*p).terminal_ready == 0 {
                let diag = &(*p).access_diag;
                let stage = if diag.stage.is_null() {
                    c"none".as_ptr()
                } else {
                    diag.stage
                };
                os::printf(
                    c"access_exit seen=%u parsed=%u last_stage=%s offset_us=%u signal=%d pair_state=%u\n".as_ptr(),
                    diag.seen, (*p).requests, stage, diag.offset_us, interrupted(), (*p).pairing.pair.state,
                );
                if diag.admission != 0 {
                    os::printf(
                        c"access_reject detail=%s air_reason=%d\n".as_ptr(),
                        crate::admission::sle_reply_admission_name(diag.admission),
                        diag.reject_reason,
                    );
                }
                if diag.budget_us != 0 {
                    os::printf(
                        c"access_budget first_us=%d response_slack_us=%.2f event_slack_us=%.2f\n"
                            .as_ptr(),
                        diag.budget_us,
                        diag.response_slack as f64 / 4.0,
                        diag.event_slack as f64 / 4.0,
                    );
                }
                for r in diag.replies.iter().take((*p).events as usize) {
                    os::printf(
                        c"access_reply k=%lld id=%llu mhz=%d status=%u reason=%u\n".as_ptr(),
                        r.k,
                        r.id,
                        r.mhz,
                        r.status,
                        r.reason,
                    );
                }
            }
            trace!(p, c"pair_summary", c",\"state\":%u,\"error\":%d,\"external\":%d,\"mic_ok\":%llu,\"mic_failed\":%llu,\"protected_tx_acked\":%llu,\"protected_rx\":%llu",
                (*p).pairing.pair.state, (*p).pairing.error, (*p).pairing.pair.external_cipher, (*p).pairing.mic_ok, (*p).pairing.mic_failed, (*p).pairing.protected_tx_acked, (*p).pairing.protected_rx);
            if terminal_runtime_destroy((&raw mut (*p).pairing).cast()) != 0 {
                rc = 1;
            }
            (&raw mut PAIR_HANDLE).write(None);
        }
        close_log(p);
        release_storage(p);
        sle_radio_pl_io_close(radio);
        if (opt.compact_records != 0 || opt.events != 0) && ((*p).err != 0 || interrupted() != 0) {
            rc = 1;
        }
        if rc != 0 && (*(*p).r).retained.fatal.is_null() {
            (*(*p).r).retained.fatal = if !(*p).reason.is_null() {
                (*p).reason
            } else if interrupted() != 0 {
                c"interrupted".as_ptr()
            } else {
                c"node_io".as_ptr()
            };
        }
        sle_radio_pl_io_retained_report(radio);
        os::printf(
            c"retained_node_exit role=T status=%d reason=%s error=%d stop=%d\n".as_ptr(),
            rc,
            if (*p).reason.is_null() {
                c"none".as_ptr()
            } else {
                (*p).reason
            },
            (*p).err,
            stopped,
        );
        rc
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_terminal_main(
    argc: i32,
    argv: *const *const c_char,
    lmac_available: i32,
) -> i32 {
    unsafe {
        let p = owner();
        (*p).r = (&raw mut RADIO).cast();
        mark(p, a::ST_MAIN);
        let args = slice::from_raw_parts(argv, argc as usize);
        let Some(opt) = crate::pl_terminal_cli::parse(args, lmac_available != 0) else {
            os::fprintf(os::stderr, USAGE.as_ptr(), *argv);
            return 2;
        };
        if opt.validate_only != 0 {
            os::printf(
                c"config_ok connection_rate=%u connection_format=ft%u lmac=%d\n".as_ptr(),
                1u32 << opt.connection_bw,
                opt.connection_format + 1,
                1,
            );
            return 0;
        }
        (&raw mut a::pl_t_options_value).write(opt);
        os::atexit(Some(exit_report));
        mark(p, a::ST_ARGS);
        if opt.dual_peer == 0 && (opt.plain_terminal != 0 || opt.secure_terminal != 0) {
            let flags = os::fcntl(0, os::F_GETFL as i32);
            if flags < 0 || os::fcntl(0, os::F_SETFL as i32, flags | os::O_NONBLOCK as i32) < 0 {
                os::perror(c"terminal stdin".as_ptr());
                return 1;
            }
        }
        // Touch fixed trace storage before radio setup, outside job timings.
        (&raw mut TX_TRACES).write_bytes(0, 1);
        (*p).tx_traces = (&raw mut TX_TRACES).cast();
        (*p).adv_traces = (&raw mut ADV_TRACES).cast();
        if opt.events != 0 {
            let n = if opt.compact_records != 0 {
                1
            } else {
                opt.events as usize
            };
            let counters = if opt.compact_records != 0 {
                4
            } else {
                2 + 2 * opt.events as usize
            };
            (*p).n_events = alloc::calloc(n as _, size_of::<a::pl_t_event>() as _).cast();
            (*p).n_counters =
                alloc::calloc(counters as _, size_of::<a::pl_t_counter>() as _).cast();
            if (*p).n_events.is_null()
                || (*p).n_counters.is_null()
                || (opt.compact_records != 0
                    && sle_pl_io_store_open(
                        (&raw mut (*p).store).cast(),
                        opt.events as u32,
                        size_of::<a::pl_t_saved>(),
                    ) != 0)
            {
                os::fprintf(os::stderr, c"ANCHOR_FOLLOW-N allocation failed\n".as_ptr());
                release_storage(p);
                return 1;
            }
            for k in 0..n {
                (&raw mut (*(*p).n_events.add(k)).tx).write_bytes(0, 1);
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
            os::perror(c"log".as_ptr());
            release_storage(p);
            return 1;
        }
        os::setvbuf((*p).log.cast(), ptr::null_mut(), os::_IOFBF as i32, 1 << 20);
        mark(p, a::ST_LOG);
        let mut sa = os::sigaction::default();
        sa.__sigaction_handler.sa_handler = Some(signal);
        os::sigaction(os::SIGINT as i32, &sa, ptr::null_mut());
        os::sigaction(os::SIGTERM as i32, &sa, ptr::null_mut());
        os::sigaction(os::SIGHUP as i32, &sa, ptr::null_mut());
        (&mut (*p).marker)[..5].copy_from_slice(b"SGCAL");
        (&mut (*p).marker)[5..11].copy_from_slice(&opt.local);
        let nonce = sle_iio_now_ns() as u64 ^ os::getpid() as u64;
        (&mut (*p).marker)[11..].copy_from_slice(&nonce.to_le_bytes()[..5]);
        let config = pl::sle_pl_node_config {
            connection_bw: opt.connection_bw,
            connection_format: opt.connection_format,
            fixed_16m: opt.fixed_16m,
            cpu: opt.cpu,
            fifo_prio: opt.fifo_prio,
            rx_gain_db: opt.rx_gain_db,
            role: pl::SLIO_ROLE_T,
            fetch_audit: 0,
        };
        let startup = pl::sle_pl_node_startup {
            check_gain: Some(check_gain),
            recover: Some(recover),
            after_rx_check: Some(rx_checked),
            before_open: Some(opening),
            after_open: Some(opened),
        };
        let mut actual = pl::sle_pl_node_schedule::default();
        if sle_pl_node_start(p.cast(), (*p).r.cast(), &config, &startup, &mut actual) != 0 {
            close_log(p);
            release_storage(p);
            return 1;
        }
        let mut rolling = if opt.rolling_fastlock != 0 {
            let radio = &*(*p).r;
            let prepared = crate::pl_fastlock::timed_recall_query(radio.fd)
                .and_then(|_| RollingFastlock::prepare(opt.cpu));
            match prepared {
                Ok(cache) => Some(cache),
                Err(rc) => {
                    crate::pl_terminal_radio::pl_t_fail(
                        p,
                        c"rolling_fastlock_calibration".as_ptr(),
                        rc,
                    );
                    return finish(p, &opt, 1, false);
                }
            }
        } else {
            None
        };
        let rc = run(p, &opt, &actual, rolling.as_mut());
        finish(
            p,
            &opt,
            rc,
            rolling.as_ref().is_some_and(RollingFastlock::active),
        )
    }
}

const USAGE: &core::ffi::CStr = c"usage: %s [--lmac] [--connection-format ft1|ft2] [--connection-rate 1|2|4 (Msym/s)] [--validate-only 1] [--local aa:..] [--seconds N] [--connect-seconds N] [--hold-seconds N]\n  --lmac: PL bidirectional owner; finite events send T 19B and receive G 1B\n  [--fixed-16m: A1 at 1M with a fixed 16 MS/s sample clock, requires --lmac]\n  [--live-phy: apply G PHY indications in a single PL link]\n  [--rolling-fastlock: use timed recall on a fixed-rate link. Direct FT2 4M at 40 slots also requires --secure-terminal]\n  [--phy-instant: protected FT1 1M <-> FT2 4M MCS6, requires --fixed-16m --secure-terminal]\n  [--observe-event K: announce the initial single-link hop and timing for a passive receiver]\n  [--access-response-us N (6000..12500, AUX to access response)] [--tx-lead-us N] [--tx-gain dB(-10..-89)] [--rx-gain-db N (manual readback, default 20)] [--log path]\n  [--ft2-tx-wire 256..1524 [--ft2-rx-wire 31..255] [--ft2-tx-after-slots N]: negotiate encrypted T DATA after FT2 4M handoff]\n  [--ft2-period-refresh: experimental preloaded FT2 1524/31 B at 40..42 slots]\n  [--stream-until-stop: renew on protected ACK with binary stdin and --log /dev/null]\n  [--preload-frame: stage queued encrypted DATA during Fastlock wait with --binary-stdin]\n  [--aggregate-sdu: pack queued notifications into encrypted FT2 PDUs with --binary-stdin]\n  [--dual-peer [--dual-events N]: two encrypted peers, automatic NOTIFY; run N further events per slot after both exchanges]\n  [--plain-terminal | --secure-terminal: SSAP stdin/stdout, 512-byte lines, requires --lmac]\n  [--diag-events K (0..288000): first K event diagnostics plus anomalies; default all]\n  [--compact-records 0|1: lossless compressed RAM/gzip; requires --diag-events]\n  [--events N (1..288000): bounded T FIRST synthetic 19-byte events; default off]\n  [--cpu -1|0|1 (default 1; -1: unchanged)] [--fifo-prio 0..99 (default 80; 0: unchanged; >0: FIFO + mlockall)]\n  [--event0-19b 0|1 : one T FIRST synthetic 19-byte PDU and ACK, then STOP]\n  [--prepare-us N] [--fire-us N] [--guard-us N] [--recover-us N] (TODO(HIL) budgets)\n  Single-link mode advertises as sle_uart_server, admits one request, then holds the link with\n  PL conditional replies; passes on connection_maintained with data acked both ways.\n";
