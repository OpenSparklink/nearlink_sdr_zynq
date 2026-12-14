// SPDX-License-Identifier: AGPL-3.0-only

//! Convert the logical PL sample clock to bounded monotonic waits.

use crate::{iio::sle_iio_now_ns, pl_retained::sle_radio_pl_io_retained_idle};
use core::{ffi::c_long, ptr};
use sle_crypto::{engine_abi::RADIO_FS, pl_abi as pl, runtime_abi as os};

pub(super) const MAX_WAIT_US: i64 = 20_000;
const SAMPLES_PER_US: i64 = RADIO_FS as i64 / 1_000_000;
const NS_PER_SAMPLE: i64 = 1_000_000_000 / RADIO_FS as i64;

// The monotonic timestamp is taken before reading the sample counter so ioctl
// latency does not push the estimated deadline farther out.
pub(super) fn sample_deadline_ns(start_ns: i64, now: i64, target: i64) -> i64 {
    start_ns.saturating_add(
        target
            .saturating_sub(now)
            .max(0)
            .saturating_mul(NS_PER_SAMPLE),
    )
}

pub(super) fn remaining_us(now_ns: i64, deadline_ns: i64) -> i64 {
    let ns = deadline_ns.saturating_sub(now_ns).max(0);
    ns / 1000 + i64::from(ns % 1000 != 0)
}

pub(super) fn sample_pause_us(start_ns: i64, now: i64, target: i64, now_ns: i64) -> c_long {
    let rem_us = target.saturating_sub(now) / SAMPLES_PER_US;
    let sleep_us = match rem_us {
        501.. => rem_us - 400,
        101..=500 => rem_us - 50,
        _ => (rem_us - 50).clamp(0, 50),
    };
    (sleep_us - now_ns.saturating_sub(start_ns) / 1000).clamp(0, MAX_WAIT_US) as c_long
}

pub(super) fn sleep_us(us: c_long) {
    if us > 0 {
        let timeout = os::timespec {
            tv_sec: 0,
            tv_nsec: us * 1000,
        };
        unsafe { os::nanosleep(&timeout, ptr::null_mut()) };
    }
}

pub(super) unsafe fn wait_readable(
    r: *mut pl::sle_radio_pl_io,
    deadline_ns: i64,
    min_us: i64,
    live: impl Fn() -> bool,
) -> i32 {
    unsafe {
        while live() {
            let rem_us = remaining_us(sle_iio_now_ns(), deadline_ns);
            // Buffered frames become readable only after the retained EVENT drains.
            if rem_us == 0
                || (*r).retained.stage != 0
                || ((*r).io_backend.event_pending == 0 && (*r).retained.queued != 0)
            {
                break;
            }
            let rc = sle_radio_pl_io_retained_idle(r, rem_us.clamp(min_us, MAX_WAIT_US) as c_long);
            if rc != 0 {
                return rc;
            }
        }
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sample_wait_leaves_a_guard_and_caps_each_sleep() {
        let now = 4_000_000;
        let start_ns = 1_000_000_000;
        let target = |us| now + us * SAMPLES_PER_US;
        assert_eq!(sample_deadline_ns(start_ns, now, now + 1), start_ns + 250);
        assert_eq!(
            sample_pause_us(start_ns, now, target(70_000), start_ns),
            20_000
        );
        assert_eq!(sample_pause_us(start_ns, now, target(501), start_ns), 101);
        assert_eq!(sample_pause_us(start_ns, now, target(500), start_ns), 450);
        assert_eq!(
            sample_pause_us(start_ns, now, target(100), start_ns + 7_000),
            43
        );
        assert_eq!(sample_pause_us(start_ns, now, target(50), start_ns), 0);
    }
}
