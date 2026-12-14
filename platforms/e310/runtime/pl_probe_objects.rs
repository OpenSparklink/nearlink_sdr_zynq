// SPDX-License-Identifier: AGPL-3.0-only

//! Retained RX objects, exact references and fault-preserving recovery probes.
use crate::{
    pl_probe_recovery::{
        fetch_stability, recovery_caps, recovery_fail, recovery_owner_exit, recovery_snapshot,
    },
    pl_probe_rx::{rx_crc_status, rx_probe_event, rx_probe_result},
    pl_probe_stimulus::{PROTO, errno, open},
    pl_radio::mono_ns,
    pl_receipts::{sle_io_retained_dispose, sle_io_retained_fetch, sle_io_retained_result_valid},
    pl_retained_frame::same_ref,
    pl_session::sle_io_caps_bound,
    pl_transport_event::sle_io_event_wait,
};
use core::{ffi::c_char, ptr};
use sle_crypto::{pl_abi as a, runtime_abi as os};

#[repr(C)]
pub(super) struct Frame {
    pub frame: a::slio_frame,
    pub payload: [u8; 64],
}
impl Default for Frame {
    fn default() -> Self {
        Self {
            frame: a::slio_frame::default(),
            payload: [0; 64],
        }
    }
}
pub(super) fn result_ref(id: u64) -> a::slio_ref {
    a::slio_ref {
        id,
        kind: (a::SLIO_RESULT as u16).to_le(),
        ..Default::default()
    }
}
pub(super) fn stop_ref(stop: &a::slio_stop) -> a::slio_ref {
    a::slio_ref {
        id: stop.h.command_id,
        generation: 1u32.to_le(),
        kind: (a::SLIO_STOP as u16).to_le(),
        ..Default::default()
    }
}
pub(super) unsafe fn fetch<T>(
    fd: i32,
    b: *mut a::sle_io_backend,
    op: u32,
    target: a::slio_ref,
    object: &mut T,
) -> i32 {
    unsafe {
        sle_io_retained_fetch(
            fd,
            b,
            op,
            target,
            ptr::from_mut(object).cast(),
            size_of::<T>() as u32,
        )
    }
}
pub(super) unsafe fn stable<T>(
    fd: i32,
    b: *mut a::sle_io_backend,
    op: u32,
    target: a::slio_ref,
    object: &T,
) -> i32 {
    unsafe {
        fetch_stability(
            fd,
            b,
            op,
            target,
            ptr::from_ref(object).cast(),
            size_of::<T>() as u32,
        )
    }
}
pub(super) unsafe fn wait_event(fd: i32, b: *mut a::sle_io_backend, budget: u64) -> i32 {
    unsafe {
        let deadline = mono_ns() + budget;
        loop {
            let e = sle_io_event_wait(fd, b, 100);
            if e != -(a::EAGAIN as i32) || mono_ns() >= deadline {
                return e;
            }
        }
    }
}
pub(super) unsafe fn legacy_excluded(fd: i32) -> bool {
    unsafe {
        [
            a::IOC_PL_IO_PHY_READ,
            a::IOC_PL_IO_PHY_READ2,
            a::IOC_PL_IO_PHY_POLL,
        ]
        .into_iter()
        .all(|op| {
            os::ioctl(fd, op, ptr::null_mut::<core::ffi::c_void>()) == -1
                && errno() == a::EOPNOTSUPP as i32
        })
    }
}
pub(super) unsafe fn stop_close(fd: i32) -> i32 {
    unsafe {
        let mut e = if os::ioctl(fd, a::IOC_PL_IO_STOP) != 0 {
            -errno()
        } else {
            0
        };
        if os::close(fd) != 0 && e == 0 {
            e = -errno();
        }
        e
    }
}

