// SPDX-License-Identifier: AGPL-3.0-only

//! PL radio configuration epoch, sample clock and diagnostic IQ transfers.
use core::{ffi::c_ulong, ptr};
use sle_crypto::{engine_abi as engine, pl_abi as a, runtime_abi as os};

pub(super) unsafe fn cmd<T>(fd: i32, request: c_ulong, arg: *mut T) -> i32 {
    if unsafe { os::ioctl(fd, request, arg) } != 0 {
        -unsafe { *os::__errno_location() }
    } else {
        0
    }
}

pub(super) fn next_calibration_marker(marker: &mut [u8; 16]) {
    for byte in &mut marker[11..] {
        *byte = byte.wrapping_add(1);
        if *byte != 0 {
            break;
        }
    }
}
pub(super) fn is_calibration_marker(
    btype: u8,
    ptype: u8,
    payload: &[u8],
    marker: &[u8; 16],
) -> bool {
    btype == 0 && ptype == 0 && payload == marker
}

pub(super) fn mono_ns() -> u64 {
    unsafe {
        let mut ts = os::timespec::default();
        if os::clock_gettime(os::CLOCK_MONOTONIC as _, &mut ts) != 0 {
            return 0;
        }
        ts.tv_sec as u64 * 1_000_000_000 + ts.tv_nsec as u64
    }
}

