// SPDX-License-Identifier: AGPL-3.0-only

//! Map a retained connection's ADC counter to the scheduler's continuous 4 MHz timeline.
use core::ffi::CStr;
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::{iio, pl_radio::cmd};

// The node bindings have distinct app and event layouts but share these clock fields.
macro_rules! observe_peer {
    ($p:ident, $nominal:ident, $anchor:ident, $half:expr) => {{
        let c = &raw mut (*$p).peer_clock;
        let applied = (*c).offset;
        let limited = (*c).slew_limited;
        if sle_crypto::engine_abi::sle_peer_clock_observe(
            c.cast(),
            $nominal,
            $anchor,
            $half,
            (*$p).peer_bound,
            8,
            (*$p).peer_tracking,
        ) == 0
        {
            let n = (*$p).active;
            if !n.is_null() {
                (*n).peer_error = $anchor - $nominal - applied;
                (*n).peer_error_valid = 1;
                (*n).peer_offset_next = (*c).offset;
                (*n).peer_slew_limited = i32::from((*c).slew_limited != limited);
            }
            true
        } else {
            false
        }
    }};
}
pub(super) use observe_peer;

macro_rules! refresh_cal {
    ($p:ident, $radio:expr, $tx:ident, $rx:ident, $reason:expr) => {{
        let error = $rx - $tx - (*$p).cal.offset;
        if (*$p).cal_refreshes == 0 && (*$p).cal_drifts == 0 {
            (*$p).cal_self_min = error;
            (*$p).cal_self_max = error;
        }
        (*$p).cal_self_min = (*$p).cal_self_min.min(error);
        (*$p).cal_self_max = (*$p).cal_self_max.max(error);
        if $crate::pl_connection_rate::calibrate(
            &mut *($radio).cast(),
            &mut *(&raw mut (*$p).cal).cast(),
            $tx,
            $rx,
        ) != sle_crypto::engine_abi::radio_result_RADIO_OK as i32
        {
            (*$p).cal_drifts += 1;
            $reason = c"calibration_drift".as_ptr();
            -1
        } else {
            (*$p).cal_refreshes += 1;
            (*$p).cal_refresh_last = $rx;
            0
        }
    }};
}
pub(super) use refresh_cal;

pub(super) fn logical(r: &a::sle_radio_pl_io, hw: i64) -> i64 {
    hw.div_euclid(i64::from(r.io_backend.sample_scale.max(1))) - r.logical_bias
}

pub(super) fn hardware(r: &a::sle_radio_pl_io, ll: u64) -> Option<u64> {
    ll.checked_add_signed(r.logical_bias)?
        .checked_mul(u64::from(r.io_backend.sample_scale.max(1)))
}

pub(super) fn relative(r: &a::sle_radio_pl_io, ll: i64) -> Option<u64> {
    hardware(r, u64::try_from(ll).ok()?)?.checked_sub(r.base)
}

pub(super) fn wave_sync(bw: u8, frame_type: u8) -> i64 {
    // FT2 timestamps the first sync symbol center. The causal RRC delays it by
    // ten symbols in addition to the 10 us preamble.
    if frame_type == 1 {
        return 40 + (40 >> bw);
    }
    // Two ramp symbols, followed by the 10 us preamble, expressed in scheduler ticks.
    40 + (8 >> bw)
}

pub(super) fn ft2_dac_samples(wire_octets: u32, bandwidth: u8, pilot4: bool) -> i64 {
    (sle_controller::admission::ft2_symbols(wire_octets, bandwidth, pilot4) + 19)
        * (16 >> bandwidth)
        + 1
}

