// SPDX-License-Identifier: AGPL-3.0-only

//! Consecutive, epoch-qualified IQ records fed into the streaming demodulator.
use core::{
    ffi::c_void,
    mem::size_of,
    ptr::{self, addr_of_mut},
};
use sle_crypto::runtime_abi as a;
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_scan_schedule(cpu: i32, priority: i32) -> i32 {
    unsafe {
        if cpu < -1 || cpu >= a::CPU_SETSIZE as i32 || !(0..=99).contains(&priority) {
            *a::__errno_location() = a::EINVAL as i32;
            return -1;
        }
        if cpu >= 0 {
            let requested = crate::iio::cpu_set(cpu);
            let mut actual = a::cpu_set_t::default();
            if a::sched_setaffinity(0, size_of::<a::cpu_set_t>() as _, &requested) != 0
                || a::sched_getaffinity(0, size_of::<a::cpu_set_t>() as _, &mut actual) != 0
            {
                return -1;
            }
            if requested.__bits != actual.__bits {
                *a::__errno_location() = a::EPROTO as i32;
                return -1;
            }
        }
        if priority != 0 {
            let requested = a::sched_param {
                sched_priority: priority,
            };
            let mut actual = a::sched_param::default();
            if a::sched_setscheduler(0, a::SCHED_FIFO as i32, &requested) != 0 {
                return -1;
            }
            let policy = a::sched_getscheduler(0);
            if policy < 0 || a::sched_getparam(0, &mut actual) != 0 {
                return -1;
            }
            if policy != a::SCHED_FIFO as i32 || actual.sched_priority != priority {
                *a::__errno_location() = a::EPROTO as i32;
                return -1;
            }
        }
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_scan_init(
    s: *mut a::sle_pl_io_scan,
    epoch: u64,
    mhz: i32,
    seed: u32,
    callback: a::sle_frame_cb_t,
    user: *mut c_void,
) -> i32 {
    unsafe {
        if s.is_null() {
            return -1;
        }
        ptr::write_bytes(s, 0, 1);
        (*s).epoch = epoch;
        if epoch == 0
            || !(2402..=2480).contains(&mhz)
            || seed > 127
            || a::sle_demod_channel_init_bypass(
                addr_of_mut!((*s).demod),
                4_000_000.0,
                0.0,
                mhz,
                callback,
                user,
            ) != 0
            || a::sle_demod_add_broadcast_target(addr_of_mut!((*s).demod), seed as u8, 0) != 0
        {
            (*s).failed = 1;
            return -1;
        }
        a::sle_demod_set_dedup(addr_of_mut!((*s).demod), 1);
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_scan_set_initial_prefix(
    s: *mut a::sle_pl_io_scan,
    enable: i32,
) -> i32 {
    unsafe {
        if s.is_null() || (*s).failed != 0 || (*s).records != 0 || !(0..=1).contains(&enable) {
            return -1;
        }
        (*s).allow_initial_prefix = enable;
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_scan_iq(
    s: *mut a::sle_pl_io_scan,
    iq: *const i16,
    m: *const a::sle_pl_io_meta,
) -> i32 {
    unsafe {
        if s.is_null() || (*s).failed != 0 {
            return -1;
        }
        if iq.is_null()
            || m.is_null()
            || (*m).epoch != (*s).epoch
            || ((*m).sequence != (*s).next_sequence
                && !((*s).allow_initial_prefix != 0 && (*s).records == 0))
            || (*m).flags
                != if (*s).records == 0 && (*m).sequence != 0 {
                    7
                } else {
                    5
                }
            || ((*s).records != 0 && (*m).base != (*s).base)
            || (*m).base >= u64::MAX - (*m).last
            || (*m).first > i64::MAX as u64 - 1024
            || (*m).sequence > (u64::MAX - 1023) / 1024
            || (*m).first != (*m).sequence * 1024
            || (*m).last != (*m).first + 1023
        {
            (*s).failed = 1;
            return -1;
        }
        if a::sle_demod_channel_process(addr_of_mut!((*s).demod), iq, 1024, (*m).first) != 0 {
            (*s).failed = 1;
            return -1;
        }
        (*s).base = (*m).base;
        (*s).next_sequence = (*m).sequence + 1;
        (*s).records += 1;
        0
    }
}
