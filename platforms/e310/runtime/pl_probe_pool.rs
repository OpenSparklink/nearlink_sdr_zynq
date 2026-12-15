// SPDX-License-Identifier: AGPL-3.0-only

//! Two-bank RX ownership checks with a single externally supplied capacity drop.
use crate::{
    pl_objects::sle_io_context,
    pl_probe_objects::{Frame, fetch, legacy_excluded, stable, stop_close, stop_ref},
    pl_probe_recovery::{recovery_fail, recovery_stop},
    pl_probe_rx::{rx_pool_status, rx_probe_event},
    pl_probe_stimulus::{PROTO, open_probe, probe_backend, probe_payload, wait_and_ack_event},
    pl_receipts::{
        sle_io_retained_dispose, sle_io_retained_frame_valid, sle_io_retained_result_valid,
    },
    pl_retained_frame::same_ref,
    pl_session::sle_io_end,
};
use core::ffi::c_char;
use sle_crypto::{pl_abi as a, runtime_abi as os};

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rx_pool_check(path: *const c_char, frames_only: bool) -> i32 {
    unsafe {
        let (fd, mut context) = match open_probe(path, c"pool_start") {
            Ok(pair) => pair,
            Err(e) => return e,
        };
        let mut b = probe_backend();
        let mut before = a::slio_rx_status::default();
        let mut after = a::slio_rx_status::default();
        let mut retained = a::slio_rx_status::default();
        context.job = 1;
        context.seed = 77;
        context.rawinfo = 4; // Sealed empty A2, no PREPARE/FIRE.
        let mut e = sle_io_context(fd, &mut b, &context);
        if e == 0 {
            e = rx_pool_status(fd, &mut b, &mut before);
        }
        if e == 0 {
            e = rx_probe_event(fd, &mut b, 1);
        }
        if e != 0 {
            return recovery_fail(fd, c"pool_start".as_ptr(), e);
        }
        if let Err(e) = wait_and_ack_event(
            fd,
            &mut b,
            4_000_000_000,
            [c"pool_wait", c"pool_event", c"pool_observe"],
        ) {
            return e;
        }
        let mut results = [a::slio_result::default(); 2];
        e = rx_pool_status(fd, &mut b, &mut after);
        if e != 0 {
            return recovery_fail(fd, c"pool_observe".as_ptr(), e);
        }
        os::printf(
            c"rx_pool_observe results=%llu,%llu drops=%u->%u\n".as_ptr(),
            u64::from_le(after.results[0].id),
            u64::from_le(after.results[1].id),
            u32::from_le(before.capacity_drops),
            u32::from_le(after.capacity_drops),
        );
        // Keep source timestamps even if the two-bank precondition fails.
        for (i, result) in results.iter_mut().enumerate() {
            if after.results[i].id == 0 {
                continue;
            }
            e = fetch(fd, &mut b, a::SLIO_FETCH_RESULT, after.results[i], result);
            if e < 0
                || sle_io_retained_result_valid(&b, result, e as u32) == 0
                || u16::from_le(result.result_kind) != a::SLIO_RESULT_RX as u16
                || result.status != 0
                || result.reason != 0
            {
                return recovery_fail(
                    fd,
                    c"pool_rx_result".as_ptr(),
                    if e < 0 { e } else { PROTO },
                );
            }
            os::printf(
                c"rx_pool_slot bank=%u result=%llu valid=%#x header=%llu body=%llu\n".as_ptr(),
                i as u32,
                u64::from_le(result.result_id),
                u32::from_le(result.valid_flags),
                u64::from_le(result.header_anchor),
                u64::from_le(result.body_anchor),
            );
        }
        if after.results[0].id == 0
            || after.results[1].id == 0
            || after.results[0].id == after.results[1].id
            || u32::from_le(after.capacity_drops).wrapping_sub(u32::from_le(before.capacity_drops))
                != 1
        {
            return recovery_fail(fd, c"pool_two_results_and_one_drop".as_ptr(), PROTO);
        }
        let mut objects = [Frame::default(), Frame::default()];
        for i in 0..2 {
            e = fetch(
                fd,
                &mut b,
                a::SLIO_FETCH_OBJECT,
                results[i].rx_frame_ref,
                &mut objects[i],
            );
            let mut expected = [0u8; 64];
            probe_payload(expected.as_mut_ptr());
            expected[0] = expected[0].wrapping_add(u8::from(i == 0));
            if e < 0
                || sle_io_retained_frame_valid(&results[i], &objects[i].frame, e as u32) == 0
                || u32::from_le(objects[i].frame.data_bytes) != 64
                || objects[i].payload != expected
            {
                return recovery_fail(fd, c"pool_frame".as_ptr(), if e < 0 { e } else { PROTO });
            }
            e = stable(
                fd,
                &mut b,
                a::SLIO_FETCH_RESULT,
                after.results[i],
                &results[i],
            );
            if e == 0 {
                e = stable(
                    fd,
                    &mut b,
                    a::SLIO_FETCH_OBJECT,
                    results[i].rx_frame_ref,
                    &objects[i],
                );
            }
            if e != 0 {
                return recovery_fail(fd, c"pool_stability".as_ptr(), e);
            }
        }
        if !legacy_excluded(fd) {
            return recovery_fail(fd, c"pool_legacy_exclusion".as_ptr(), PROTO);
        }
        if frames_only {
            for r in after.results {
                e = sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, r);
                if e != 0 {
                    return recovery_fail(fd, c"pool_ack_keep_frames".as_ptr(), e);
                }
            }
        }
        e = rx_pool_status(fd, &mut b, &mut retained);
        if e != 0 {
            return recovery_fail(fd, c"pool_retained_status".as_ptr(), e);
        }
        for (i, result) in results.iter().enumerate() {
            if !same_ref(&retained.frames[i], &result.rx_frame_ref)
                || if frames_only {
                    retained.results[i].id != 0
                } else {
                    !same_ref(&retained.results[i], &after.results[i])
                }
            {
                return recovery_fail(fd, c"pool_independent_obligations".as_ptr(), PROTO);
            }
        }
        // New identity, not replay. Both ownership obligations still pin the old event.
        let mut attempted = b;
        attempted.event_pending = 0;
        e = rx_probe_event(fd, &mut attempted, 1);
        if e != -(a::EAGAIN as i32) {
            return recovery_fail(
                fd,
                c"pool_next_event_refused".as_ptr(),
                if e != 0 { e } else { PROTO },
            );
        }
        b.command = attempted.command;
        b.next_id = attempted.next_id;
        for i in 0..2 {
            e = if !frames_only {
                stable(
                    fd,
                    &mut b,
                    a::SLIO_FETCH_RESULT,
                    after.results[i],
                    &results[i],
                )
            } else {
                0
            };
            if e == 0 {
                e = stable(
                    fd,
                    &mut b,
                    a::SLIO_FETCH_OBJECT,
                    results[i].rx_frame_ref,
                    &objects[i],
                );
            }
            if e != 0 {
                return recovery_fail(fd, c"pool_unchanged_after_refusal".as_ptr(), e);
            }
        }
        let mut stop = a::slio_stop::default();
        e = recovery_stop(fd, &mut b, &mut stop);
        if e != 0 {
            return recovery_fail(fd, c"pool_stop_available".as_ptr(), e);
        }
        for (i, result) in results.iter().enumerate() {
            e = if !frames_only {
                sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, after.results[i])
            } else {
                0
            };
            if e == 0 {
                e = sle_io_retained_dispose(
                    fd,
                    &mut b,
                    a::SLIO_RELEASE_OBJECT,
                    result.rx_frame_ref,
                );
            }
            if e != 0 {
                return recovery_fail(fd, c"pool_dispose".as_ptr(), e);
            }
        }
        e = sle_io_retained_dispose(fd, &mut b, a::SLIO_CONSUME_STOP, stop_ref(&stop));
        if e == 0 {
            e = sle_io_end(fd, &mut b);
        }
        if e != 0 {
            return recovery_fail(fd, c"pool_end".as_ptr(), e);
        }
        e = stop_close(fd);
        os::printf(c"rx_pool result=%d frames_only=%d retained=2 capacity_drop_delta=1 next_event=EAGAIN stop=PASS\n".as_ptr(), e, i32::from(frames_only));
        e
    }
}
