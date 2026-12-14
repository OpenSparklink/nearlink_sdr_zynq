// SPDX-License-Identifier: AGPL-3.0-only

//! Command-line configuration for the finite PL terminal runs.
use core::{
    ffi::{CStr, c_char},
    ptr,
};
use sle_crypto::{pl_terminal_abi as a, runtime_abi as os};

// Preserve the shared options ABI: zero disables rolling, one verifies every load.
pub(super) const ROLLING_SKIP_READBACK: i32 = 2;

unsafe fn bounded(s: *const c_char, low: i32, high: i32) -> Option<i32> {
    unsafe {
        let mut end = ptr::null_mut();
        *os::__errno_location() = 0;
        let n = os::strtoll(s, &mut end, 10);
        (*os::__errno_location() == 0
            && end.cast_const() != s
            && *end == 0
            && (i64::from(low)..=i64::from(high)).contains(&n))
        .then_some(n as i32)
    }
}

pub(super) unsafe fn address(s: *const c_char, out: &mut [u8; 6]) -> Option<()> {
    unsafe {
        let mut v = [0u32; 6];
        let p = v.as_mut_ptr();
        if os::sscanf(
            s,
            c"%x:%x:%x:%x:%x:%x".as_ptr(),
            p,
            p.add(1),
            p.add(2),
            p.add(3),
            p.add(4),
            p.add(5),
        ) != 6
        {
            return None;
        }
        for (to, from) in out.iter_mut().zip(v) {
            *to = u8::try_from(from).ok()?;
        }
        Some(())
    }
}

fn boolean(s: &CStr) -> Option<i32> {
    match s.to_bytes() {
        b"0" => Some(0),
        b"1" => Some(1),
        _ => None,
    }
}