pub(super) fn event(
    r: &a::sle_radio_pl_io,
    ev: &mut a::slio_event,
    m: &mut a::slio_event_metadata,
) -> Option<()> {
    for time in [
        &mut ev.slot_origin_sample,
        &mut ev.rx_open_sample,
        &mut ev.rx_close_sample,
        &mut ev.tx_target_sample,
        &mut ev.event_end_sample,
        &mut ev.submit_by_sample,
        &mut ev.hop_start_sample,
        &mut ev.radio_ready_by_sample,
        &mut ev.expected_rx_sample,
    ] {
        if *time != 0 {
            *time = hardware(r, u64::from_le(*time))?.to_le();
        }
    }
    let scale = r.io_backend.sample_scale.max(1);
    ev.guard_samples = (u32::from_le(ev.guard_samples).checked_mul(scale)?).to_le();
    m.tail_samples = m.tail_samples.checked_mul(scale)?;
    if r.io_backend.phy_profile >> 8 != 0
        && u32::from(u16::from_le(ev.action)) == a::SLIO_RX_THEN_REPLY
        && r.io_backend.slot_samples == 0
    {
        // The legacy FT2 reply uses the last symbol center and the raw 125 us IFS.
        m.pre = (4 * wave_sync(r.connection_bw, 1)) as u32;
        m.comp = 0;
    } else {
        // TODO(HIL): measure FT2 reply alignment against the 125 us air-time grid.
        m.pre = m.pre.checked_mul(scale)?;
        m.comp = m.comp.checked_mul(scale as i32)?;
    }
    m.calibration_start = hardware(r, m.calibration_start)?;
    m.calibration_end = hardware(r, m.calibration_end)?;
    Some(())
}

const FS: &CStr = c"/sys/bus/iio/devices/iio:device0/in_voltage_sampling_frequency";
const TX_FS: &CStr = c"/sys/bus/iio/devices/iio:device0/out_voltage_sampling_frequency";
const RX_BW: &CStr = c"/sys/bus/iio/devices/iio:device0/in_voltage_rf_bandwidth";
const TX_BW: &CStr = c"/sys/bus/iio/devices/iio:device0/out_voltage_rf_bandwidth";

unsafe fn read(path: &CStr) -> Option<[core::ffi::c_char; 96]> {
    unsafe {
        let mut value = [0; 96];
        (iio::sle_iio_read(path.as_ptr(), value.as_mut_ptr(), value.len()) == 0).then_some(value)
    }
}
pub(super) unsafe fn capable(fd: i32, ft2: bool, bandwidth: i32, fixed_16m: bool) -> i32 {
    unsafe {
        let mut health = a::pl_io_health::default();
        let rc = cmd(fd, a::IOC_PL_IO_HEALTH, &mut health);
        if rc != 0 {
            return rc;
        }
        let required = a::PL_IO_PHY_ACTIVE_CAPABLE
            | a::PL_IO_PHY_ACCESS_16M_CAPABLE
            | if fixed_16m {
                a::PL_IO_PHY_RX_CAPABLE | a::PL_IO_PHY_FT1_1M_16M_CAPABLE
            } else {
                0
            }
            | if ft2 {
                a::PL_IO_PHY_FT2_ACTIVE_CAPABLE
                    | if bandwidth != 1 {
                        a::PL_IO_PHY_FT2_MULTIRATE_CAPABLE
                    } else {
                        0
                    }
            } else {
                0
            };
        if health.mailbox & required != required {
            return -(a::EOPNOTSUPP as i32);
        }
        0
    }
}

// RX/TX share the AD9361 sampling clock. Each modified sysfs attribute is covered by node restore.
pub(super) unsafe fn prepare(r: &mut a::sle_radio_pl_io) -> Result<(), i32> {
    unsafe {
        let stop = crate::pl_event::sle_radio_pl_io_stop(r);
        if stop != 0 {
            return Err(stop);
        }
        let io = -(a::EIO as i32);
        for path in [FS, TX_FS] {
            if !read(path).is_some_and(|v| CStr::from_ptr(v.as_ptr()) == c"4000000") {
                return Err(io);
            }
        }
        r.access_rx_bw = read(RX_BW).ok_or(io)?;
        r.access_tx_bw = read(TX_BW).ok_or(io)?;
        let rebase = r.io_backend.tx_lmac != 0;
        let before = if rebase { Some(sample_clock(r)?) } else { None };
        if iio::sle_iio_set(FS.as_ptr(), c"16000000".as_ptr()) != 0 {
            return Err(io);
        }
        if !read(FS).is_some_and(|v| CStr::from_ptr(v.as_ptr()) == c"16000000") {
            return Err(io);
        }
        // Reuse bandwidths configured before the connection to avoid retuning both filters here.
        for (path, value) in [(RX_BW, c"10000000"), (TX_BW, c"10000000")] {
            if !read(path).is_some_and(|v| CStr::from_ptr(v.as_ptr()) == value)
                && (iio::sle_iio_set(path.as_ptr(), value.as_ptr()) != 0
                    || !read(path).is_some_and(|v| CStr::from_ptr(v.as_ptr()) == value))
            {
                return Err(io);
            }
        }
        if !read(TX_FS).is_some_and(|v| CStr::from_ptr(v.as_ptr()) == c"16000000") {
            return Err(io);
        }
        r.io_backend.sample_scale = 4;
        if r.fixed_16m != 0 {
            os::printf(c"access_phy symbol_rate=1000000 sample_rate=16000000 rx_bandwidth=10000000 tx_bandwidth=10000000\n".as_ptr());
            os::fflush(os::stdout);
        }
        if let Some((old_sample, start_ns)) = before {
            let (new_sample, end_ns) = sample_clock(r)?;
            let elapsed_ticks = (end_ns - start_ns) / 250;
            r.logical_bias += new_sample - (old_sample + elapsed_ticks);
        }
        Ok(())
    }
}

