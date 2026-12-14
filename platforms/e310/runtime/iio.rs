// SPDX-License-Identifier: AGPL-3.0-only

//! Reversible AD9361 sysfs configuration and Linux scheduling for E310.
use core::{cell::UnsafeCell, ffi::c_char, mem::size_of};
use sle_crypto::runtime_abi as a;
#[derive(Clone, Copy)]
struct Saved {
    path: [c_char; 160],
    value: [c_char; 96],
}
struct Attributes {
    entries: [Saved; 48],
    count: usize,
}
struct ExclusiveAttributes(UnsafeCell<Attributes>);
// Radio setup and restoration are serialized by the owning CPU0 application.
unsafe impl Sync for ExclusiveAttributes {}
static SAVED: ExclusiveAttributes = ExclusiveAttributes(UnsafeCell::new(Attributes {
    entries: [Saved {
        path: [0; 160],
        value: [0; 96],
    }; 48],
    count: 0,
}));
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_iio_read(path: *const c_char, buf: *mut c_char, n: usize) -> i32 {
    unsafe {
        let f = a::fopen(path, c"r".as_ptr());
        if f.is_null() {
            return -1;
        }
        if a::fgets(buf, n as i32, f).is_null() {
            *buf = 0;
        }
        a::fclose(f);
        let nl = a::strchr(buf, 10);
        if !nl.is_null() {
            *nl = 0;
        }
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_iio_write(path: *const c_char, value: *const c_char) -> i32 {
    unsafe {
        let f = a::fopen(path, c"w".as_ptr());
        if f.is_null() {
            a::fprintf(
                a::stderr,
                c"open %s: %s\n".as_ptr(),
                path,
                a::strerror(*a::__errno_location()),
            );
            return -1;
        }
        let mut result = if a::fputs(value, f) < 0 { -1 } else { 0 };
        if a::fclose(f) != 0 {
            result = -1;
        }
        if result != 0 {
            a::fprintf(
                a::stderr,
                c"write %s=%s: %s\n".as_ptr(),
                path,
                value,
                a::strerror(*a::__errno_location()),
            );
        }
        result
    }
}
unsafe fn strip_unit(v: *mut c_char) {
    unsafe {
        let p = a::strchr(v, 32);
        if !p.is_null() {
            *p = 0;
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_iio_set(path: *const c_char, value: *const c_char) -> i32 {
    unsafe {
        let saved = &mut *SAVED.0.get();
        let exists = saved.entries[..saved.count]
            .iter()
            .any(|v| a::strcmp(v.path.as_ptr(), path) == 0);
        if !exists && saved.count < 48 {
            let v = &mut saved.entries[saved.count];
            a::snprintf(v.path.as_mut_ptr(), v.path.len() as _, c"%s".as_ptr(), path);
            if sle_iio_read(path, v.value.as_mut_ptr(), v.value.len()) == 0 {
                strip_unit(v.value.as_mut_ptr());
                saved.count += 1;
            }
        }
        sle_iio_write(path, value)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_iio_restore_all() {
    unsafe {
        restore(false);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_iio_restore_all_checked() -> i32 {
    unsafe { restore(true) }
}
unsafe fn restore(verify: bool) -> i32 {
    unsafe {
        let saved = &mut *SAVED.0.get();
        let mut failed = false;
        for v in saved.entries[..saved.count].iter().rev() {
            let mut value = [0; 96];
            if sle_iio_write(v.path.as_ptr(), v.value.as_ptr()) != 0
                || verify && sle_iio_read(v.path.as_ptr(), value.as_mut_ptr(), value.len()) != 0
            {
                failed = true;
                continue;
            }
            if !verify {
                continue;
            }
            strip_unit(value.as_mut_ptr());
            if a::strcmp(value.as_ptr(), v.value.as_ptr()) != 0 {
                failed = true;
            }
        }
        saved.count = 0;
        if failed { -1 } else { 0 }
    }
}
pub(super) fn cpu_set(cpu: i32) -> a::cpu_set_t {
    let mut set = a::cpu_set_t::default();
    let bits = size_of_val(&set.__bits[0]) * 8;
    set.__bits[cpu as usize / bits] |= 1 << (cpu as usize % bits);
    set
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_iio_realtime(cpu: i32, priority: i32) -> i32 {
    unsafe {
        if cpu >= 0 {
            if cpu as u32 >= a::CPU_SETSIZE {
                *a::__errno_location() = a::EINVAL as i32;
                return -1;
            }
            if a::sched_setaffinity(0, size_of::<a::cpu_set_t>() as _, &cpu_set(cpu)) != 0 {
                a::perror(c"sched_setaffinity".as_ptr());
                return -1;
            }
        }
        if priority > 0 {
            let policy = a::sched_param {
                sched_priority: priority,
            };
            if a::sched_setscheduler(0, a::SCHED_FIFO as i32, &policy) != 0 {
                a::perror(c"sched_setscheduler".as_ptr());
                return -1;
            }
            if a::mlockall((a::MCL_CURRENT | a::MCL_FUTURE) as i32) != 0 {
                a::perror(c"mlockall".as_ptr());
                return -1;
            }
        }
        0
    }
}
#[unsafe(no_mangle)]
#[allow(clippy::unnecessary_cast)] // Target libc time_t/long widths differ.
pub unsafe extern "C" fn sle_iio_now_ns() -> i64 {
    unsafe {
        let mut t = a::timespec::default();
        a::clock_gettime(a::CLOCK_MONOTONIC as i32, &mut t);
        t.tv_sec as i64 * 1_000_000_000 + t.tv_nsec as i64
    }
}