pub(super) unsafe fn reopen(
    path: *const c_char,
    fd: i32,
    b: *mut a::sle_io_backend,
    frame: &a::slio_ref,
) -> i32 {
    unsafe {
        let mut e = if fd >= 0 {
            recovery_owner_exit(fd, 1)
        } else {
            0
        };
        if e != 0 {
            return e;
        }
        let fd = open(path);
        if fd < 0 {
            return -errno();
        }
        let mut caps = a::slio_caps::default();
        let mut snapshot = a::slio_recovery::default();
        e = recovery_caps(fd, b, &mut caps);
        if e != 0
            || sle_io_caps_bound(&caps) == 0
            || u64::from_le(caps.h.session_id) != (*b).session
            || u64::from_le(caps.h.epoch) != (*b).epoch
            || u32::from_le(caps.h.profile_gen) != (*b).profile_gen
        {
            return recovery_fail(
                fd,
                c"rx_reopen_binding".as_ptr(),
                if e != 0 { e } else { PROTO },
            );
        }
        e = recovery_snapshot(fd, b, &mut snapshot);
        if e != 0 {
            return recovery_fail(fd, c"rx_reopen_snapshot".as_ptr(), e);
        }
        let mut found = 0;
        for f in &snapshot.frames {
            if f.id == 0 {
                continue;
            }
            if !same_ref(f, frame) {
                return recovery_fail(fd, c"rx_reopen_frame_identity".as_ptr(), PROTO);
            }
            found += 1;
        }
        if found != 1 || snapshot.stop.id != 0 {
            return recovery_fail(fd, c"rx_reopen_obligations".as_ptr(), PROTO);
        }
        let mut mode = a::slio_mode {
            size: size_of::<a::slio_mode>() as u32,
            mode: a::SLIO_IO_MODE_RETAINED,
            ..Default::default()
        };
        if os::ioctl(fd, a::IOC_SLE_IO_MODE, &raw mut mode) != -1 || errno() != a::EPERM as i32 {
            return recovery_fail(fd, c"rx_reopen_mode".as_ptr(), PROTO);
        }
        os::printf(
            c"rx_reopened killed=1 frame=%llu flags=%#x\n".as_ptr(),
            u64::from_le(frame.id),
            u32::from_le(snapshot.flags),
        );
        fd
    }
}

pub(super) unsafe fn crc_failure(fd: i32, b: *mut a::sle_io_backend) -> i32 {
    unsafe {
        let mut e = rx_probe_event(fd, b, 3);
        if e != 0 {
            return e;
        }
        e = wait_event(fd, b, 3_000_000_000);
        if e != 0 || (*b).terminal.status != a::SLIO_OK || (*b).terminal.reason != 0 {
            return if e != 0 { e } else { PROTO };
        }
        let mut result = a::slio_result::default();
        let mut failed_id = 0;
        for index in 0..2 {
            e = rx_probe_result(fd, b, &mut result);
            if e < 0 || sle_io_retained_result_valid(b, &result, e as u32) == 0 {
                if index == 1 {
                    os::printf(
                        c"rx_crc_missing event=%llu event_completed=1 fetch_error=%d\n".as_ptr(),
                        (*b).event_id,
                        e,
                    );
                    rx_crc_status(fd, b, c"missing".as_ptr());
                }
                return if e < 0 { e } else { PROTO };
            }
            os::printf(
                c"rx_crc_result event=%llu id=%llu kind=%u status=%u reason=%u\n".as_ptr(),
                (*b).event_id,
                u64::from_le(result.result_id),
                u32::from(u16::from_le(result.result_kind)),
                u32::from(u16::from_le(result.status)),
                u32::from_le(result.reason),
            );
            if index == 0 {
                if u16::from_le(result.result_kind) != a::SLIO_RESULT_EVENT as u16
                    || result.status != 0
                    || result.reason != 0
                {
                    return PROTO;
                }
            } else {
                if u16::from_le(result.result_kind) != a::SLIO_RESULT_RX as u16
                    || u16::from_le(result.status) != a::SLIO_FAILED as u16
                    || u32::from_le(result.reason) != a::SLIO_REASON_CRC_FAIL
                    || u32::from(result.crc_state) != a::SLIO_CHECK_PASS | (a::SLIO_CHECK_FAIL << 4)
                    || result.rx_frame_ref.id != 0
                    || result.rx_frame_ref.generation != 0
                    || result.rx_frame_ref.kind != 0
                {
                    return PROTO;
                }
                failed_id = u64::from_le(result.result_id);
            }
            let target = result_ref(result.result_id);
            e = stable(fd, b, a::SLIO_FETCH_RESULT, target, &result);
            if e == 0 {
                e = sle_io_retained_dispose(fd, b, a::SLIO_ACK_RESULT, target);
            }
            if e != 0 {
                return e;
            }
        }
        e = fetch(fd, b, a::SLIO_FETCH_RESULT, result_ref(0), &mut result);
        if e != -(a::ENODATA as i32) {
            return if e < 0 { e } else { PROTO };
        }
        (*b).event_pending = 0;
        e = rx_crc_status(fd, b, c"after".as_ptr());
        if e != 0 {
            return e;
        }
        os::printf(
            c"rx_crc_failure result=0 session=%llu epoch=%llu failed_id=%llu crc=0x32 frame=0\n"
                .as_ptr(),
            (*b).session,
            (*b).epoch,
            failed_id,
        );
        os::fflush(os::stdout);
        0
    }
}