unsafe fn sample_clock(r: &mut a::sle_radio_pl_io) -> Result<(i64, i64), i32> {
    unsafe {
        let before = iio::sle_iio_now_ns();
        let mut sample = 0;
        let status = crate::pl_radio::sle_radio_pl_io_now(r, &mut sample);
        let after = iio::sle_iio_now_ns();
        if status != 0 {
            return Err(status);
        }
        Ok((sample, before + (after - before) / 2))
    }
}

/// The first CRC-valid echo matching the actual transmitted A2 establishes the
/// new analogue path delay. The ordinary refresh retains its measured drift bound.
pub(super) unsafe fn calibrate(
    r: &mut a::sle_radio_pl_io,
    cal: &mut a::radio_cal,
    tx: i64,
    rx: i64,
) -> i32 {
    unsafe {
        if r.rate_cal_pending != 0 {
            let offset = rx - tx;
            if !(0..=512).contains(&offset) {
                return -(a::ERANGE as i32);
            }
            cal.offset = offset;
            r.rate_cal_pending = 0;
            os::printf(
                c"connection_phy_cal symbol_rate=%u lid=%06x offset_4mhz_ticks=%lld\n".as_ptr(),
                1_000_000u32 << r.connection_bw,
                r.lid,
                offset,
            );
        }
        crate::pl_radio::radio_cal_refresh(cal, tx, rx)
    }
}

pub(super) unsafe fn restored(r: &a::sle_radio_pl_io) -> bool {
    unsafe {
        if r.access_tx_bw[0] == 0 {
            return true;
        }
        [
            (FS, c"4000000"),
            (TX_FS, c"4000000"),
            (RX_BW, CStr::from_ptr(r.access_rx_bw.as_ptr())),
            (TX_BW, CStr::from_ptr(r.access_tx_bw.as_ptr())),
        ]
        .into_iter()
        .all(|(path, expected)| read(path).is_some_and(|v| CStr::from_ptr(v.as_ptr()) == expected))
    }
}

pub(super) unsafe fn report(r: &a::sle_radio_pl_io, bw: u8) {
    unsafe {
        os::printf(c"connection_phy frame_type=%u symbol_rate=%u sample_rate=%u lid=%06x epoch=%llu adc_origin=%lld scheduler_origin=%lld\n".as_ptr(),
            u32::from(r.connection_format) + 1, 1_000_000u32 << bw, 4_000_000 * r.io_backend.sample_scale.max(1), r.lid, r.epoch, r.base as i64, logical(r, r.base as i64));
        os::fflush(os::stdout);
    }
}

pub(super) fn capture_trace(r: &mut a::sle_radio_pl_io) {
    let trace = &mut r.rate_trace;
    let words = &r.retained.words;
    let event = &words.event;
    if trace.event_id == 0
        && trace.rx_close > trace.rx_open
        && event.present != 0
        && event.event_id == trace.submitted_event
        && event.producer == 0
        && u32::from(event.status) == a::SLIO_OK
        && event.valid & a::SLIO_VALID_FIRST != 0
    {
        trace.event_id = event.event_id;
        trace.event_valid = event.valid;
        trace.dac = event.s[2];
        trace.last_dac = event.s[3];
    }
    if trace.sync_event == 0
        && let Some(rx) = words.rx.iter().find(|w| {
            w.present != 0
                && w.producer == 0
                && u32::from(w.status) == a::SLIO_OK
                && w.valid & a::SLIO_VALID_BODY_ANCHOR != 0
                && u32::from(w.map) == a::SLE_PL_IO_RETAINED_MAP_PEER
        })
    {
        trace.sync_event = rx.event_id;
        trace.sync_valid = rx.valid;
        trace.header_anchor = rx.s[0];
        trace.body_anchor = rx.s[1];
    }
}

