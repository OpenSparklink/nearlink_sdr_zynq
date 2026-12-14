// SPDX-License-Identifier: AGPL-3.0-only

//! RX ACK/RELEASE order, last-owner exit and retained-session recovery.
use crate::{
    pl_objects::sle_io_context,
    pl_probe_objects::{
        Frame, crc_failure, fetch, legacy_excluded, reopen, result_ref, stable, stop_close,
        stop_ref, wait_event,
    },
    pl_probe_recovery::{recovery_caps, recovery_fail, recovery_owner_exit, recovery_stop},
    pl_probe_rx::{rx_probe_event, rx_probe_result},
    pl_probe_stimulus::{PROTO, errno, open, probe_payload, probe_start},
    pl_receipts::{
        sle_io_retained_control, sle_io_retained_dispose, sle_io_retained_frame_valid,
        sle_io_retained_result_valid, sle_io_transfer,
    },
    pl_session::{sle_io_caps_bound, sle_io_end},
};
use core::ffi::{CStr, c_char};
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::pl_probe_fault::fetch_fault_exit;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rx_probe_check(
    path: *const c_char,
    mode: *const c_char,
    synchronized: i32,
) -> i32 {
    unsafe {
        let name = CStr::from_ptr(mode);
        let release_first = name == c"rx-release-first";
        let killed = name == c"rx-kill" || name == c"rx-ack-kill";
        let fetch_kill = name == c"rx-fetch-kill" || name == c"rx-result-kill";
        let orphan = name == c"rx-orphan" || name == c"rx-ack-orphan";
        let ack_before_kill = name == c"rx-ack-kill" || name == c"rx-ack-orphan";
        let with_stop = name == c"rx-stop";
        let mut b = a::sle_io_backend {
            selected: 1,
            event_selected: 1,
            retained: 1,
            ..Default::default()
        };
        let mut context = a::pl_io_phy_tx_load {
            flags: a::PL_IO_PHY_TX_CONNECT,
            lid: 0x66a275,
            crc_init: 0x123456,
            ..Default::default()
        };
        let mut fd = open(path);
        if fd < 0 {
            return -errno();
        }
        let mut e = probe_start(fd, &raw mut context.epoch);
        if e == 0 {
            e = sle_io_context(fd, &mut b, &context);
        }
        if e == 0 && name == c"rx-crc-recovery" {
            e = crc_failure(fd, &mut b);
        }
        if e == 0 {
            e = rx_probe_event(
                fd,
                &mut b,
                if synchronized != 0 || name == c"rx-crc-recovery" {
                    3
                } else {
                    0
                },
            );
        }
        if e != 0 {
            return recovery_fail(fd, c"rx_start".as_ptr(), e);
        }
        e = wait_event(fd, &mut b, 3_000_000_000);
        if e != 0 || b.terminal.status != a::SLIO_OK || b.terminal.reason != 0 {
            return recovery_fail(
                fd,
                c"rx_event_wait".as_ptr(),
                if e != 0 { e } else { PROTO },
            );
        }
        let mut event = a::slio_result::default();
        let mut held = a::slio_result::default();
        // With ordinary context results disposed, the oldest reserved result is EVENT.
        e = rx_probe_result(fd, &mut b, &mut event);
        if e < 0
            || sle_io_retained_result_valid(&b, &event, e as u32) == 0
            || u16::from_le(event.result_kind) != a::SLIO_RESULT_EVENT as u16
            || event.status != 0
            || event.reason != 0
        {
            return recovery_fail(
                fd,
                c"rx_event_result".as_ptr(),
                if e < 0 { e } else { PROTO },
            );
        }
        e = sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, result_ref(event.result_id));
        if e != 0 {
            return recovery_fail(fd, c"rx_event_ack".as_ptr(), e);
        }
        e = rx_probe_result(fd, &mut b, &mut held);
        if e < 0
            || sle_io_retained_result_valid(&b, &held, e as u32) == 0
            || u16::from_le(held.result_kind) != a::SLIO_RESULT_RX as u16
            || held.status != 0
            || held.reason != 0
            || u32::from(held.crc_state) != (a::SLIO_CHECK_PASS | (a::SLIO_CHECK_PASS << 4))
            || held.rx_frame_ref.id == 0
        {
            return recovery_fail(fd, c"rx_result".as_ptr(), if e < 0 { e } else { PROTO });
        }
        let rid = result_ref(held.result_id);
        let mut object = Frame::default();
        e = fetch(
            fd,
            &mut b,
            a::SLIO_FETCH_OBJECT,
            held.rx_frame_ref,
            &mut object,
        );
        let mut expected = [0u8; 64];
        probe_payload(expected.as_mut_ptr());
        if e < 0
            || sle_io_retained_frame_valid(&held, &object.frame, e as u32) == 0
            || u32::from_le(object.frame.data_bytes) != 64
            || object.payload != expected
        {
            return recovery_fail(
                fd,
                c"rx_frame_payload".as_ptr(),
                if e < 0 { e } else { PROTO },
            );
        }
        e = stable(fd, &mut b, a::SLIO_FETCH_RESULT, rid, &held);
        if e == 0 {
            e = stable(fd, &mut b, a::SLIO_FETCH_OBJECT, held.rx_frame_ref, &object);
        }
        if e != 0 {
            return recovery_fail(fd, c"rx_fetch_stability".as_ptr(), e);
        }
        if !legacy_excluded(fd) {
            return recovery_fail(fd, c"rx_legacy_exclusion".as_ptr(), PROTO);
        }
        let mut stop = a::slio_stop::default();
        if with_stop {
            e = recovery_stop(fd, &mut b, &mut stop);
            if e != 0 {
                return recovery_fail(fd, c"rx_held_stop".as_ptr(), e);
            }
        }
        if ack_before_kill {
            e = sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, rid);
            if e != 0 {
                return recovery_fail(fd, c"rx_ack_before_kill".as_ptr(), e);
            }
        }
        if orphan {
            os::printf(
                c"rx_orphan session=%llu epoch=%llu result=%llu frame=%llu acked=%d\n".as_ptr(),
                b.session,
                b.epoch,
                u64::from_le(held.result_id),
                u64::from_le(held.rx_frame_ref.id),
                i32::from(ack_before_kill),
            );
            os::fflush(os::stdout);
            e = recovery_owner_exit(fd, 1);
            if e == 0 {
                os::printf(
                    c"rx_orphan result=0 holder=SIGKILL next=production_recovery\n".as_ptr(),
                );
            }
            return e;
        }
        if fetch_kill {
            let result = name == c"rx-result-kill";
            e = fetch_fault_exit(
                fd,
                &mut b,
                if result {
                    a::SLIO_FETCH_RESULT
                } else {
                    a::SLIO_FETCH_OBJECT
                },
                if result { rid } else { held.rx_frame_ref },
                if result {
                    size_of_val(&held) as u32
                } else {
                    size_of_val(&object) as u32
                },
            );
            fd = -1; // Helper closed this fd and reaped the last owner.
            if e != 0 {
                return e;
            }
        }
        if killed || fetch_kill {
            fd = reopen(path, fd, &mut b, &held.rx_frame_ref);
            if fd < 0 {
                return fd;
            }
        }
        e = if !ack_before_kill {
            stable(fd, &mut b, a::SLIO_FETCH_RESULT, rid, &held)
        } else {
            0
        };
        if e == 0 {
            e = stable(fd, &mut b, a::SLIO_FETCH_OBJECT, held.rx_frame_ref, &object);
        }
        if e != 0 {
            return recovery_fail(fd, c"rx_retained_stability".as_ptr(), e);
        }
        e = sle_io_end(fd, &mut b);
        if e != -(a::EBUSY as i32) {
            return recovery_fail(fd, c"rx_early_end".as_ptr(), if e != 0 { e } else { PROTO });
        }
        let mut release = a::slio_control::default();
        let mut release_pending = false;
        if release_first {
            release = sle_io_retained_control(&mut b, a::SLIO_RELEASE_OBJECT, held.rx_frame_ref);
            let mut attempt = release;
            e = sle_io_transfer(
                fd,
                a::IOC_SLE_IO_EXEC,
                (&raw mut attempt).cast(),
                size_of_val(&attempt) as u32,
                &mut b,
            );
            if e != 0 && e != -(a::EAGAIN as i32) {
                return recovery_fail(fd, c"rx_release_first".as_ptr(), e);
            }
            release_pending = e == -(a::EAGAIN as i32);
            e = stable(fd, &mut b, a::SLIO_FETCH_RESULT, rid, &held);
            if e != 0 {
                return recovery_fail(fd, c"rx_result_after_release".as_ptr(), e);
            }
            e = sle_io_end(fd, &mut b);
            if e != -(a::EBUSY as i32) {
                return recovery_fail(
                    fd,
                    c"rx_release_still_held".as_ptr(),
                    if e != 0 { e } else { PROTO },
                );
            }
        }
        if !ack_before_kill {
            e = sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, rid);
            if e != 0 {
                return recovery_fail(fd, c"rx_ack".as_ptr(), e);
            }
        }
        if !release_first {
            e = stable(fd, &mut b, a::SLIO_FETCH_OBJECT, held.rx_frame_ref, &object);
            if e != 0 {
                return recovery_fail(fd, c"rx_frame_after_ack".as_ptr(), e);
            }
            e = sle_io_retained_dispose(fd, &mut b, a::SLIO_RELEASE_OBJECT, held.rx_frame_ref);
            if e != 0 {
                return recovery_fail(fd, c"rx_release".as_ptr(), e);
            }
        } else if release_pending {
            e = sle_io_transfer(
                fd,
                a::IOC_SLE_IO_EXEC,
                (&raw mut release).cast(),
                size_of_val(&release) as u32,
                &mut b,
            );
            if e != 0 {
                return recovery_fail(fd, c"rx_release_receipt".as_ptr(), e);
            }
        }
        if with_stop {
            let target = stop_ref(&stop);
            e = stable(fd, &mut b, a::SLIO_FETCH_STOP, target, &stop);
            if e == 0 {
                e = sle_io_retained_dispose(fd, &mut b, a::SLIO_CONSUME_STOP, target);
            }
            if e != 0 {
                return recovery_fail(fd, c"rx_stop_consume".as_ptr(), e);
            }
        }
        let mut extra = a::slio_result::default();
        e = fetch(fd, &mut b, a::SLIO_FETCH_RESULT, result_ref(0), &mut extra);
        if e != -(a::ENODATA as i32) {
            return recovery_fail(
                fd,
                c"rx_unexpected_result".as_ptr(),
                if e < 0 { e } else { PROTO },
            );
        }
        e = sle_io_end(fd, &mut b);
        if e != 0 {
            return recovery_fail(fd, c"rx_end".as_ptr(), e);
        }
        if os::close(fd) != 0 {
            return -errno();
        }
        fd = open(path);
        if fd < 0 {
            return -errno();
        }
        let mut caps = a::slio_caps::default();
        e = recovery_caps(fd, &mut b, &mut caps);
        if e != 0 || sle_io_caps_bound(&caps) != 0 {
            return recovery_fail(
                fd,
                c"rx_ordinary_reopen".as_ptr(),
                if e != 0 { e } else { PROTO },
            );
        }
        e = stop_close(fd);
        os::printf(c"rx_check mode=%s result=%d frames=1 bytes=%u result_id=%llu frame_id=%llu release_pending=%d\n".as_ptr(),
            mode, e, 64u32, u64::from_le(held.result_id), u64::from_le(held.rx_frame_ref.id), i32::from(release_pending));
        e
    }
}