pub(super) unsafe fn parse(argv: &[*const c_char], mirror: bool) -> Option<a::pl_t_options> {
    unsafe {
        let mut opt = a::pl_t_options {
            local: [0xc2, 0x53, 0x4c, 0x45, 0, 0x20],
            observe_event: -1,
            seconds: 60,
            connect_seconds: 30,
            hold_seconds: 6,
            tx_lead_us: 400,
            rx_gain_db: 20,
            access_response_us: a::T_RSP_US as i32,
            tx_gain: c"-10".as_ptr(),
            prepare_us: 1000,
            fire_us: 400,
            guard_us: 100,
            recover_us: 4500,
            diag_events: -1,
            cpu: 1,
            fifo_prio: 80,
            ..Default::default()
        };
        let mut skip_readback = false;
        let mut explicit_rate = false;
        let mut single_link = None;
        let mut args = argv[1..].iter();
        while let Some(k) = args.next() {
            let flag = *k;
            let k = CStr::from_ptr(flag).to_bytes();
            if matches!(
                k,
                b"--plain-terminal"
                    | b"--binary-stdin"
                    | b"--stream-until-stop"
                    | b"--aggregate-sdu"
                    | b"--fixed-16m"
                    | b"--phy-instant"
                    | b"--rolling-fastlock"
                    | b"--fastlock-skip-readback"
                    | b"--preload-frame"
                    | b"--ft2-period-refresh"
                    | b"--live-phy"
                    | b"--observe-event"
                    | b"--events"
                    | b"--diag-events"
                    | b"--compact-records"
                    | b"--event0-19b"
                    | b"--ft2-tx-wire"
                    | b"--ft2-tx-after-slots"
                    | b"--ft2-rx-wire"
            ) {
                single_link = Some(flag);
            }
            match k {
                b"--secure-terminal" => {
                    opt.secure_terminal = 1;
                    continue;
                }
                b"--plain-terminal" => {
                    opt.plain_terminal = 1;
                    continue;
                }
                b"--binary-stdin" => {
                    opt.binary_stdin = 1;
                    continue;
                }
                b"--stream-until-stop" => {
                    opt.stream_until_stop = 1;
                    continue;
                }
                b"--aggregate-sdu" => {
                    opt.aggregate_sdu = 1;
                    continue;
                }
                b"--fixed-16m" => {
                    opt.fixed_16m = 1;
                    continue;
                }
                b"--phy-instant" => {
                    opt.phy_instant = 1;
                    continue;
                }
                b"--rolling-fastlock" => {
                    opt.rolling_fastlock = 1;
                    continue;
                }
                b"--fastlock-skip-readback" => {
                    skip_readback = true;
                    continue;
                }
                b"--preload-frame" => {
                    opt.preload_frame = 1;
                    continue;
                }
                b"--ft2-period-refresh" => {
                    opt.ft2_period_refresh = 1;
                    continue;
                }
                b"--live-phy" => {
                    opt.live_phy = 1;
                    continue;
                }
                b"--dual-peer" => {
                    opt.dual_peer = 1;
                    opt.secure_terminal = 1;
                    continue;
                }
                b"--lmac" => continue,
                _ => {}
            }
            let v = CStr::from_ptr(*args.next()?);
            let p = v.as_ptr();
            match k {
                b"--observe-event" => opt.observe_event = bounded(p, 0, 288000)?,
                b"--local" => address(p, &mut opt.local)?,
                b"--compact-records" => opt.compact_records = boolean(v)?,
                b"--dual-events" => opt.dual_events = bounded(p, 1, 288000)?,
                b"--events" => opt.events = bounded(p, 1, 288000)?,
                b"--diag-events" => opt.diag_events = bounded(p, 0, 288000)?,
                b"--validate-only" => opt.validate_only = boolean(v)?,
                b"--connection-format" => {
                    opt.connection_format = match v.to_bytes() {
                        b"ft1" => 0,
                        b"ft2" => 1,
                        _ => return None,
                    };
                }
                b"--connection-rate" => {
                    explicit_rate = true;
                    opt.connection_bw = match v.to_bytes() {
                        b"1" => 0,
                        b"2" => 1,
                        b"4" => 2,
                        _ => return None,
                    };
                }
                b"--cpu" => opt.cpu = bounded(p, -1, 1)?,
                b"--fifo-prio" => opt.fifo_prio = bounded(p, 0, 99)?,
                b"--event0-19b" => opt.event0_19b = boolean(v)?,
                b"--seconds" => opt.seconds = os::atoi(p),
                b"--connect-seconds" => opt.connect_seconds = os::atoi(p),
                b"--hold-seconds" => {
                    opt.hold_seconds = os::atoi(p);
                }
                b"--tx-lead-us" => opt.tx_lead_us = os::atoi(p),
                b"--tx-gain" => opt.tx_gain = p,
                b"--rx-gain-db" => opt.rx_gain_db = os::atoi(p),
                b"--access-response-us" => opt.access_response_us = bounded(p, 6000, 12500)?,
                b"--ft2-tx-wire" => {
                    opt.ft2_tx_wire =
                        bounded(p, 256, sle_crypto::pl_abi::SLIO_FT2_TX_MAX_WIRE as i32)? as u16
                }
                b"--ft2-tx-after-slots" => opt.ft2_tx_after_slots = bounded(p, 1, 65535)? as u16,
                b"--ft2-rx-wire" => opt.ft2_rx_wire = bounded(p, 31, 255)? as u8,
                b"--prepare-us" => opt.prepare_us = os::atoi(p),
                b"--fire-us" => opt.fire_us = os::atoi(p),
                b"--guard-us" => opt.guard_us = os::atoi(p),
                b"--recover-us" => {
                    opt.recover_us = os::atoi(p);
                }
                b"--log" => opt.log = p,
                _ => return None,
            }
        }
        if opt.dual_events != 0 && opt.dual_peer == 0 {
            return None;
        }
        if opt.dual_peer != 0 {
            if let Some(flag) = single_link {
                os::fprintf(
                    os::stderr,
                    c"--dual-peer is incompatible with %s\n".as_ptr(),
                    flag,
                );
                return None;
            }
            if opt.connection_format != 0 || (explicit_rate && opt.connection_bw > 1) {
                os::fprintf(
                    os::stderr,
                    c"--dual-peer requires --connection-format ft1 --connection-rate 1|2\n"
                        .as_ptr(),
                );
                return None;
            }
            if !explicit_rate {
                opt.connection_bw = 1;
            }
        }
        if skip_readback {
            if opt.rolling_fastlock == 0 {
                return None;
            }
            opt.rolling_fastlock = ROLLING_SKIP_READBACK;
        }
        let initial_high_rate = opt.connection_bw != 0 || opt.connection_format != 0;
        if opt.ft2_period_refresh != 0
            && (opt.ft2_tx_wire != 1524
                || opt.ft2_rx_wire != 31
                || !(40..=42).contains(&opt.ft2_tx_after_slots)
                || opt.preload_frame == 0)
        {
            return None;
        }
        if (opt.ft2_tx_after_slots != 0 || opt.ft2_rx_wire != 0) && opt.ft2_tx_wire == 0 {
            return None;
        }
        if opt.ft2_tx_wire != 0
            && (opt.phy_instant == 0 || opt.rolling_fastlock == 0 || opt.binary_stdin == 0)
        {
            return None;
        }
        if opt.aggregate_sdu != 0 && (opt.binary_stdin == 0 || opt.secure_terminal == 0) {
            return None;
        }
        if opt.preload_frame != 0 && (opt.binary_stdin == 0 || opt.rolling_fastlock == 0) {
            return None;
        }
        if opt.fixed_16m != 0 && (opt.live_phy != 0 || (initial_high_rate && !direct_ft2(&opt))) {
            return None;
        }
        if opt.rolling_fastlock != 0
            && (opt.fixed_16m == 0 || opt.secure_terminal == 0 || opt.live_phy != 0)
        {
            return None;
        }
        if opt.phy_instant != 0
            && (opt.fixed_16m == 0 || opt.secure_terminal == 0 || direct_ft2(&opt))
        {
            return None;
        }
        if opt.live_phy != 0
            && !(opt.plain_terminal != 0 && !initial_high_rate || opt.secure_terminal != 0)
        {
            return None;
        }
        if !mirror && opt.validate_only == 0 {
            return None;
        }
        if (opt.plain_terminal != 0 && opt.secure_terminal != 0)
            || ((opt.plain_terminal != 0 || opt.secure_terminal != 0)
                && (opt.events != 0 || opt.event0_19b != 0))
        {
            return None;
        }
        // Lead is a software budget; the 2.5 ms access target is unchanged.
        opt.tx_lead_us = opt.tx_lead_us.max(1000);
        let null_log = !opt.log.is_null() && os::strcmp(opt.log, c"/dev/null".as_ptr()) == 0;
        opt.discard_log = u8::from(null_log && opt.compact_records == 0);
        if ((opt.events > 48000 || opt.seconds > 600 || opt.connect_seconds > 600)
            && opt.compact_records == 0
            && !null_log)
            || (opt.compact_records != 0 && (opt.events == 0 || opt.diag_events < 0))
            || (opt.diag_events >= 0 && opt.events == 0)
            || (opt.events != 0 && opt.event0_19b != 0)
        {
            return None;
        }
        let mut end = ptr::null_mut();
        let gain = os::strtod(opt.tx_gain, &mut end);
        if end.cast_const() == opt.tx_gain || *end != 0 || !gain.is_finite() {
            return None;
        }
        if opt.log.is_null() {
            opt.log = c"/tmp/sle_pl_io_tnode.jsonl".as_ptr();
        }
        let bounded_events = opt.event0_19b != 0 || opt.events != 0;
        if opt.stream_until_stop != 0
            && (!null_log
                || bounded_events
                || opt.binary_stdin == 0
                || opt.secure_terminal == 0
                || opt.ft2_tx_wire == 0)
        {
            return None;
        }
        if !(1..=100000).contains(&opt.prepare_us)
            || !(1..=100000).contains(&opt.fire_us)
            || !(1..=100000).contains(&opt.guard_us)
            || !(1000..=100000).contains(&opt.recover_us)
            || !(1..=3900).contains(&opt.seconds)
            || !(if bounded_events { 1 } else { 2 }..=3900).contains(&opt.connect_seconds)
            || opt.hold_seconds < 1
            || (!bounded_events && opt.connect_seconds <= opt.hold_seconds)
            || !(50..=5000).contains(&opt.tx_lead_us)
            || !(-89.0..=-10.0).contains(&gain)
            || !(0..=73).contains(&opt.rx_gain_db)
        {
            return None;
        }
        Some(opt)
    }
}