pub(super) unsafe fn report_trace(r: &a::sle_radio_pl_io) {
    let t = &r.rate_trace;
    let role = match r.io_backend.role {
        a::SLIO_ROLE_G => c"G",
        a::SLIO_ROLE_T => c"T",
        _ => return,
    };
    let rate = 1_000_000u32 << r.connection_bw;
    let fs = 4_000_000 * r.io_backend.sample_scale.max(1);
    unsafe {
        if t.event_id != 0 {
            os::printf(c"connection_phy_raw_window role=%s symbol_rate=%u sample_rate=%u epoch=%llu event=%llu rx_open=%llu rx_close=%llu tx_target=%llu first_dac=%llu valid=%u\n".as_ptr(),
                       role.as_ptr(), rate, fs, r.epoch, t.event_id, t.rx_open, t.rx_close, t.tx_target, t.dac, t.event_valid);
        }
        if r.connection_format == 1 && t.event_valid & a::SLIO_VALID_LAST != 0 {
            os::printf(
                c"ft2_dac event=%llu first_sample=%llu last_sample=%llu samples_16mhz=%llu\n"
                    .as_ptr(),
                t.event_id,
                t.dac,
                t.last_dac,
                t.last_dac - t.dac + 1,
            );
        }
        if t.sync_event != 0 {
            os::printf(c"raw_result role=%s symbol_rate=%u sample_rate=%u epoch=%llu event=%llu header_anchor=%llu body_anchor=%llu valid=%u\n".as_ptr(),
                       role.as_ptr(), rate, fs, r.epoch, t.sync_event, t.header_anchor, t.body_anchor, t.sync_valid);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ft2_raw_sample_geometry() {
        assert_eq!(wave_sync(1, 1), 60);
        assert_eq!(
            [
                ft2_dac_samples(0, 1, false),
                ft2_dac_samples(13, 1, false),
                ft2_dac_samples(255, 1, false)
            ],
            [833, 1649, 12801]
        );
        extern crate std;
        let mut radio =
            unsafe { std::boxed::Box::<a::sle_radio_pl_io>::new_zeroed().assume_init() };
        radio.io_backend.sample_scale = 4;
        radio.io_backend.phy_profile = a::SLIO_PHY_FT2_2M;
        radio.connection_bw = 1;
        let mut ev = a::slio_event {
            action: (a::SLIO_RX_THEN_REPLY as u16).to_le(),
            ..Default::default()
        };
        let mut meta = a::slio_event_metadata {
            pre: 40,
            comp: -8,
            ..Default::default()
        };
        event(&radio, &mut ev, &mut meta).unwrap();
        assert_eq!((meta.pre, meta.comp), (240, 0));

        let tx = a::pl_io_phy_tx_load::default();
        radio.io_backend.event_selected = 1;
        radio.io_backend.ifs_samples = 500;
        let legacy = crate::pl_objects::context_object(&mut radio.io_backend, &tx, 1, 1);
        assert_eq!(legacy.slot_samples, 0);
        assert_eq!(u32::from_le(legacy.ifs_samples), 2000);

        radio.io_backend.slot_samples = 500;
        let context = crate::pl_objects::context_object(&mut radio.io_backend, &tx, 1, 1);
        assert_eq!(u32::from_le(context.slot_samples), 2000);
        assert_eq!(u32::from_le(context.ifs_samples), 2000);
        for bw in 0..=2 {
            radio.connection_bw = bw;
            let offset = 9;
            let pre = 40;
            let mut meta = a::slio_event_metadata {
                pre,
                comp: (i64::from(pre) - wave_sync(bw, 1) - offset) as i32,
                ..Default::default()
            };
            event(&radio, &mut ev, &mut meta).unwrap();
            assert_eq!(meta.pre, 160);
            assert_eq!(meta.comp, [-196, -116, -76][usize::from(bw)]);
        }
    }

    #[test]
    fn ft1_fixed_16m_reply_uses_native_samples_on_a_4mhz_schedule() {
        extern crate std;
        let mut radio =
            unsafe { std::boxed::Box::<a::sle_radio_pl_io>::new_zeroed().assume_init() };
        radio.io_backend.sample_scale = 4;
        radio.io_backend.phy_profile = a::SLIO_PHY_FT1_1M_16M;
        radio.io_backend.event_selected = 1;
        radio.io_backend.slot_samples = 500;
        radio.io_backend.ifs_samples = 500;
        let mut ev = a::slio_event {
            action: (a::SLIO_RX_THEN_REPLY as u16).to_le(),
            rx_open_sample: 1000u64.to_le(),
            rx_close_sample: 1500u64.to_le(),
            expected_rx_sample: 1250u64.to_le(),
            radio_mode: (a::SLIO_FASTLOCK_MODE as u16).to_le(),
            hop_start_sample: 500u64.to_le(),
            radio_ready_by_sample: 900u64.to_le(),
            ..Default::default()
        };
        let mut metadata = a::slio_event_metadata {
            pre: 40,
            comp: (40 - wave_sync(0, 0) - 12) as i32,
            tail_samples: 56,
            calibration_start: 800,
            calibration_end: 2500,
            ..Default::default()
        };
        event(&radio, &mut ev, &mut metadata).unwrap();
        assert_eq!(u64::from_le(ev.rx_open_sample), 4000);
        assert_eq!(u64::from_le(ev.rx_close_sample), 6000);
        assert_eq!(u64::from_le(ev.hop_start_sample), 2000);
        assert_eq!(u64::from_le(ev.radio_ready_by_sample), 3600);
        assert_eq!(
            logical(&radio, u64::from_le(ev.expected_rx_sample) as i64 + 3),
            1250
        );
        assert_eq!(
            (metadata.pre, metadata.comp, metadata.tail_samples),
            (160, -80, 224)
        );
        assert_eq!(
            (metadata.calibration_start, metadata.calibration_end),
            (3200, 10000)
        );
        let ctx =
            crate::pl_objects::context_object(&mut radio.io_backend, &Default::default(), 1, 1);
        assert_eq!(u32::from_le(ctx.phy_profile), 3);
        assert_eq!(u32::from_le(ctx.ifs_samples), 2000);
        assert_eq!(u32::from_le(ctx.slot_samples), 2000);
    }

    #[test]
    fn adc_wrap_and_subtick_phase_preserve_deadlines() {
        // The driver reconstructs full sample numbers across the PL's 32-bit event timer.
        extern crate std;
        // The C owner embeds the retained observation buffers. Allocate it in place, as the roles do.
        let mut r = unsafe { std::boxed::Box::<a::sle_radio_pl_io>::new_zeroed().assume_init() };
        r.io_backend.sample_scale = 4;
        let boundary = 1u64 << 30;
        r.base = (boundary - 1) * 4 + 1;
        let mut ev = a::slio_event {
            slot_origin_sample: (boundary + 1).to_le(),
            rx_open_sample: (boundary + 125).to_le(),
            rx_close_sample: (boundary + 1000).to_le(),
            guard_samples: 6000u32.to_le(),
            ..Default::default()
        };
        let mut m = a::slio_event_metadata {
            comp: -8,
            pre: 40,
            epoch_base: r.base,
            calibration_start: boundary - 1,
            calibration_end: boundary + 1001,
            ..Default::default()
        };
        event(&r, &mut ev, &mut m).unwrap();
        assert_eq!(u64::from_le(ev.slot_origin_sample), (1u64 << 32) + 4);
        assert_eq!(
            logical(&r, u64::from_le(ev.rx_open_sample) as i64 + 3),
            boundary as i64 + 125
        );
        assert_eq!(logical(&r, (1i64 << 32) - 1), boundary as i64 - 1);
        assert_eq!(
            (u32::from_le(ev.guard_samples), m.comp, m.pre),
            (24_000, -32, 160)
        );
        assert_eq!(ev.tx_target_sample, 0);
        assert_eq!(m.epoch_base, r.base);
        assert_eq!(m.calibration_end, 4 * (boundary + 1001));
        assert_eq!(relative(&r, boundary as i64), Some(3));
        assert_eq!(relative(&r, boundary as i64 - 1), None);
        assert_eq!(
            [wave_sync(0, 0), wave_sync(1, 0), wave_sync(2, 0)],
            [48, 44, 42]
        );
    }
}
