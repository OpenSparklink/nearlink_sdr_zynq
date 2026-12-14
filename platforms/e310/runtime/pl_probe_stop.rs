// SPDX-License-Identifier: AGPL-3.0-only

//! Verify post-freeze peer completion without accepting another RX.
use crate::{
    pl_objects::sle_io_context,
    pl_probe_objects::{fetch, result_ref, stable, stop_close, stop_ref},
    pl_probe_recovery::{recovery_fail, recovery_stop},
    pl_probe_rx::{rx_pool_status, rx_probe_event, rx_probe_result},
    pl_probe_stimulus::{PROTO, errno, open, probe_start, trigger},
    pl_receipts::{sle_io_retained_dispose, sle_io_retained_result_valid},
    pl_retained_frame::same_ref,
    pl_session::sle_io_end,
};
use core::ffi::c_char;
use sle_crypto::{pl_abi as a, runtime_abi as os};

fn cancelled(event: &a::slio_result) -> bool {
    u16::from_le(event.result_kind) == a::SLIO_RESULT_EVENT as u16
        && u16::from_le(event.status) == a::SLIO_CANCELLED as u16
        && u32::from_le(event.reason) == a::SLIO_REASON_STOPPED
        && u32::from_le(event.valid_flags) & (a::SLIO_VALID_FIRST | a::SLIO_VALID_LAST) == 0
}

fn empty_rx(status: &a::slio_rx_status) -> bool {
    let empty = a::slio_ref::default();
    status
        .results
        .iter()
        .chain(&status.frames)
        .all(|v| same_ref(v, &empty))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rx_after_freeze(path: *const c_char) -> i32 {
    unsafe {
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
        let fd = open(path);
        if fd < 0 {
            return -errno();
        }
        let mut stop = a::slio_stop::default();
        let mut event = a::slio_result::default();
        let mut extra = a::slio_result::default();
        let mut before = a::slio_rx_status::default();
        let mut after = a::slio_rx_status::default();
        let mut e = probe_start(fd, &raw mut context.epoch);
        if e == 0 {
            e = sle_io_context(fd, &mut b, &context);
        }
        if e == 0 {
            e = rx_probe_event(fd, &mut b, 0);
        }
        if e == 0 {
            e = recovery_stop(fd, &mut b, &mut stop);
        }
        if e != 0 {
            return recovery_fail(fd, c"freeze_start".as_ptr(), e);
        }
        e = rx_probe_result(fd, &mut b, &mut event);
        if e >= 0 {
            os::printf(
                c"freeze_terminal kind=%u status=%u reason=%u valid=%#x\n".as_ptr(),
                u32::from(u16::from_le(event.result_kind)),
                u32::from(u16::from_le(event.status)),
                u32::from_le(event.reason),
                u32::from_le(event.valid_flags),
            );
        }
        if e < 0 || sle_io_retained_result_valid(&b, &event, e as u32) == 0 || !cancelled(&event) {
            return recovery_fail(
                fd,
                c"freeze_event_terminal".as_ptr(),
                if e < 0 { e } else { PROTO },
            );
        }
        e = rx_pool_status(fd, &mut b, &mut before);
        if e != 0 {
            return recovery_fail(fd, c"freeze_before".as_ptr(), e);
        }
        if !empty_rx(&before) {
            return recovery_fail(fd, c"freeze_unexpected_rx".as_ptr(), PROTO);
        }
        os::printf(
            c"rx_frozen freeze=%#x drain=%#x event_result=%llu status=%u reason=%u\n".as_ptr(),
            u32::from_le(stop.freeze_ack),
            u32::from_le(stop.drain_ack),
            u64::from_le(event.result_id),
            u32::from(u16::from_le(event.status)),
            u32::from_le(event.reason),
        );
        os::fflush(os::stdout);
        // Peer sends only after every participant acknowledged FREEZE/DRAIN.
        let (ready, ok) = trigger(2000, b'G');
        if !ok {
            return recovery_fail(
                fd,
                c"freeze_peer_completion".as_ptr(),
                if ready < 0 {
                    -errno()
                } else {
                    -(a::ETIMEDOUT as i32)
                },
            );
        }
        e = rx_pool_status(fd, &mut b, &mut after);
        if e != 0 {
            return recovery_fail(fd, c"freeze_after".as_ptr(), e);
        }
        if !empty_rx(&after) || before.capacity_drops != after.capacity_drops {
            return recovery_fail(fd, c"freeze_new_rx_observation".as_ptr(), PROTO);
        }
        let event_ref = result_ref(event.result_id);
        let stop_ref = stop_ref(&stop);
        e = stable(fd, &mut b, a::SLIO_FETCH_RESULT, event_ref, &event);
        if e == 0 {
            e = stable(fd, &mut b, a::SLIO_FETCH_STOP, stop_ref, &stop);
        }
        if e == 0 {
            e = sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, event_ref);
        }
        if e != 0 {
            return recovery_fail(fd, c"freeze_retained_and_ack".as_ptr(), e);
        }
        e = fetch(fd, &mut b, a::SLIO_FETCH_RESULT, result_ref(0), &mut extra);
        if e != -(a::ENODATA as i32) {
            return recovery_fail(
                fd,
                c"freeze_extra_result".as_ptr(),
                if e < 0 { e } else { PROTO },
            );
        }
        e = sle_io_retained_dispose(fd, &mut b, a::SLIO_CONSUME_STOP, stop_ref);
        if e == 0 {
            e = sle_io_end(fd, &mut b);
        }
        if e != 0 {
            return recovery_fail(fd, c"freeze_end".as_ptr(), e);
        }
        e = stop_close(fd);
        os::printf(
            c"rx_after_freeze result=%d peer_frames=1 new_rx=0 retained=unchanged\n".as_ptr(),
            e,
        );
        e
    }
}
