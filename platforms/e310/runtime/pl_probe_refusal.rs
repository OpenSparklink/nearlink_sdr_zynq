// SPDX-License-Identifier: AGPL-3.0-only

//! Pre-binding diagnostic and legacy-mailbox refusal checks.
use crate::{
    pl_probe_objects::legacy_excluded,
    pl_probe_recovery::{equal, recovery_caps, recovery_fail},
    pl_probe_stimulus::{PROTO, errno, open},
    pl_session::sle_io_caps_bound,
};
use core::ffi::c_char;
use sle_crypto::{pl_abi as a, runtime_abi as os};

#[unsafe(no_mangle)]
pub unsafe extern "C" fn diagnostic_disabled(path: *const c_char) -> i32 {
    unsafe {
        let fd = open(path);
        if fd < 0 {
            return -errno();
        }
        let mut before = a::slio_caps::default();
        let mut after = a::slio_caps::default();
        let mut discovery = a::sle_io_backend::default();
        let mut e = recovery_caps(fd, &mut discovery, &mut before);
        if e != 0 || sle_io_caps_bound(&before) != 0 {
            return recovery_fail(
                fd,
                c"diagnostic_disabled_binding".as_ptr(),
                if e != 0 { e } else { -(a::EBUSY as i32) },
            );
        }
        let mut d = a::slio_diagnostic {
            size: size_of::<a::slio_diagnostic>() as u32,
            operation: 2,
            ..Default::default()
        };
        if os::ioctl(fd, a::IOC_SLE_IO_DIAGNOSTIC, &raw mut d) != -1
            || errno() != a::EOPNOTSUPP as i32
        {
            return recovery_fail(fd, c"diagnostic_disabled_refusal".as_ptr(), PROTO);
        }
        e = recovery_caps(fd, &mut discovery, &mut after);
        if e != 0 || !equal(&before, &after) {
            return recovery_fail(
                fd,
                c"diagnostic_disabled_unchanged".as_ptr(),
                if e != 0 { e } else { PROTO },
            );
        }
        if os::close(fd) != 0 {
            return -errno();
        }
        os::printf(
            c"diagnostic_disabled result=0 ioctl=EOPNOTSUPP caps=unchanged bound=0\n".as_ptr(),
        );
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn legacy_retained_reject(path: *const c_char) -> i32 {
    unsafe {
        let fd = open(path);
        if fd < 0 {
            return -errno();
        }
        let mut b = a::sle_io_backend::default();
        let mut caps = a::slio_caps::default();
        let mut e = recovery_caps(fd, &mut b, &mut caps);
        if e != 0 || sle_io_caps_bound(&caps) != 0 {
            return recovery_fail(
                fd,
                c"legacy_unbound_caps".as_ptr(),
                if e != 0 { e } else { -(a::EBUSY as i32) },
            );
        }
        if !legacy_excluded(fd) {
            return recovery_fail(fd, c"legacy_unbound_refusal".as_ptr(), PROTO);
        }
        if os::ioctl(fd, a::IOC_PL_IO_STOP) != 0 {
            return recovery_fail(fd, c"legacy_unbound_stop".as_ptr(), -errno());
        }
        e = recovery_caps(fd, &mut b, &mut caps);
        if e != 0 || sle_io_caps_bound(&caps) != 0 {
            return recovery_fail(
                fd,
                c"legacy_unbound_preserved".as_ptr(),
                if e != 0 { e } else { PROTO },
            );
        }
        if os::close(fd) != 0 {
            return -errno();
        }
        os::printf(
            c"legacy_retained_reject result=0 reads=EOPNOTSUPP stop=PASS bound=0\n".as_ptr(),
        );
        0
    }
}
