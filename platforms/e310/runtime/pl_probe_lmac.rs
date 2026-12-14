// SPDX-License-Identifier: AGPL-3.0-only

//! Eight externally triggered RX observations checked against the built-in RX mirror.
use crate::{
    pl_objects::sle_io_context,
    pl_probe_objects::{Frame, fetch, result_ref, stable, stop_ref, wait_event},
    pl_probe_recovery::{recovery_fail, recovery_stop},
    pl_probe_rx::{rx_probe_event, rx_probe_result},
    pl_probe_stimulus::{PROTO, errno, open, probe_payload, probe_start},
    pl_receipts::{
        sle_io_retained_dispose, sle_io_retained_frame_valid, sle_io_retained_result_valid,
    },
    pl_retained_frame::Mirror,
    pl_session::sle_io_end,
};
use core::ffi::c_char;
use sle_crypto::{pl_abi as a, runtime_abi as os};
unsafe extern "C" {
    fn sle_pl_mirror_provider() -> Option<Mirror>;
    fn sle_pl_mirror_initialize();
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rx_lmac_check(path: *const c_char) -> i32 {
    unsafe {
        let Some(mirror) = sle_pl_mirror_provider() else {
            return -(a::EOPNOTSUPP as i32);
        };
        let mut b = a::sle_io_backend {
            selected: 1,
            event_selected: 1,
            retained: 1,
            rx_lmac: 1,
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
        let mut e = probe_start(fd, &raw mut context.epoch);
        if e == 0 {
            e = sle_io_context(fd, &mut b, &context);
        }
        if e != 0 {
            return recovery_fail(fd, c"lmac_install".as_ptr(), e);
        }
        let (mut tx_sn, mut rx_nesn, mut deliver) = (false, false, false);
        let mut mirrored = 0i8;
        let mut applied = 0u64;
        sle_pl_mirror_initialize();
        mirror(
            b.context,
            true,
            false,
            false,
            false,
            0,
            0,
            &mut mirrored,
            &mut tx_sn,
            &mut rx_nesn,
            &mut applied,
            &mut deliver,
        );
        if mirrored != 0 || applied != 0 || deliver {
            return recovery_fail(fd, c"lmac_mirror_install".as_ptr(), PROTO);
        }
        let mut sequence = 0u32;
        let mut delivered = 0u32;
        const BITS: [u8; 8] = [6, 10, 4, 8, 0, 6, 0, 4];
        const CONTENT: [u8; 8] = [0, 0, 2, 2, 4, 5, 6, 7];
        for packet in 0..8 {
            let failed = packet == 4 || packet == 6;
            let fresh = matches!(packet, 0 | 2 | 5 | 7);
            e = rx_probe_event(fd, &mut b, 3);
            if e != 0 {
                return recovery_fail(fd, c"lmac_event".as_ptr(), e);
            }
            e = wait_event(fd, &mut b, 3_000_000_000);
            if e != 0 || b.terminal.status != a::SLIO_OK || b.terminal.reason != 0 {
                return recovery_fail(fd, c"lmac_wait".as_ptr(), if e != 0 { e } else { PROTO });
            }
            let mut event = a::slio_result::default();
            let mut rx = a::slio_result::default();
            e = rx_probe_result(fd, &mut b, &mut event);
            if e != size_of_val(&event) as i32
                || sle_io_retained_result_valid(&b, &event, e as u32) == 0
                || u16::from_le(event.result_kind) != a::SLIO_RESULT_EVENT as u16
                || event.status != 0
                || event.reason != 0
            {
                return recovery_fail(
                    fd,
                    c"lmac_event_result".as_ptr(),
                    if e < 0 { e } else { PROTO },
                );
            }
            e = sle_io_retained_dispose(
                fd,
                &mut b,
                a::SLIO_ACK_RESULT,
                result_ref(event.result_id),
            );
            if e != 0 {
                return recovery_fail(fd, c"lmac_event_ack".as_ptr(), e);
            }
            e = rx_probe_result(fd, &mut b, &mut rx);
            if !failed {
                sequence += 1;
            }
            let reason = if packet == 6 {
                a::SLIO_REASON_CRC_FAIL
            } else if fresh {
                0
            } else {
                a::SLIO_REASON_DUPLICATE
            };
            if e != size_of_val(&rx) as i32
                || sle_io_retained_result_valid(&b, &rx, e as u32) == 0
                || u16::from_le(rx.result_kind) != a::SLIO_RESULT_RX as u16
                || u32::from(u16::from_le(rx.status))
                    != if failed { a::SLIO_FAILED } else { a::SLIO_OK }
                || u32::from_le(rx.reason) != reason
                || u32::from_le(rx.valid_flags) != if failed { 0 } else { 0x220 }
                || rx.crc_state != if packet == 6 { 0x32 } else { 0x22 }
                || rx.mic_state != 0
                || rx.peer_ack != 0
                || rx.link_bits != BITS[packet]
                || u64::from_le(rx.link_state_seq) != if failed { 0 } else { u64::from(sequence) }
                || (rx.rx_frame_ref.id != 0) != fresh
            {
                return recovery_fail(fd, c"lmac_rx_facts".as_ptr(), if e < 0 { e } else { PROTO });
            }
            let rid = result_ref(rx.result_id);
            e = stable(fd, &mut b, a::SLIO_FETCH_RESULT, rid, &rx);
            if e != 0 {
                return recovery_fail(fd, c"lmac_repeat_result".as_ptr(), e);
            }
            mirror(
                b.context,
                false,
                false,
                false,
                !failed,
                u64::from_le(rx.link_state_seq),
                rx.link_bits,
                &mut mirrored,
                &mut tx_sn,
                &mut rx_nesn,
                &mut applied,
                &mut deliver,
            );
            if mirrored != i8::from(!failed)
                || applied != u64::from(sequence)
                || deliver != fresh
                || tx_sn
            {
                return recovery_fail(fd, c"lmac_generated_mirror".as_ptr(), PROTO);
            }
            delivered += u32::from(deliver);
            mirror(
                b.context,
                false,
                false,
                false,
                !failed,
                u64::from_le(rx.link_state_seq),
                rx.link_bits,
                &mut mirrored,
                &mut tx_sn,
                &mut rx_nesn,
                &mut applied,
                &mut deliver,
            );
            if mirrored != 0 || deliver || applied != u64::from(sequence) {
                return recovery_fail(fd, c"lmac_mirror_repeat".as_ptr(), PROTO);
            }
            if fresh {
                let mut frame = Frame::default();
                e = fetch(
                    fd,
                    &mut b,
                    a::SLIO_FETCH_OBJECT,
                    rx.rx_frame_ref,
                    &mut frame,
                );
                let mut expected = [0u8; 64];
                probe_payload(expected.as_mut_ptr());
                expected[0] ^= CONTENT[packet];
                if e != size_of_val(&frame) as i32
                    || sle_io_retained_frame_valid(&rx, &frame.frame, e as u32) == 0
                    || u32::from_le(frame.frame.data_bytes) != 64
                    || frame.payload != expected
                {
                    return recovery_fail(
                        fd,
                        c"lmac_payload".as_ptr(),
                        if e < 0 { e } else { PROTO },
                    );
                }
            }
            if packet == 7 {
                let mut stop = a::slio_stop::default();
                e = recovery_stop(fd, &mut b, &mut stop);
                if e != 0 {
                    return recovery_fail(fd, c"lmac_stop".as_ptr(), e);
                }
                e = stable(fd, &mut b, a::SLIO_FETCH_RESULT, rid, &rx);
                if e != 0 {
                    return recovery_fail(fd, c"lmac_stop_retains_result".as_ptr(), e);
                }
                e = sle_io_retained_dispose(fd, &mut b, a::SLIO_CONSUME_STOP, stop_ref(&stop));
                if e != 0 {
                    return recovery_fail(fd, c"lmac_stop_consume".as_ptr(), e);
                }
            }
            e = sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, rid);
            if e == 0 && fresh {
                e = sle_io_retained_dispose(fd, &mut b, a::SLIO_RELEASE_OBJECT, rx.rx_frame_ref);
            }
            if e != 0 {
                return recovery_fail(fd, c"lmac_dispose".as_ptr(), e);
            }
            b.event_pending = 0;
            os::printf(c"lmac_rx packet=%u new=%u failed=%u reason=%u bits=%u sequence=%u mirrored=%llu delivered=%u\n".as_ptr(),
                packet as u32, u32::from(fresh), u32::from(failed), reason, u32::from(BITS[packet]), sequence, applied, delivered);
            os::fflush(os::stdout);
        }
        if sequence != 6 || delivered != 4 {
            return recovery_fail(fd, c"lmac_end".as_ptr(), if e != 0 { e } else { PROTO });
        }
        e = sle_io_end(fd, &mut b);
        if e != 0 {
            return recovery_fail(fd, c"lmac_end".as_ptr(), e);
        }
        if os::ioctl(fd, a::IOC_PL_IO_STOP) != 0 {
            return recovery_fail(fd, c"lmac_source_stop".as_ptr(), -errno());
        }
        if os::close(fd) != 0 {
            return -errno();
        }
        os::printf(c"lmac_rx result=0 cases=8 committed=6 delivered=4 duplicate=2 rejected=2 stop=passed\n".as_ptr());
        0
    }
}