pub(super) fn open_node() -> i32 {
    unsafe {
        os::open(
            c"/dev/sle-pl_io-rx-record".as_ptr(),
            (os::O_RDWR | os::O_CLOEXEC | os::O_NONBLOCK) as i32,
        )
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_open(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe {
        ptr::write_bytes(r, 0, 1);
        let radio = &mut *r;
        radio.fd = -1;
        radio.rx_lo_fd = -1;
        radio.tx_lo_fd = -1;
        radio.recall_fd = -1;
        radio.tx_recall_fd = -1;
        radio.fd = open_node();
        let flags = (os::O_WRONLY | os::O_CLOEXEC) as i32;
        radio.rx_lo_fd = os::open(
            c"/sys/bus/iio/devices/iio:device0/out_altvoltage0_RX_LO_frequency".as_ptr(),
            flags,
        );
        radio.tx_lo_fd = os::open(
            c"/sys/bus/iio/devices/iio:device0/out_altvoltage1_TX_LO_frequency".as_ptr(),
            flags,
        );
        if radio.fd < 0 || radio.rx_lo_fd < 0 || radio.tx_lo_fd < 0 {
            let e = -*os::__errno_location();
            sle_radio_pl_io_close(r);
            return e;
        }
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_close(r: *mut a::sle_radio_pl_io) {
    unsafe {
        let r = &mut *r;
        for fd in [
            &mut r.tx_recall_fd,
            &mut r.recall_fd,
            &mut r.rx_lo_fd,
            &mut r.tx_lo_fd,
            &mut r.fd,
        ] {
            if *fd >= 0 {
                os::close(*fd);
            }
            *fd = -1;
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_event_tail(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe {
        let r = &mut *r;
        if r.event_tail_valid == 0 {
            let mut cap = a::pl_io_phy_reply_status::default();
            let e = cmd(r.fd, a::IOC_PL_IO_PHY_REPLY_STATUS, &mut cap);
            if e != 0 {
                return e;
            }
            if cap.version != a::PL_IO_PHY_REPLY_VERSION
                || cap.flags & a::PL_IO_PHY_REPLY_MASK_ABSOLUTE == 0
                || cap.flags & a::PL_IO_PHY_REPLY_TAIL_UNKNOWN != 0
                || cap.reserved > 4000
            {
                return -(a::EOPNOTSUPP as i32);
            }
            r.event_tail = cap.reserved;
            r.event_tail_valid = 1;
        }
        0
    }
}

pub(super) unsafe fn start(
    r: *mut a::sle_radio_pl_io,
    seed: u32,
    link: u32,
    lid: u32,
    crc: u32,
) -> i32 {
    unsafe {
        if (*r).tx_state == a::SLE_PL_IO_TX_PENDING as i32 {
            return -(a::EBUSY as i32);
        }
        let bw = if link & a::PL_IO_PHY_ACTIVE != 0 {
            (*r).connection_bw
        } else {
            0
        };
        let e = a::sle_radio_pl_io_stop(r);
        if e != 0 {
            return e;
        }
        let radio = &mut *r;

        let epoch = mono_ns();
        if epoch == 0 {
            return -(a::EIO as i32);
        }
        let mut start = a::pl_io_phy_start2 {
            epoch,
            seed,
            link: if link == 0 && radio.io_backend.sample_scale == 4 {
                a::PL_IO_PHY_ACCESS_16M
            } else {
                link
            },
            lid,
            crc_init: crc,
            ..Default::default()
        };
        let e = cmd(radio.fd, a::IOC_PL_IO_PHY_START2, &mut start);
        if e != 0 {
            return e;
        }
        let mut info = a::pl_io_epoch_info::default();
        let e = cmd(radio.fd, a::IOC_PL_IO_EPOCH_INFO, &mut info);
        if e != 0 {
            return e;
        }
        if info.valid == 0 || info.epoch != start.epoch {
            return -(a::EPROTO as i32);
        }
        radio.rate_cal_pending = u8::from(link & a::PL_IO_PHY_ACTIVE != 0);
        radio.io_backend.phy_profile =
            if link == a::PL_IO_PHY_FT1_1M_16M | a::PL_IO_PHY_LINK_CONNECT {
                a::SLIO_PHY_FT1_1M_16M
            } else if link & a::PL_IO_PHY_ACTIVE != 0 && radio.connection_format == 1 {
                let profile = if radio.ft2_pilot4 != 0 {
                    a::SLIO_PHY_FT2_2M_PILOT4
                } else {
                    a::SLIO_PHY_FT2_2M
                };
                (profile & !0xff) | (1 << bw)
            } else {
                1 << bw
            };
        radio.epoch = start.epoch;
        radio.base = info.base;
        radio.seed = seed;
        radio.running = 1;
        radio.link = link;
        radio.phy_seed = start.seed;
        radio.phy_link = start.link;
        radio.io_backend.tx_lmac = i32::from(
            radio.io_backend.lmac_requested != 0 && link & a::PL_IO_PHY_LINK_CONNECT != 0,
        );
        radio.io_backend.rx_lmac = radio.io_backend.tx_lmac;
        radio.lid = lid;
        radio.crc_init = crc;
        if link & a::PL_IO_PHY_ACTIVE != 0 {
            crate::pl_connection_rate::report(radio, bw);
        }
        radio.rp_job = 0;
        radio.retained.a1_open = 0;
        radio.retained.a1_close = 0;
        radio.retained.scan_open = 0;
        radio.retained.scan_close = 0;
        if radio.io_backend.retained != 0 {
            // Read the capability before BIND, when legacy REPLY_STATUS is legal.
            return sle_radio_pl_io_event_tail(r);
        }
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_start(r: *mut a::sle_radio_pl_io, seed: u32) -> i32 {
    unsafe { start(r, seed, 0, 0xff_ffff, 0x55_5555) }
}

pub(super) fn a2_mode(format: u8, bw: u8, pilot4: bool) -> Option<u32> {
    let mode = match bw {
        bw @ 0..=2 if format == 1 => {
            let rate = match bw {
                0 => a::PL_IO_PHY_FT2_RATE_1M,
                2 => a::PL_IO_PHY_FT2_RATE_4M,
                _ => 0,
            };
            a::PL_IO_PHY_ACTIVE
                | rate
                | if pilot4 {
                    a::PL_IO_PHY_FT2_PILOT4
                } else {
                    a::PL_IO_PHY_FT2_CONNECT
                }
        }
        0 => 0,
        1 => a::PL_IO_PHY_ACTIVE | a::PL_IO_PHY_RX_2M,
        2 => a::PL_IO_PHY_ACTIVE | a::PL_IO_PHY_RX_4M,
        _ => return None,
    };
    Some(mode)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_start_a2(
    r: *mut a::sle_radio_pl_io,
    seed: u32,
    lid: u32,
    crc: u32,
    crc32: i32,
) -> i32 {
    if lid >= 0xff_ffff || (crc32 == 0 && crc > 0xff_ffff) {
        return -(a::ERANGE as i32);
    }
    let radio = unsafe { &*r };
    let mode = if radio.fixed_16m != 0 {
        if crc32 != 0 || radio.io_backend.sample_scale != 4 || radio.io_backend.lmac_requested == 0
        {
            return -(a::EINVAL as i32);
        }
        match (radio.connection_format, radio.connection_bw) {
            (0, 0) => a::PL_IO_PHY_FT1_1M_16M,
            (1, 2) => a2_mode(1, 2, radio.ft2_pilot4 != 0).unwrap(),
            _ => return -(a::EINVAL as i32),
        }
    } else {
        let Some(mode) = a2_mode(
            radio.connection_format,
            radio.connection_bw,
            radio.ft2_pilot4 != 0,
        ) else {
            return -(a::EINVAL as i32);
        };
        mode
    };
    let link = mode
        | a::PL_IO_PHY_LINK_CONNECT
        | if crc32 != 0 {
            a::PL_IO_PHY_LINK_CRC32
        } else {
            0
        };
    unsafe { start(r, seed, link, lid, crc) }
}

pub(super) unsafe fn reconfig_capable(fd: i32) -> Result<u32, i32> {
    let mut health = a::pl_io_health::default();
    let rc = unsafe { cmd(fd, a::IOC_PL_IO_HEALTH, &mut health) };
    if rc != 0 {
        return Err(rc);
    }
    if health.mailbox & a::PL_IO_PHY_RECONFIG_CAPABLE == 0 {
        return Err(-(a::EOPNOTSUPP as i32));
    }
    Ok(health.mailbox)
}

fn retained_phy(link: u32) -> Option<(u32, u32, u8, u8, u8)> {
    let a2 = a::PL_IO_PHY_LINK_CONNECT;
    let active = a2 | a::PL_IO_PHY_ACTIVE;
    if link == active | a::PL_IO_PHY_ACCESS_16M {
        return Some((a::SLIO_PHY_FT1_1M_16M, 4, 0, 0, 0));
    }
    if link == a::PL_IO_PHY_ACCESS_16M {
        return Some((a::SLIO_EXPERIMENTAL_PHY_1M, 4, 0, 0, 0));
    }
    if link == 0 || link == a2 || link == a2 | a::PL_IO_PHY_LINK_CRC32 {
        return Some((a::SLIO_EXPERIMENTAL_PHY_1M, 1, 0, 0, 0));
    }
    if link & a::PL_IO_PHY_FT2_RX_NO_PILOT != 0
        && link & a::PL_IO_PHY_RX_MODE_MASK != a::PL_IO_PHY_FT2_CONNECT
    {
        return None;
    }
    match (link & !(a::PL_IO_PHY_FT2_RATE_MASK | a::PL_IO_PHY_FT2_RX_NO_PILOT)) ^ active {
        a::PL_IO_PHY_RX_2M if link == active | a::PL_IO_PHY_RX_2M => {
            Some((a::SLIO_EXPERIMENTAL_PHY_2M, 4, 0, 1, 0))
        }
        a::PL_IO_PHY_RX_4M if link == active | a::PL_IO_PHY_RX_4M => {
            Some((a::SLIO_EXPERIMENTAL_PHY_4M, 4, 0, 2, 0))
        }
        mode @ (a::PL_IO_PHY_FT2_CONNECT | a::PL_IO_PHY_FT2_PILOT4) => {
            let pilot4 = u8::from(mode == a::PL_IO_PHY_FT2_PILOT4);
            let profile = if pilot4 != 0 {
                a::SLIO_PHY_FT2_2M_PILOT4
            } else {
                a::SLIO_PHY_FT2_2M
            };
            let bw = match link & a::PL_IO_PHY_FT2_RATE_MASK {
                a::PL_IO_PHY_FT2_RATE_1M => 0,
                0 => 1,
                a::PL_IO_PHY_FT2_RATE_4M => 2,
                _ => return None,
            };
            Some(((profile & !0xff) | (1 << bw), 4, 1, bw, pilot4))
        }
        _ => None,
    }
}

pub(super) unsafe fn phy_instant_probe(fd: i32) -> i32 {
    let mut req = a::slio_phy_instant {
        size: size_of::<a::slio_phy_instant>() as u32,
        operation: a::SLIO_PHY_INSTANT_PROBE,
        ..Default::default()
    };
    let rc = unsafe { cmd(fd, a::IOC_SLE_IO_PHY_INSTANT, &mut req) };
    if rc == 0 && req.abi_version != a::SLIO_PHY_INSTANT_ABI {
        return -(a::EPROTO as i32);
    }
    rc
}

pub(super) fn instant_profile(format: u8, bw: u8, pilot4: bool) -> Option<(u32, u32)> {
    let mode = match (format, bw) {
        (0, 0) => a::PL_IO_PHY_FT1_1M_16M,
        (1, 2) => a2_mode(format, bw, pilot4)?,
        _ => return None,
    };
    let link = mode | a::PL_IO_PHY_LINK_CONNECT;
    Some((retained_phy(link)?.0, link))
}

pub(super) fn phy_instant_request(
    r: &a::sle_radio_pl_io,
    target_profile: u32,
    schedule_gen: u64,
    id: u64,
    apply: i64,
    start: i64,
) -> Option<a::slio_phy_instant> {
    let b = &r.io_backend;
    if r.fixed_16m == 0 || b.sample_scale != 4 || b.tx_lmac == 0 || b.security.id == 0 {
        return None;
    }
    Some(a::slio_phy_instant {
        size: size_of::<a::slio_phy_instant>() as u32,
        operation: a::SLIO_PHY_INSTANT_ARM,
        generation: u32::try_from(schedule_gen).ok()?,
        target_profile,
        session: b.session,
        epoch: b.epoch,
        connection: b.owner.connection,
        context: b.context,
        security: u64::from_le(b.security.id),
        id,
        schedule_gen,
        apply_sample: crate::pl_connection_rate::hardware(r, u64::try_from(apply).ok()?)?,
        event_start_sample: crate::pl_connection_rate::hardware(r, u64::try_from(start).ok()?)?,
        context_gen: 1,
        security_gen: u32::from_le(b.security.generation),
        ..Default::default()
    })
}

pub(super) unsafe fn phy_instant_read(
    fd: i32,
    mut request: a::slio_phy_instant,
    operation: u32,
) -> Result<a::slio_phy_instant, i32> {
    request.operation = operation;
    let rc = unsafe { cmd(fd, a::IOC_SLE_IO_PHY_INSTANT, &mut request) };
    if rc != 0 {
        return Err(rc);
    }
    if request.abi_version != a::SLIO_PHY_INSTANT_ABI {
        return Err(-(a::EPROTO as i32));
    }
    Ok(request)
}

pub(super) fn phy_instant_applied(r: &mut a::sle_radio_pl_io, link: u32) {
    let (profile, scale, format, bw, pilot4) = retained_phy(link).unwrap();
    debug_assert_eq!(scale, r.io_backend.sample_scale);
    r.io_backend.phy_profile = profile;
    r.connection_format = format;
    r.connection_bw = bw;
    r.ft2_pilot4 = pilot4;
    r.phy_link = link;
    r.link = link;
    r.rate_trace = Default::default();
    r.rate_cal_pending = 1;
}

pub(super) unsafe fn reconfig(
    fd: i32,
    b: &mut a::sle_io_backend,
    start: a::pl_io_phy_start2,
) -> Result<(u8, u8, u8), i32> {
    unsafe { configure_retained(fd, b, start, false) }
}

unsafe fn configure_retained(
    fd: i32,
    b: &mut a::sle_io_backend,
    mut start: a::pl_io_phy_start2,
    update_link: bool,
) -> Result<(u8, u8, u8), i32> {
    if b.retained == 0 || b.session == 0 || b.profile_gen == 0 {
        return Err(-(a::EINVAL as i32));
    }
    if b.event_pending != 0 {
        return Err(-(a::EBUSY as i32));
    }
    let (profile, scale, format, bw, pilot4) =
        retained_phy(start.link).ok_or(-(a::EINVAL as i32))?;
    unsafe { reconfig_capable(fd)? };
    start.epoch = b.epoch;
    // The driver fences schedule handoffs and preserves the existing binding.
    let rc = if update_link {
        let mut update = a::pl_io_link_phy_update {
            phy: start,
            session: b.session,
            connection: b.owner.connection,
            context: b.context,
            security: u64::from_le(b.security.id),
            context_gen: 1,
            security_gen: u32::from_le(b.security.generation),
        };
        unsafe { cmd(fd, a::IOC_PL_IO_LINK_PHY_UPDATE, &mut update) }
    } else {
        unsafe { cmd(fd, a::IOC_PL_IO_PHY_RECONFIG, &mut start) }
    };
    if rc != 0 {
        return Err(rc);
    }
    b.phy_profile = profile;
    b.sample_scale = scale;
    Ok((format, bw, pilot4))
}

pub(super) unsafe fn reconfigure_radio(
    radio: *mut a::sle_radio_pl_io,
    seed: u32,
    link: u32,
    lid: u32,
    crc_init: u32,
    update_link: bool,
) -> i32 {
    let r = unsafe { &mut *radio };
    if r.running == 0 {
        return -(a::EINVAL as i32);
    }
    if r.retained.queued != 0
        || matches!(
            r.tx_state as u32,
            a::SLE_PL_IO_TX_PENDING | a::SLE_PL_IO_TX_PREPARED
        )
    {
        return -(a::EBUSY as i32);
    }
    let start = a::pl_io_phy_start2 {
        seed,
        link,
        lid,
        crc_init,
        ..Default::default()
    };
    match unsafe { configure_retained(r.fd, &mut r.io_backend, start, update_link) } {
        Ok((format, bw, pilot4)) => {
            r.connection_format = format;
            r.connection_bw = bw;
            r.ft2_pilot4 = pilot4;
            r.phy_link = link;
            r.phy_seed = seed;
            r.seed = seed;
            r.link = if link == a::PL_IO_PHY_ACCESS_16M {
                0
            } else {
                link
            };
            r.lid = lid;
            r.crc_init = crc_init;
            r.retained.a1_open = 0;
            r.retained.a1_close = 0;
            r.retained.scan_open = 0;
            r.retained.scan_close = 0;
            0
        }
        Err(rc) => rc,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_now(r: *mut a::sle_radio_pl_io, sample: *mut i64) -> i32 {
    unsafe {
        let r = &mut *r;
        let mut observation = a::pl_io_observation::default();
        let e = cmd(r.fd, a::IOC_PL_IO_OBSERVE, &mut observation);
        if e != 0 {
            return e;
        }
        let now =
            crate::pl_connection_rate::logical(r, observation.prepack_pair_observations as i64);
        if r.control_first == 0 {
            r.control_first = observation.control_sequence;
            r.control_first_sample = now;
        }
        r.control_last_sample = now;
        r.control_last = observation.control_sequence;
        sample.write(now);
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_cal_refresh(cal: *mut a::radio_cal, tx: i64, rx: i64) -> i32 {
    let Some(cal) = (unsafe { cal.as_mut() }).filter(|c| c.valid != 0) else {
        return engine::radio_result_RADIO_NO_CAL as i32;
    };
    let limit = i64::from(a::RADIO_FS) / 5;
    if tx < 0 || rx < 0 || !(-limit..=limit).contains(&cal.offset) {
        return engine::radio_result_RADIO_RANGE as i32;
    }
    let tol = i64::from(a::RADIO_OFFSET_TOL);
    if !(cal.offset - tol..=cal.offset + tol).contains(&(rx - tx)) {
        return engine::radio_result_RADIO_OFFSET_JUMP as i32;
    }
    cal.last_sample = rx;
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phy_instant_native_epoch_preserves_the_two_distinct_deadlines() {
        extern crate std;
        let mut radio =
            unsafe { std::boxed::Box::<a::sle_radio_pl_io>::new_zeroed().assume_init() };
        radio.fixed_16m = 1;
        radio.logical_bias = -7;
        radio.io_backend.sample_scale = 4;
        radio.io_backend.tx_lmac = 1;
        radio.io_backend.security.id = 9u64.to_le();
        let (profile, mode) = instant_profile(1, 2, false).unwrap();
        assert_eq!(profile, 0x104);
        assert_ne!(mode & a::PL_IO_PHY_FT2_RATE_4M, 0);
        let req = phy_instant_request(&radio, profile, 8, 5, 0x4000_0010, 0x4000_0020).unwrap();
        assert_eq!(req.apply_sample, 0x1_0000_0024);
        assert_eq!(req.event_start_sample, 0x1_0000_0064);
        assert_eq!(
            (req.generation, req.schedule_gen, req.id, req.security),
            (8, 8, 5, 9)
        );
        radio.io_backend.sample_scale = 1;
        assert!(phy_instant_request(&radio, profile, 8, 5, 100, 200).is_none());
    }
}