pub(super) fn direct_ft2(opt: &a::pl_t_options) -> bool {
    opt.fixed_16m != 0
        && opt.rolling_fastlock != 0
        && opt.secure_terminal != 0
        && opt.connection_format == 1
        && opt.connection_bw == 2
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dual_peer_implies_secure_ft1_2m_and_excludes_single_link_options() {
        let args = [
            c"sle_pl_io_tnode",
            c"--dual-peer",
            c"--lmac",
            c"--connection-rate",
            c"2",
        ]
        .map(CStr::as_ptr);
        unsafe {
            for argv in [&args[..2], &args[..]] {
                let o = parse(argv, true).unwrap();
                assert_eq!(
                    (
                        o.dual_peer,
                        o.secure_terminal,
                        o.connection_format,
                        o.connection_bw
                    ),
                    (1, 1, 0, 1)
                );
                assert!(parse(argv, false).is_none());
            }
            let count = [
                args[0],
                c"--dual-events".as_ptr(),
                c"1200".as_ptr(),
                args[1],
            ];
            assert!(parse(&count[..3], true).is_none());
            assert_eq!(parse(&count, true).unwrap().dual_events, 1200);
            for flag in [
                c"--plain-terminal",
                c"--binary-stdin",
                c"--rolling-fastlock",
                c"--live-phy",
            ] {
                assert!(parse(&[args[0], flag.as_ptr(), args[1]], true).is_none());
            }
            let o1 = parse(
                &[
                    args[0],
                    args[1],
                    c"--connection-rate".as_ptr(),
                    c"1".as_ptr(),
                ],
                true,
            )
            .unwrap();
            assert_eq!(
                (
                    o1.dual_peer,
                    o1.secure_terminal,
                    o1.connection_format,
                    o1.connection_bw,
                    o1.fixed_16m
                ),
                (1, 1, 0, 0, 0)
            );
            for (flag, value) in [
                (c"--connection-rate", c"4"),
                (c"--connection-format", c"ft2"),
                (c"--ft2-tx-wire", c"512"),
            ] {
                assert!(parse(&[args[0], args[1], flag.as_ptr(), value.as_ptr()], true).is_none());
            }
        }
    }

    #[test]
    fn skipping_profile_readback_requires_explicit_rolling_mode() {
        let mut args = [
            c"sle_pl_io_tnode",
            c"--fixed-16m",
            c"--secure-terminal",
            c"--rolling-fastlock",
            c"--fastlock-skip-readback",
        ]
        .map(CStr::as_ptr);
        unsafe {
            assert_eq!(parse(&args[..4], true).unwrap().rolling_fastlock, 1);
            assert_eq!(
                parse(&args, true).unwrap().rolling_fastlock,
                ROLLING_SKIP_READBACK
            );
            args.swap(3, 4);
            assert!(parse(&args[..4], true).is_none());
            assert_eq!(
                parse(&args, true).unwrap().rolling_fastlock,
                ROLLING_SKIP_READBACK
            );
        }
    }

    #[test]
    fn direct_ft2_requires_fixed_clock_and_rolling_security() {
        let args = [
            c"sle_pl_io_tnode",
            c"--lmac",
            c"--fixed-16m",
            c"--secure-terminal",
            c"--connection-format",
            c"ft2",
            c"--connection-rate",
            c"4",
            c"--rolling-fastlock",
            c"--phy-instant",
        ]
        .map(CStr::as_ptr);
        unsafe {
            assert!(parse(&args[..8], true).is_none());
            assert!(direct_ft2(&parse(&args[..9], true).unwrap()));
            assert!(parse(&args, true).is_none());
        }
    }

    #[test]
    fn binary_stdin_flag_and_recovery_limits() {
        let program = c"sle_pl_io_tnode".as_ptr();
        let recover = c"--recover-us".as_ptr();
        unsafe {
            let defaults = parse(&[program], true).unwrap();
            assert_eq!((defaults.binary_stdin, defaults.recover_us), (0, 4500));
            assert_eq!(defaults.discard_log, 0);
            assert_eq!(defaults.ft2_period_refresh, 0);
            assert!(parse(&[program, c"--ft2-period-refresh".as_ptr()], true).is_none());
            let log = c"--log".as_ptr();
            let null = parse(&[program, log, c"/dev/null".as_ptr()], true).unwrap();
            assert_eq!(null.discard_log, 1);
            let binary = c"--binary-stdin".as_ptr();
            let enabled = parse(&[program, binary, recover, c"1000".as_ptr()], true).unwrap();
            assert_eq!((enabled.binary_stdin, enabled.recover_us), (1, 1000));
            assert!(parse(&[program, recover, c"100000".as_ptr()], true).is_some());
            assert!(parse(&[program, recover, c"999".as_ptr()], true).is_none());
            assert!(parse(&[program, recover, c"100001".as_ptr()], true).is_none());
        }
    }
}
