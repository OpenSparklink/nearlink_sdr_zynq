// SPDX-License-Identifier: AGPL-3.0-only

//! Finite real-radio probe stimuli and shared source-clock helpers.
use crate::{
    pl_probe_recovery::{recovery_caps, recovery_fail},
    pl_radio::{cmd, mono_ns},
    pl_session::sle_io_caps_bound,
};
use core::{ffi::c_char, ptr};
use sle_crypto::{pl_abi as a, runtime_abi as os};

pub(super) const PROTO: i32 = -(a::EPROTO as i32);
pub(super) fn errno() -> i32 {
    unsafe { *os::__errno_location() }
}
pub(super) fn sleep_us(us: u32) {
    let t = os::timespec {
        tv_sec: (us / 1_000_000) as _,
        tv_nsec: ((us % 1_000_000) * 1000) as _,
    };
    unsafe {
        os::nanosleep(&t, ptr::null_mut());
    }
}
pub(super) unsafe fn open(path: *const c_char) -> i32 {
    unsafe { os::open(path, (os::O_RDWR | os::O_CLOEXEC | os::O_NOFOLLOW) as i32) }
}
// Read exactly one marker from the existing control connection. The marker,
// not a host sleep, releases an already prepared peer transmission.
pub(super) unsafe fn trigger(timeout: i32, marker: u8) -> (i32, bool) {
    unsafe {
        let mut p = os::pollfd {
            fd: 0,
            events: os::POLLIN as i16,
            revents: 0,
        };
        let ready = os::poll(&mut p, 1, timeout);
        let mut byte = 0u8;
        let ok = ready > 0
            && p.revents & os::POLLIN as i16 != 0
            && os::read(0, (&raw mut byte).cast(), 1) == 1
            && byte == marker;
        (ready, ok)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn probe_payload(p: *mut u8) {
    unsafe {
        for i in 0..64 {
            p.add(i).write((i * 29 + 64) as u8);
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn probe_start(fd: i32, epoch: *mut u64) -> i32 {
    unsafe {
        let mut caps = a::slio_caps::default();
        let mut discovery = a::sle_io_backend::default();
        let e = recovery_caps(fd, &mut discovery, &mut caps);
        if e != 0 || sle_io_caps_bound(&caps) != 0 {
            return if e != 0 { e } else { -(a::EBUSY as i32) };
        }
        *epoch = mono_ns();
        let mut start = a::pl_io_phy_start2 {
            epoch: *epoch,
            seed: 77,
            link: a::PL_IO_PHY_LINK_CONNECT,
            lid: 0x66a275,
            crc_init: 0x123456,
            ..Default::default()
        };
        if os::ioctl(fd, a::IOC_PL_IO_STOP) != 0 {
            return -errno();
        }
        cmd(fd, a::IOC_PL_IO_PHY_START2, &mut start)
    }
}

// One timed 255-byte PRBS9 transmission for the WS63 factory RX packet counter.
pub(super) unsafe fn factory_tx(path: *const c_char, pilot4: bool) -> i32 {
    use crate::pl_objects::{sle_io_context, sle_io_put_frame};
    use crate::pl_probe_cli::sle_pl_probe_info;
    use crate::pl_probe_rx::{prbs9_bytes, rx_probe_result};
    use crate::pl_receipts::{sle_io_retained_dispose, sle_io_retained_result_valid};
    use crate::pl_session::sle_io_end;
    use crate::pl_transport_event::{sle_io_event_submit, sle_io_event_wait};
    unsafe {
        let fd = open(path);
        if fd < 0 {
            return -errno();
        }
        let mut b = a::sle_io_backend {
            selected: 1,
            event_selected: 1,
            retained: 1,
            tx_lmac: 1,
            rx_lmac: 1,
            role: a::SLIO_ROLE_G,
            sample_scale: 4,
            ifs_samples: 500,
            phy_profile: if pilot4 {
                a::SLIO_PHY_FT2_FACTORY_TX_PILOT4
            } else {
                a::SLIO_PHY_FT2_FACTORY_TX
            },
            ..Default::default()
        };
        let mut start = a::pl_io_phy_start2 {
            epoch: mono_ns(),
            seed: 77,
            lid: 0x66a275,
            crc_init: 0x555555,
            link: a::PL_IO_PHY_LINK_CONNECT
                | a::PL_IO_PHY_ACTIVE
                | if pilot4 {
                    a::PL_IO_PHY_FT2_FACTORY_TX_PILOT4
                } else {
                    a::PL_IO_PHY_FT2_FACTORY_TX
                },
            ..Default::default()
        };
        let mut tx = a::pl_io_phy_tx_load {
            epoch: start.epoch,
            seed: start.seed,
            lid: start.lid,
            crc_init: start.crc_init,
            flags: a::PL_IO_PHY_TX_CONNECT,
            job: 1,
            length: 255,
            rawinfo: (255 << 9) | 1,
            ..Default::default()
        };
        for (byte, prbs) in tx.payload[..255].iter_mut().zip(prbs9_bytes()) {
            *byte = prbs;
        }
        let check = |e| if e == 0 { Ok(()) } else { Err(e) };
        let result = (|| {
            let mut tail = a::pl_io_phy_reply_status::default();
            let mut epoch = a::pl_io_epoch_info::default();
            check(cmd(fd, a::IOC_PL_IO_PHY_START2, &mut start))?;
            check(cmd(fd, a::IOC_PL_IO_PHY_REPLY_STATUS, &mut tail))?;
            check(cmd(fd, a::IOC_PL_IO_EPOCH_INFO, &mut epoch))?;
            check(sle_io_context(fd, &mut b, &tx))?;
            check(sle_io_put_frame(fd, &raw mut b, &tx, &raw mut b.previous))?;
            let mut time = a::slio_time::default();
            check(sle_pl_probe_info(
                fd,
                &mut time.h,
                size_of_val(&time) as u32,
                a::SLIO_TIME,
            ))?;
            if time.valid_flags & a::SLIO_TIME_SAMPLE == 0
                || epoch.valid == 0
                || epoch.epoch != start.epoch
            {
                return Err(PROTO);
            }
            let at = u64::from_le(time.now_sample) + 320000;
            let end = at + 40000;
            let event = a::slio_event {
                slot_origin_sample: (at - 4000).to_le(),
                tx_target_sample: at.to_le(),
                event_end_sample: end.to_le(),
                submit_by_sample: (at - 8000).to_le(),
                radio_ready_by_sample: time.now_sample,
                rx_seed: 77u16.to_le(),
                tx_seed: 77u16.to_le(),
                time_valid: 9u32.to_le(),
                schedule_gen: 1u64.to_le(),
                action: (a::SLIO_TX_ONLY as u16).to_le(),
                radio_mode: 1u16.to_le(),
                rx_limit: 1u16.to_le(),
                guard_samples: 2000u32.to_le(),
                ..Default::default()
            };
            let meta = a::slio_event_metadata {
                flags: a::SLIO_PS_RADIO_READY | a::SLIO_PS_CAL_VALID,
                calibration_gen: 1,
                calibration_start: epoch.base,
                calibration_end: end,
                epoch_base: epoch.base,
                tail_samples: tail.reserved,
                ..Default::default()
            };
            check(sle_io_event_submit(fd, &mut b, &event, &meta))?;
            check(sle_io_event_wait(fd, &mut b, 100))?;
            if b.terminal.status != a::SLIO_OK || b.terminal.reason != 0 {
                return Err(PROTO);
            }
            let mut r = a::slio_result::default();
            let n = rx_probe_result(fd, &mut b, &mut r);
            if n < 0 {
                return Err(n);
            }
            let required = a::SLIO_VALID_FIRST | a::SLIO_VALID_LAST;
            let first = u64::from_le(r.first_sample);
            let last = u64::from_le(r.last_sample);
            let expected = if pilot4 { 14913 } else { 12801 };
            if sle_io_retained_result_valid(&b, &r, n as u32) == 0
                || r.result_kind != a::SLIO_RESULT_EVENT as u16
                || r.status != 0
                || r.reason != 0
                || u32::from_le(r.valid_flags) & required != required
                || last.checked_sub(first) != Some(expected - 1)
            {
                return Err(PROTO);
            }
            os::printf(
                c"ft2_factory_tx bytes=255 pilot=%u first=%llu last=%llu samples=%llu\n".as_ptr(),
                if pilot4 { 4u32 } else { 16u32 },
                first,
                last,
                expected,
            );
            let receipt = a::slio_ref {
                id: r.result_id,
                kind: (a::SLIO_RESULT as u16).to_le(),
                ..Default::default()
            };
            check(sle_io_retained_dispose(
                fd,
                &mut b,
                a::SLIO_ACK_RESULT,
                receipt,
            ))?;
            b.event_pending = 0;
            check(sle_io_end(fd, &mut b))?;
            if os::ioctl(fd, a::IOC_PL_IO_STOP) != 0 {
                return Err(-errno());
            }
            Ok(())
        })();
        if let Err(e) = result {
            return recovery_fail(fd, c"ft2_factory_tx".as_ptr(), e);
        }
        if os::close(fd) == 0 { 0 } else { -errno() }
    }
}

pub(super) unsafe fn timed_fastlock(
    path: *const c_char,
    synchronized: bool,
    send_frame: bool,
    rolling: bool,
) -> i32 {
    use crate::pl_fastlock::{
        PinFastlock, pin_profile_home, pin_profiles_prepare, pin_profiles_restore,
        timed_event_fields, timed_recall, timed_recall_ack, timed_recall_batch, timed_recall_query,
        timed_recall_queue, timed_recall_wait,
    };
    use crate::pl_objects::{sle_io_context, sle_io_put_frame};
    use crate::pl_probe_cli::sle_pl_probe_info;
    use crate::pl_probe_recovery::recovery_stop;
    use crate::pl_probe_rx::rx_probe_result;
    use crate::pl_receipts::{
        sle_io_retained_dispose, sle_io_retained_fetch, sle_io_retained_frame_valid,
        sle_io_retained_result_valid,
    };
    use crate::pl_session::sle_io_end;
    use crate::pl_transport_event::{sle_io_event_submit, sle_io_event_wait};

    fn check(rc: i32) -> Result<(), i32> {
        if rc == 0 { Ok(()) } else { Err(rc) }
    }

    unsafe fn drain(fd: i32, b: &mut a::sle_io_backend, mut r: a::slio_result) -> Result<(), i32> {
        unsafe {
            for _ in 0..3 {
                if r.rx_frame_ref.id != 0 {
                    let mut frame = a::sle_pl_io_retained__bindgen_ty_1::default();
                    let n = sle_io_retained_fetch(
                        fd,
                        b,
                        a::SLIO_FETCH_OBJECT,
                        r.rx_frame_ref,
                        (&raw mut frame).cast(),
                        size_of_val(&frame) as u32,
                    );
                    if n < 0 {
                        return Err(n);
                    }
                    if sle_io_retained_frame_valid(&r, &frame.f, n as u32) == 0 {
                        return Err(PROTO);
                    }
                }
                check(sle_io_retained_dispose(
                    fd,
                    b,
                    a::SLIO_ACK_RESULT,
                    crate::pl_retained::query_result(r.result_id),
                ))?;
                if r.rx_frame_ref.id != 0 {
                    check(sle_io_retained_dispose(
                        fd,
                        b,
                        a::SLIO_RELEASE_OBJECT,
                        r.rx_frame_ref,
                    ))?;
                }
                let n = sle_io_retained_fetch(
                    fd,
                    b,
                    a::SLIO_FETCH_RESULT,
                    crate::pl_retained::query_result(0),
                    (&raw mut r).cast(),
                    size_of_val(&r) as u32,
                );
                if n == -(a::ENODATA as i32) {
                    b.event_pending = 0;
                    return Ok(());
                }
                if n < 0 {
                    return Err(n);
                }
                if sle_io_retained_result_valid(b, &r, n as u32) == 0 {
                    return Err(PROTO);
                }
            }
            Err(PROTO)
        }
    }

    unsafe {
        let fd = open(path);
        if fd < 0 {
            return -errno();
        }
        let mut b = a::sle_io_backend {
            selected: 1,
            event_selected: 1,
            retained: 1,
            rx_lmac: 1,
            tx_lmac: 1,
            role: a::SLIO_ROLE_G,
            sample_scale: 4,
            ifs_samples: 500,
            phy_profile: a::SLIO_PHY_FT1_1M_16M,
            ..Default::default()
        };
        let mut start = a::pl_io_phy_start2 {
            epoch: mono_ns(),
            seed: 77,
            lid: 0x66a275,
            crc_init: 0x555555,
            link: a::PL_IO_PHY_LINK_CONNECT | a::PL_IO_PHY_FT1_1M_16M,
            ..Default::default()
        };
        let mut epoch = a::pl_io_epoch_info::default();
        let mut tail = a::pl_io_phy_reply_status::default();
        let mut home = None;
        let mut stop_plan = None;
        let now = || {
            let mut t = a::slio_time::default();
            check(sle_pl_probe_info(
                fd,
                &mut t.h,
                size_of_val(&t) as u32,
                a::SLIO_TIME,
            ))?;
            if u32::from_le(t.valid_flags) & a::SLIO_TIME_SAMPLE == 0 {
                return Err(PROTO);
            }
            Ok(u64::from_le(t.now_sample))
        };
        let result = (|| {
            check(cmd(fd, a::IOC_PL_IO_PHY_START2, &mut start))?;
            check(cmd(fd, a::IOC_PL_IO_EPOCH_INFO, &mut epoch))?;
            check(cmd(fd, a::IOC_PL_IO_PHY_REPLY_STATUS, &mut tail))?;
            if epoch.valid == 0 || epoch.epoch != start.epoch {
                return Err(PROTO);
            }
            let mut tx = a::pl_io_phy_tx_load {
                epoch: start.epoch,
                lid: start.lid,
                seed: start.seed,
                crc_init: start.crc_init,
                flags: a::PL_IO_PHY_TX_CONNECT,
                job: 1,
                length: 12,
                rawinfo: (12 << 9) | 1,
                ..Default::default()
            };
            check(sle_io_context(fd, &mut b, &tx))?;
            const LEAD: u64 = 320_000;
            const SPACING: u64 = 180_000; // 90 ms / 8 at 16 MS/s.
            const CHANNELS: [u8; 12] = [24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35];
            const EVENTS: usize = CHANNELS.len() * 3;
            let rf_channel = |index: usize| CHANNELS[index % CHANNELS.len()];
            let mut pinned = if rolling {
                home = Some(pin_profile_home()?);
                let mut pinned = PinFastlock::new()?;
                pinned.calibrate(&CHANNELS)?;
                Some(pinned)
            } else {
                let late = now()?.saturating_sub(1);
                if timed_recall(fd, &mut b, 0, late, false).err() != Some(-(a::ETIME as i32)) {
                    return Err(PROTO);
                }
                let canceled = timed_recall(fd, &mut b, 1, now()? + LEAD, true)?;
                check(timed_recall_ack(fd, &b, canceled.command_id))?;
                let selected = timed_recall(fd, &mut b, 0, now()? + LEAD, false)?;
                check(timed_recall_ack(fd, &b, selected.command_id))?;
                home = Some(pin_profile_home()?);
                pin_profiles_prepare()?;
                None
            };
            if send_frame {
                tx.payload[..12].copy_from_slice(b"FASTLOCK-000");
                check(sle_io_put_frame(fd, &raw mut b, &tx, &raw mut b.previous))?;
            }
            let mut resident = [0; 8];
            if let Some(cache) = pinned.as_mut() {
                resident[0] = cache.install(fd, &b, 0, rf_channel(0), None)?;
                let selected = timed_recall(fd, &mut b, 0, now()? + LEAD, false)?;
                check(timed_recall_ack(fd, &b, selected.command_id))?;
                cache.enable(rf_channel(0))?;
                for (index, generation) in resident.iter_mut().enumerate().skip(1) {
                    *generation =
                        cache.install(fd, &b, index, rf_channel(index), Some(index - 1))?;
                }
                if cache.install(fd, &b, 0, rf_channel(8), None).err() != Some(-(a::EBUSY as i32)) {
                    return Err(PROTO);
                }
                os::printf(c"rolling_fastlock ready frequencies=2426..2437 step_samples=180000 fs=16000000 lid=66a275 crc=555555\n".as_ptr());
            } else {
                os::printf(
                    c"timed_fastlock ready frequencies=2426,2434 fs=16000000 lid=66a275 crc=555555\n"
                        .as_ptr(),
                );
            }
            os::fflush(ptr::null_mut());
            if synchronized && !trigger(5000, b'F').1 {
                return Err(-(a::ETIMEDOUT as i32));
            }
            let base = now()? + LEAD;
            let first_event = b.next_id + 1;
            let entry = |index: usize, slot_gen: u32| {
                let recall_at = base + index as u64 * SPACING;
                let ready_by = recall_at + u64::from(a::SLIO_FASTLOCK_SETTLE_SAMPLES);
                a::slio_radio_batch_entry {
                    event_id: (first_event + index as u64).to_le(),
                    recall_at: recall_at.to_le(),
                    ready_by: ready_by.to_le(),
                    event_end: (ready_by + 72_000).to_le(),
                    slot_gen: slot_gen.to_le(),
                    slot: (index % 8) as u8,
                    rf_channel: rf_channel(index),
                    reserved: 0,
                }
            };
            if rolling {
                let mut batch = core::array::from_fn::<_, 8, _>(|i| entry(i, resident[i]));
                batch[7].slot_gen = (resident[7] + 1).to_le();
                if timed_recall_batch(fd, &b, 1, 1, &batch).err() != Some(-(a::ESTALE as i32)) {
                    return Err(PROTO);
                }
                batch[7].slot_gen = resident[7].to_le();
                timed_recall_batch(fd, &b, 1, 1, &batch)?;
            }
            let single_slots = [0, 1, 0, 1, 0];
            let count = if rolling { EVENTS } else { single_slots.len() };
            for (index, single_slot) in single_slots
                .into_iter()
                .chain(core::iter::repeat(0))
                .take(count)
                .enumerate()
            {
                let (slot, hz, radio) = if rolling {
                    let at = base + index as u64 * SPACING;
                    let radio =
                        timed_recall_wait(fd, &b, first_event + index as u64, at, false, 100)?;
                    (
                        index as u32 % 8,
                        2_402_000_000 + u64::from(rf_channel(index)) * 1_000_000,
                        radio,
                    )
                } else {
                    let slot = single_slot;
                    let radio = timed_recall(fd, &mut b, slot, now()? + LEAD, false)?;
                    let hz = if slot == 0 {
                        a::SLIO_FASTLOCK_SLOT0_HZ
                    } else {
                        a::SLIO_FASTLOCK_SLOT1_HZ
                    };
                    (slot, u64::from(hz), radio)
                };
                if !send_frame {
                    check(timed_recall_ack(fd, &b, radio.command_id))?;
                    continue;
                }
                let target = radio.last_sample + 48_000;
                let end = target + 24_000;
                let mut event = a::slio_event {
                    slot_origin_sample: (target - 4_000).to_le(),
                    tx_target_sample: target.to_le(),
                    event_end_sample: end.to_le(),
                    submit_by_sample: (target - 8_000).to_le(),
                    rx_seed: 77u16.to_le(),
                    tx_seed: 77u16.to_le(),
                    time_valid: 9u32.to_le(),
                    schedule_gen: (if rolling { 1 } else { index as u64 + 1 }).to_le(),
                    action: (a::SLIO_TX_ONLY as u16).to_le(),
                    rx_limit: 1u16.to_le(),
                    guard_samples: 2_000u32.to_le(),
                    ..Default::default()
                };
                timed_event_fields(&mut event, &radio, hz);
                let meta = a::slio_event_metadata {
                    flags: a::SLIO_PS_CAL_VALID,
                    calibration_gen: 1,
                    calibration_start: epoch.base,
                    calibration_end: end,
                    epoch_base: epoch.base,
                    tail_samples: tail.reserved,
                    ..Default::default()
                };
                check(sle_io_event_submit(fd, &mut b, &event, &meta))?;
                check(sle_io_event_wait(fd, &mut b, 100))?;
                if b.terminal.status != a::SLIO_OK || b.terminal.reason != 0 {
                    return Err(PROTO);
                }
                let mut r = a::slio_result::default();
                let n = rx_probe_result(fd, &mut b, &mut r);
                if n < 0 {
                    return Err(n);
                }
                if sle_io_retained_result_valid(&b, &r, n as u32) == 0
                    || r.result_kind != a::SLIO_RESULT_EVENT as u16
                    || r.status != 0
                    || r.reason != 0
                    || u32::from_le(r.valid_flags) & a::SLIO_VALID_FIRST == 0
                {
                    return Err(PROTO);
                }
                os::printf(
                    c"timed_fastlock index=%u slot=%u mhz=%llu apply=%llu ready=%llu target=%llu first=%llu\n".as_ptr(),
                    index as u32, slot, hz / 1_000_000, radio.first_sample, radio.last_sample, target,
                    u64::from_le(r.first_sample),
                );
                drain(fd, &mut b, r)?;
                os::printf(
                    c"timed_fastlock event_retired index=%u\n".as_ptr(),
                    index as u32,
                );
                check(timed_recall_ack(fd, &b, radio.command_id))?;
                if let Some(cache) = pinned.as_mut() {
                    let next = index + 7;
                    if index > 0 && next < EVENTS {
                        let slot = next % 8;
                        let load_begin = now()?;
                        let generation =
                            cache.install(fd, &b, slot, rf_channel(next), Some((next - 1) % 8))?;
                        let loaded = now()?;
                        let request = entry(next, generation);
                        timed_recall_batch(fd, &b, next as u64 - 6, 1, &[request])?;
                        os::printf(
                            c"rolling_fastlock refill index=%u slot=%u gen=%u start=%llu loaded=%llu commit=%llu recall=%llu\n".as_ptr(),
                            next as u32, slot as u32, generation, load_begin, loaded,
                            now()?, u64::from_le(request.recall_at),
                        );
                    }
                }
            }
            if rolling {
                let cancel_index = EVENTS + 4;
                let mut request = entry(cancel_index, (EVENTS - 1) as u32 / 8 + 1);
                request.slot = ((EVENTS - 1) % 8) as u8;
                request.slot_gen = ((EVENTS - 1) as u32 / 8 + 1).to_le();
                request.rf_channel = rf_channel(EVENTS - 1);
                timed_recall_batch(fd, &b, EVENTS as u64, 1, &[request])?;
                stop_plan = Some(u64::from_le(request.event_id));
            } else {
                stop_plan = Some(timed_recall_queue(fd, &mut b, 1, now()? + LEAD)?.command_id);
            }
            Ok(())
        })();
        let cleanup = (|| {
            if b.session != 0 {
                let mut stopped = a::slio_stop::default();
                check(recovery_stop(fd, &mut b, &mut stopped))?;
                let mut verified = Ok(());
                if let Some(id) = stop_plan {
                    verified = timed_recall_query(fd).and_then(|q| {
                        if q.command_id != id || q.error != -(a::ECANCELED as i32) || q.started != 0
                        {
                            return Err(PROTO);
                        }
                        Ok(())
                    });
                }
                if let Some(hz) = home {
                    pin_profiles_restore(hz)?;
                }
                check(sle_io_retained_dispose(
                    fd,
                    &mut b,
                    a::SLIO_CONSUME_STOP,
                    a::slio_ref {
                        id: stopped.h.command_id,
                        generation: 1u32.to_le(),
                        kind: (a::SLIO_STOP as u16).to_le(),
                        ..Default::default()
                    },
                ))?;
                check(sle_io_end(fd, &mut b))?;
                verified?;
            }
            check(cmd(fd, a::IOC_PL_IO_STOP, ptr::null_mut::<u8>()))
        })();
        if let Err(e) = cleanup {
            os::fprintf(os::stderr, c"timed_fastlock cleanup=%d\n".as_ptr(), e);
        }
        if let Err(e) = result.and(cleanup) {
            return recovery_fail(fd, c"timed_fastlock".as_ptr(), e);
        }
        if os::close(fd) == 0 { 0 } else { -errno() }
    }
}
