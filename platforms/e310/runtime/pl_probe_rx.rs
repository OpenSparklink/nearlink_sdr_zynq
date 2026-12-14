// SPDX-License-Identifier: AGPL-3.0-only

//! Source-clock RX windows and retained-result collection for finite probes.
use crate::{
    pl_probe_cli::sle_pl_probe_info,
    pl_probe_recovery::poll_events,
    pl_probe_stimulus::{PROTO, errno, sleep_us, trigger},
    pl_radio::mono_ns,
    pl_receipts::{sle_io_retained_fetch, sle_io_transfer},
    pl_transport_event::sle_io_event_submit,
};
use core::ffi::c_char;
use sle_crypto::{pl_abi as a, runtime_abi as os};

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rx_pool_status(
    fd: i32,
    b: *mut a::sle_io_backend,
    s: *mut a::slio_rx_status,
) -> i32 {
    unsafe {
        s.write(a::slio_rx_status::default());
        (*s).h.kind = (a::SLIO_RX_STATUS as u16).to_le();
        (*s).h.schema = (a::SLIO_SCHEMA as u16).to_le();
        (*s).h.bytes = (size_of::<a::slio_rx_status>() as u32).to_le();
        let e = sle_io_transfer(
            fd,
            a::IOC_SLE_IO_INFO,
            s.cast(),
            size_of::<a::slio_rx_status>() as u32,
            b,
        );
        if e != 0 {
            return e;
        }
        if u64::from_le((*s).h.session_id) != (*b).session
            || u64::from_le((*s).h.epoch) != (*b).epoch
            || u32::from_le((*s).h.profile_gen) != (*b).profile_gen
            || u32::from_le((*s).time_valid) & a::SLIO_TIME_SAMPLE == 0
            || u32::from_le((*s).capacity_drops) >= 65535
        {
            PROTO
        } else {
            0
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rx_crc_status(
    fd: i32,
    b: *mut a::sle_io_backend,
    stage: *const c_char,
) -> i32 {
    unsafe {
        let mut s = a::slio_rx_status::default();
        let e = rx_pool_status(fd, b, &mut s);
        if e != 0 {
            os::printf(c"rx_crc_status stage=%s error=%d\n".as_ptr(), stage, e);
            os::fflush(os::stdout);
            return e;
        }
        os::printf(c"rx_crc_status stage=%s event=%llu sample=%llu drops=%u results=%llu,%llu frames=%llu,%llu\n".as_ptr(),
            stage, (*b).event_id, u64::from_le(s.now_sample), u32::from_le(s.capacity_drops),
            u64::from_le(s.results[0].id), u64::from_le(s.results[1].id), u64::from_le(s.frames[0].id), u64::from_le(s.frames[1].id));
        os::fflush(os::stdout);
        0
    }
}

unsafe fn time(fd: i32, t: &mut a::slio_time) -> i32 {
    unsafe {
        *t = a::slio_time::default();
        if sle_pl_probe_info(fd, &mut t.h, size_of::<a::slio_time>() as u32, a::SLIO_TIME) != 0 {
            -errno()
        } else {
            0
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rx_probe_event(fd: i32, b: *mut a::sle_io_backend, pool: i32) -> i32 {
    unsafe {
        if pool == 3 {
            let e = rx_crc_status(fd, b, c"before".as_ptr());
            if e != 0 {
                return e;
            }
        }
        let mut t = a::slio_time::default();
        let e = time(fd, &mut t);
        if e != 0 {
            return e;
        }
        if u32::from_le(t.valid_flags) & a::SLIO_TIME_SAMPLE == 0 {
            return PROTO;
        }
        let open = u64::from_le(t.now_sample) + if pool == 1 { 4_000_000 } else { 40_000 };
        let event = a::slio_event {
            slot_origin_sample: open.to_le(),
            rx_open_sample: open.to_le(),
            rx_close_sample: (open + 8_000_000).to_le(),
            event_end_sample: (open + 8_000_400).to_le(),
            submit_by_sample: (open - 2000).to_le(),
            rx_seed: 77u16.to_le(),
            time_valid: 2u32.to_le(),
            schedule_gen: 1u64.to_le(),
            action: (a::SLIO_RX_ONLY as u16).to_le(),
            rx_limit: 1u16.to_le(),
            guard_samples: 2000u32.to_le(),
            ..Default::default()
        };
        let e = sle_io_event_submit(fd, b, &event, &a::slio_event_metadata::default());
        if e == 0 {
            os::printf(
                c"rx_ready event=%llu open=%llu close=%llu\n".as_ptr(),
                (*b).event_id,
                open,
                open + 8_000_000,
            );
            os::fflush(os::stdout);
        }
        if e == 0 && pool == 3 {
            // Bracket the peer's digital TX in this RX clock, not two host clocks.
            let deadline = mono_ns() + 100_000_000;
            let mut now;
            loop {
                let e = time(fd, &mut t);
                if e != 0 {
                    return e;
                }
                if u32::from_le(t.valid_flags) & a::SLIO_TIME_SAMPLE == 0 {
                    return PROTO;
                }
                now = u64::from_le(t.now_sample);
                if now >= open {
                    break;
                }
                sleep_us(250);
                if mono_ns() >= deadline {
                    break;
                }
            }
            if now < open || now >= open + 8_000_000 {
                return -(a::ETIMEDOUT as i32);
            }
            os::printf(
                c"rx_active event=%llu sample=%llu close=%llu\n".as_ptr(),
                (*b).event_id,
                now,
                open + 8_000_000,
            );
            os::fflush(os::stdout);
            let (ready, ok) = trigger(2000, b'D');
            if !ok {
                return if ready < 0 {
                    -errno()
                } else {
                    -(a::ETIMEDOUT as i32)
                };
            }
            let e = time(fd, &mut t);
            if e != 0 {
                return e;
            }
            let after = u64::from_le(t.now_sample);
            os::printf(
                c"rx_tx_bracket event=%llu before=%llu after=%llu close=%llu\n".as_ptr(),
                (*b).event_id,
                now,
                after,
                open + 8_000_000,
            );
            os::fflush(os::stdout);
            if u32::from_le(t.valid_flags) & a::SLIO_TIME_SAMPLE == 0
                || after < now
                || after >= open + 8_000_000
            {
                return -(a::ETIMEDOUT as i32);
            }
        }
        e
    }
}

// Executor completion and RESULT publication are distinct. Collect with one
// fixed deadline; never resubmit the command while waiting for publication.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rx_probe_result(
    fd: i32,
    b: *mut a::sle_io_backend,
    result: *mut a::slio_result,
) -> i32 {
    unsafe {
        let deadline = mono_ns() + 100_000_000;
        let mut pending = 0u32;
        loop {
            let target = a::slio_ref {
                kind: (a::SLIO_RESULT as u16).to_le(),
                ..Default::default()
            };
            let e = sle_io_retained_fetch(
                fd,
                b,
                a::SLIO_FETCH_RESULT,
                target,
                result.cast(),
                size_of::<a::slio_result>() as u32,
            );
            if e != -(a::EAGAIN as i32) && e != -(a::ENODATA as i32) {
                os::printf(c"rx_collect result=%d pending=%u\n".as_ptr(), e, pending);
                return e;
            }
            pending += 1;
            if mono_ns() >= deadline {
                os::printf(
                    c"rx_collect timeout last=%d pending=%u\n".as_ptr(),
                    e,
                    pending,
                );
                return -(a::ETIMEDOUT as i32);
            }
            let events = poll_events(fd, 1);
            if events < 0 {
                return events;
            }
            if events & (os::POLLERR | os::POLLHUP | os::POLLNVAL) as i32 != 0
                && events & os::POLLIN as i32 == 0
            {
                return -(a::ESHUTDOWN as i32);
            }
            if events & os::POLLIN as i32 != 0 {
                sleep_us(250);
            }
        }
    }
}

pub(super) fn prbs9_bytes() -> impl Iterator<Item = u8> {
    let mut state = 0x1ffu16;
    core::iter::from_fn(move || {
        let mut expected = 0u8;
        for bit in 0..8 {
            expected |= (state as u8 & 1) << bit;
            state = (state >> 1) | (((state ^ (state >> 4)) & 1) << 8);
        }
        Some(expected)
    })
}

pub(super) unsafe fn passive_rx(path: *const c_char, mode: u32) -> i32 {
    use crate::pl_radio::cmd;
    unsafe {
        let Some((lo, channel)) = crate::pl_io_profile::fast_rx_radio() else {
            return -(a::EINVAL as i32);
        };
        let fd = crate::pl_probe_stimulus::open(path);
        if fd < 0 {
            return -errno();
        }
        let factory = mode & a::PL_IO_PHY_RX_FACTORY != 0;
        let rate = if mode & 0x300 == a::PL_IO_PHY_RX_2M {
            2_000_000u32
        } else {
            4_000_000u32
        };
        let label = c"gfsk";
        let mut start = a::pl_io_phy_start2 {
            epoch: mono_ns(),
            seed: if factory { 0 } else { channel },
            link: mode
                | if factory {
                    a::PL_IO_PHY_LINK_CONNECT
                } else {
                    0
                },
            lid: if factory { 0 } else { 0xffffff },
            crc_init: 0x555555,
            ..Default::default()
        };
        let mut health = a::pl_io_health::default();
        let mut rc = cmd(fd, a::IOC_PL_IO_HEALTH, &mut health);
        if rc == 0 && health.mailbox & a::PL_IO_PHY_RX_CAPABLE == 0 {
            rc = -(a::EOPNOTSUPP as i32);
        }
        if rc == 0
            && (health.mailbox & a::PL_IO_PHY_RX_PERMITTED == 0
                || health.source_state >> a::PL_IO_PHY_RX_STATE_SHIFT & 7 != 0)
        {
            rc = -(a::EBUSY as i32);
        }
        if rc == 0 && os::ioctl(fd, a::IOC_PL_IO_STOP) != 0 {
            rc = -errno();
        }
        if rc == 0 {
            rc = cmd(fd, a::IOC_PL_IO_PHY_START2, &mut start);
        }
        let started = rc == 0;
        if started {
            rc = cmd(fd, a::IOC_PL_IO_HEALTH, &mut health);
            if rc == 0 && health.source_state >> a::PL_IO_PHY_RX_STATE_SHIFT & 7 != mode >> 8 {
                rc = PROTO;
            }
        }
        let mut frames = 0;
        let mut previous = None;
        let mut f = a::pl_io_phy_frame2::default();
        if rc == 0 {
            os::printf(c"rx_ready rate_sym_s=%u fs_hz=16000000 lo_hz=%llu seed=%u epoch=%llu mode_readback=%u\n".as_ptr(),
                rate,
                lo, start.seed, start.epoch, health.source_state >> a::PL_IO_PHY_RX_STATE_SHIFT & 7);
            os::fflush(os::stdout);
        }
        let deadline = mono_ns() + 5_000_000_000;
        while rc == 0 && frames < 2 && mono_ns() < deadline {
            rc = cmd(fd, a::IOC_PL_IO_PHY_POLL, &mut f);
            if rc != 0 {
                break;
            }
            if f.cfg_rejected != 0 {
                rc = PROTO;
                break;
            }
            if f.flags == 0 {
                sleep_us(500);
                continue;
            }
            let Some(bytes) = f.payload.get(..f.length as usize) else {
                rc = PROTO;
                break;
            };
            if f.epoch != start.epoch
                || previous.is_some_and(|tag| f.sync_sample <= tag)
                || (factory
                    && (!matches!(f.length, 37 | 255)
                        || f.rawinfo != f.length << 9
                        || !bytes.iter().copied().eq(prbs9_bytes().take(bytes.len()))))
            {
                rc = PROTO;
                break;
            }
            previous = Some(f.sync_sample);
            frames += 1;
            os::printf(c"gfsk_frame=%u header=%05x length=%u crc_flags=%02x sync_sample=%llu snapshot_sample=%llu segment=%llu payload=".as_ptr(),
                       frames, f.rawinfo, f.length, f.flags, f.sync_sample, f.snapshot_sample, f.segment);
            for &byte in bytes {
                os::printf(c"%02x".as_ptr(), u32::from(byte));
            }
            os::printf(c"\n".as_ptr());
            os::fflush(os::stdout);
        }
        if rc == 0 && frames != 2 {
            rc = -(a::ETIMEDOUT as i32);
        }
        if started {
            os::printf(c"%s_result frames=%u result=%d crc12_fail=%u crc24_fail=%u overflow=%u gaps=%u unsupported=%u duplicates=%u\n".as_ptr(),
                    label.as_ptr(), frames, rc, f.crc12_fail, f.crc24_fail, f.overflow, f.gap, f.unsupported, f.duplicates);
            let mut stop = if os::ioctl(fd, a::IOC_PL_IO_STOP) == 0 {
                0
            } else {
                -errno()
            };
            if stop == 0 {
                stop = cmd(fd, a::IOC_PL_IO_HEALTH, &mut health);
            }
            // STOP/FLUSH cancel the pinned parser bank and invalidate the epoch.
            if stop == 0
                && (health.source_state & 0x83 != 0
                    || health.source_state >> a::PL_IO_PHY_RX_STATE_SHIFT & 7 != 0)
            {
                stop = PROTO;
            }
            os::printf(
                c"%s_stop result=%d source_state=%08x\n".as_ptr(),
                label.as_ptr(),
                stop,
                health.source_state,
            );
            if stop != 0 {
                rc = stop;
            }
        }
        os::close(fd);
        rc
    }
}
