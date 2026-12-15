// SPDX-License-Identifier: AGPL-3.0-only

//! Common startup and verified restoration for the PL G and T programs.
use core::ffi::{c_char, c_void};
use sle_crypto::{pl_abi as a, pl_terminal_abi as terminal, runtime_abi as os};

use crate::{
    iio::{sle_iio_realtime, sle_iio_restore_all, sle_iio_restore_all_checked},
    pl_radio::{sle_radio_pl_io_close, sle_radio_pl_io_open},
};

pub(super) const TERMINAL_DEFAULTS: terminal::pl_t_options = terminal::pl_t_options {
    local: [0xc2, 0x53, 0x4c, 0x45, 0, 0x20],
    seconds: 60,
    connect_seconds: 30,
    hold_seconds: 6,
    tx_lead_us: 400,
    rx_gain_db: 20,
    access_response_us: terminal::T_RSP_US as i32,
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

pub(super) unsafe fn bounded(s: *const c_char, base: i32, low: i32, high: i32) -> Option<i32> {
    unsafe {
        let mut end = core::ptr::null_mut();
        *os::__errno_location() = 0;
        let n = os::strtoll(s, &mut end, base);
        (*os::__errno_location() == 0
            && end.cast_const() != s
            && *end == 0
            && (i64::from(low)..=i64::from(high)).contains(&n))
        .then_some(n as i32)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_node_start(
    owner: *mut c_void,
    radio: *mut a::sle_radio_pl_io,
    config: *const a::sle_pl_node_config,
    startup: *const a::sle_pl_node_startup,
    actual: *mut a::sle_pl_node_schedule,
) -> i32 {
    unsafe {
        let cfg = &*config;
        let startup = &*startup;
        if sle_iio_realtime(cfg.cpu, cfg.fifo_prio) != 0 {
            os::fprintf(
                os::stderr,
                c"realtime_setup failed cpu=%d fifo_prio=%d (syscall reason above)\n".as_ptr(),
                cfg.cpu,
                cfg.fifo_prio,
            );
            return 1;
        }
        let cpu = os::sched_getcpu();
        let policy = os::sched_getscheduler(0);
        let mut sched = os::sched_param::default();
        if cpu < 0 || policy < 0 || os::sched_getparam(0, &mut sched) != 0 {
            os::perror(c"realtime_readback".as_ptr());
            return 1;
        }
        let priority = sched.sched_priority;
        if (cfg.cpu >= 0 && cpu != cfg.cpu)
            || (cfg.fifo_prio > 0 && (policy != os::SCHED_FIFO as i32 || priority != cfg.fifo_prio))
        {
            os::fprintf(
                os::stderr,
                c"realtime_mismatch requested cpu=%d fifo_prio=%d actual cpu=%d policy=%d priority=%d\n".as_ptr(),
                cfg.cpu, cfg.fifo_prio, cpu, policy, priority,
            );
            return 1;
        }
        actual.write(a::sle_pl_node_schedule {
            cpu,
            policy,
            priority,
        });
        if (startup.check_gain.unwrap())() != 0 {
            os::fprintf(
                os::stderr,
                c"RX1 gain is not manual %d dB\n".as_ptr(),
                cfg.rx_gain_db,
            );
            return 1;
        }
        if let Some(f) = startup.after_rx_check {
            f(owner);
        }
        if let Some(f) = startup.before_open {
            f(owner);
        }
        let e = sle_radio_pl_io_open(radio);
        if let Some(f) = startup.after_open {
            f(owner);
        }
        if e != 0 {
            os::fprintf(os::stderr, c"pl_io open: %s\n".as_ptr(), os::strerror(-e));
            return 1;
        }
        let access_16m = cfg.fixed_16m != 0 || cfg.connection_bw != 0 || cfg.connection_format == 1;
        if access_16m {
            let e = crate::pl_connection_rate::capable(
                (*radio).fd,
                cfg.connection_format == 1,
                cfg.connection_bw,
                cfg.fixed_16m != 0,
            );
            if e != 0 {
                os::fprintf(
                    os::stderr,
                    c"connection PHY unavailable: %s\n".as_ptr(),
                    os::strerror(-e),
                );
                sle_radio_pl_io_close(radio);
                return 1;
            }
        }
        (*radio).fixed_16m = u8::from(cfg.fixed_16m != 0);
        (*radio).io_backend.retained = 1;
        (*radio).io_backend.lmac_requested = 1;
        (*radio).io_backend.selected = 1;
        (*radio).io_backend.event_selected = 1;
        (*radio).io_backend.role = cfg.role;
        (*radio).retained.audit_requested = cfg.fetch_audit;
        let e = (startup.recover.unwrap())(owner);
        if e != 0 {
            os::fprintf(
                os::stderr,
                c"retained recovery: %s (%s)\n".as_ptr(),
                (*radio).retained.fatal,
                os::strerror(-e),
            );
            sle_radio_pl_io_close(radio);
            return 1;
        }
        if cfg.role == a::SLIO_ROLE_T {
            if let Err(e) = crate::pl_fastlock::save_lo(&mut *radio) {
                os::fprintf(os::stderr, c"LO snapshot: %s\n".as_ptr(), os::strerror(-e));
                sle_radio_pl_io_close(radio);
                return 1;
            }
            (*radio).restore_lo = 1;
        }
        if access_16m && let Err(e) = crate::pl_connection_rate::prepare(&mut *radio) {
            let restore = sle_iio_restore_all_checked();
            os::fprintf(
                os::stderr,
                c"access PHY setup failed: %s restore=%d\n".as_ptr(),
                os::strerror(-e),
                restore,
            );
            sle_radio_pl_io_close(radio);
            return 1;
        }
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_node_restore(
    stopped: i32,
    events: i32,
    reason: *mut *const c_char,
    status: i32,
) -> i32 {
    unsafe {
        if stopped != 0 {
            reason.write(c"stop_unproven".as_ptr());
            return 1;
        }
        if events != 0 {
            if sle_iio_restore_all_checked() != 0 {
                reason.write(c"restore_failed".as_ptr());
                return 1;
            }
        } else {
            sle_iio_restore_all();
        }
        status
    }
}

pub(super) unsafe fn rx_gain_check(expected: i32) -> i32 {
    unsafe {
        let mut mode = [0; 32];
        let mut gain = [0; 32];
        if crate::iio::sle_iio_read(
            c"/sys/bus/iio/devices/iio:device0/in_voltage0_gain_control_mode".as_ptr(),
            mode.as_mut_ptr(),
            mode.len(),
        ) != 0
            || crate::iio::sle_iio_read(
                c"/sys/bus/iio/devices/iio:device0/in_voltage0_hardwaregain".as_ptr(),
                gain.as_mut_ptr(),
                gain.len(),
            ) != 0
        {
            return -1;
        }
        let mut end = core::ptr::null_mut();
        let db = os::strtod(gain.as_ptr(), &mut end);
        if os::strcmp(mode.as_ptr(), c"manual".as_ptr()) != 0
            || end.cast_const() == gain.as_ptr()
            || os::strcmp(end, c" dB".as_ptr()) != 0
            || db != f64::from(expected)
        {
            -1
        } else {
            0
        }
    }
}
