// SPDX-License-Identifier: AGPL-3.0-only

//! PL gateway command-line profiles and bounded experiment configuration.
use core::{
    ffi::{CStr, c_char},
    ptr,
};
use sle_crypto::{engine_abi as engine, pl_gateway_abi as a, runtime_abi as os};

pub(super) fn w1(opt: &a::pl_g_options) -> bool {
    opt.events != 0 && opt.order == 1
}
unsafe fn bounded(value: &CStr, min: i32, max: i32) -> Option<i32> {
    unsafe {
        *os::__errno_location() = 0;
        let mut end = ptr::null_mut();
        let n = os::strtoll(value.as_ptr(), &mut end, 0);
        (*os::__errno_location() == 0
            && end.cast_const() != value.as_ptr()
            && *end == 0
            && (i64::from(min)..=i64::from(max)).contains(&n))
        .then_some(n as i32)
    }
}
fn decimal(s: &[u8], min: i32, max: i32) -> Option<i32> {
    if !s.first()?.is_ascii_digit() {
        return None;
    }
    let n = core::str::from_utf8(s).ok()?.parse::<i32>().ok()?;
    (min..=max).contains(&n).then_some(n)
}
fn hex_map(s: &[u8]) -> Option<[u8; 10]> {
    if s.len() != 20 {
        return None;
    }
    let mut out = [0; 10];
    for (dst, pair) in out.iter_mut().zip(s.as_chunks::<2>().0) {
        if !pair.iter().all(u8::is_ascii_hexdigit) {
            return None;
        }
        *dst = u8::from_str_radix(core::str::from_utf8(pair).ok()?, 16).ok()?;
    }
    Some(out)
}

pub(super) unsafe fn parse(
    argv: &[*const c_char],
    mirror: bool,
) -> Option<(a::pl_g_options, a::sle_g_aux_probe)> {
    unsafe {
        let mut opt = a::pl_g_options {
            local: [0xc2, 0x53, 0x4c, 0x45, 0, 0x10],
            server: [1, 2, 3, 4, 5, 6],
            lid: 0x66a275,
            crc: 0xe4004c6e,
            slot: 0x00df488c,
            seconds: 60,
            attempts: 3,
            tx_lead_us: 400,
            tx_gain: c"-10".as_ptr(),
            hold_seconds: 6,
            rx_gain_db: 15,
            backend: a::sle_reply_backend_t_SLE_REPLY_BACKEND_PL,
            order: 0,
            g_to_t_max: 115,
            t_to_g_max: 115,
            ifs_us: 125,
            inter_us: 125,
            event_period: 100,
            group_period: 100,
            timeout_10ms: 100,
            diag_events: -1,
            anchor_transfer: 1,
            cpu: 1,
            fifo_prio: 80,
            write_every: 8,
            write_len: 16,
            param_latency: -1,
            param_timeout: -1,
            start_us: (a::PROFILE_RESPONSE_DELAY_US
                + engine::sle_access_first_budget_us(
                    engine::sle_reply_backend_t_SLE_REPLY_BACKEND_PL,
                    1,
                )) as i32,
            ..Default::default()
        };
        let mut probe = a::sle_g_aux_probe {
            channel: -1,
            tune_start: -1,
            recalled: -1,
            armed: -1,
            deadline: -1,
            sync: -1,
            leak_sync: -1,
            rsp_sync: -1,
            request: -1,
            response: -1,
            tx_begin: -1,
            tx_ready: -1,
            ..Default::default()
        };
        let mut args = argv[1..].iter();
        let mut lmac = false;
        let mut explicit_order = false;
        while let Some(key) = args.next() {
            let key = CStr::from_ptr(*key).to_bytes();
            match key {
                b"--fixed-16m" => {
                    opt.fixed_16m = 1;
                    continue;
                }
                b"--peer-slot-reply" => {
                    opt.peer_slot_reply = 1;
                    continue;
                }
                b"--pair" => {
                    os::fprintf(
                        os::stderr,
                        c"--pair: on-chip G pairing is unavailable\n".as_ptr(),
                    );
                    return None;
                }
                b"--lmac" => {
                    lmac = true;
                    continue;
                }
                _ => {}
            }
            let v = CStr::from_ptr(*args.next()?);
            let p = v.as_ptr();
            macro_rules! profile {
                ($field:ident, $min:expr, $max:expr) => {{
                    opt.$field = bounded(v, $min, $max)?;
                }};
            }
            match key {
                b"--retained-fetch-repeat" => opt.retained_fetch_repeat = bounded(v, 10, 10)?,
                b"--server" => super::pl_terminal_cli::address(p, &mut opt.server)?,
                b"--local" => super::pl_terminal_cli::address(p, &mut opt.local)?,
                b"--order" => {
                    explicit_order = true;
                    opt.order = bounded(v, 0, 1)?;
                }
                b"--g-to-t-max" => profile!(g_to_t_max, 1, 2047),
                b"--t-to-g-max" => profile!(t_to_g_max, 1, 2047),
                b"--ifs-us" => profile!(ifs_us, 0, 65535),
                b"--inter-us" => profile!(inter_us, 0, 65535),
                b"--event-period" => profile!(event_period, 1, 65535),
                b"--group-period" => profile!(group_period, 1, 65535),
                b"--start-us" => profile!(start_us, 1, 0xffffff),
                b"--timeout-10ms" => profile!(timeout_10ms, 1, 65535),
                b"--anchor-transfer" => opt.anchor_transfer = bounded(v, 0, 1)?,
                b"--compact-records" => opt.compact_records = bounded(v, 0, 1)?,
                b"--events" => opt.events = bounded(v, 1, 288000)?,
                b"--validate-only" => opt.validate_only = bounded(v, 0, 1)?,
                b"--ft2-pilot" => {
                    opt.ft2_pilot4 = match v.to_bytes() {
                        b"4" => 1,
                        b"16" => 0,
                        _ => return None,
                    };
                }
                b"--connection-format" => {
                    opt.connection_format = match v.to_bytes() {
                        b"ft1" => 0,
                        b"ft2" => 1,
                        _ => return None,
                    };
                }
                b"--connection-rate" => {
                    opt.connection_bw = match v.to_bytes() {
                        b"1" => 0,
                        b"2" => 1,
                        b"4" => 2,
                        _ => return None,
                    };
                }
                b"--cpu" => opt.cpu = bounded(v, -1, 1)?,
                b"--fifo-prio" => opt.fifo_prio = bounded(v, 0, 99)?,
                b"--event0-only" => opt.event0_only = bounded(v, 0, 1)?,
                b"--hop-map" => {
                    opt.hop_map = p;
                }
                b"--lid" | b"--crc" | b"--base-slot" => {
                    let mut end = ptr::null_mut();
                    *os::__errno_location() = 0;
                    let n = os::strtoull(p, &mut end, 0);
                    let max = match key {
                        b"--crc" => u32::MAX,
                        b"--lid" => 0xffffff,
                        _ => a::SLE_SLOT_MASK,
                    };
                    if *os::__errno_location() != 0
                        || end.cast_const() == p
                        || *end != 0
                        || n > u64::from(max)
                    {
                        return None;
                    }
                    match key {
                        b"--crc" => opt.crc = n as u32,
                        b"--lid" => opt.lid = n as u32,
                        _ => opt.slot = n as u32,
                    }
                }
                b"--diag-events" => opt.diag_events = bounded(v, 0, 288000)?,
                b"--seconds" => opt.seconds = os::atoi(p),
                b"--attempts" => opt.attempts = os::atoi(p),
                b"--tx-lead-us" => opt.tx_lead_us = os::atoi(p),
                b"--tx-gain" => opt.tx_gain = p,
                b"--log" => opt.log = p,
                b"--connect-seconds" => opt.connect_seconds = os::atoi(p),
                b"--hold-seconds" => opt.hold_seconds = os::atoi(p),
                b"--witness-diag" => opt.witness_diag = os::atoi(p),
                b"--rx-gain-db" => opt.rx_gain_db = os::atoi(p),
                b"--ssap-mtu" => opt.ssap_mtu = os::atoi(p),
                b"--ssap-write" => opt.ssap_write = p,
                b"--hopmap-update" => {
                    if !opt.hopmap_update.is_null() {
                        return None;
                    }
                    opt.hopmap_update = p;
                    let data = v.to_bytes();
                    let split = data.iter().position(|v| *v == b':');
                    let at = split.unwrap_or(data.len());
                    opt.hopmap_k = decimal(&data[..at], 0, 288000)?;
                    if split.is_some() {
                        opt.hopmap_spec = p.add(at + 1);
                        opt.hopmap = hex_map(&data[at + 1..])?;
                    }
                }
                b"--param-update" => {
                    if !opt.param_update.is_null() {
                        return None;
                    }
                    opt.param_update = p;
                    let mut count = 0;
                    for field in v.to_bytes().split(|v| *v == b':') {
                        if count == 4 {
                            return None;
                        }
                        let n = decimal(
                            field,
                            if count == 1 || count == 3 { 1 } else { 0 },
                            if count == 0 { 288000 } else { 65535 },
                        )?;
                        match count {
                            0 => opt.param_k = n,
                            1 => opt.param_period = n,
                            2 => opt.param_latency = n,
                            _ => opt.param_timeout = n,
                        }
                        count += 1;
                    }
                    if count < 2 {
                        return None;
                    }
                }
                b"--ll-request" => {
                    if !opt.ll_request.is_null() || v.is_empty() {
                        return None;
                    }
                    opt.ll_request = p;
                    let mut names = v.to_bytes().split(|v| *v == b',').peekable();
                    while let Some(name) = names.next() {
                        let op = match name {
                            b"feature" => 0x000a,
                            b"version" => 0x000d,
                            b"length" => 0x000e,
                            b"power" => 0x0019,
                            b"param" => a::SLE_CTRL_PARAM_REQ as u16,
                            _ => return None,
                        };
                        if opt.ll_count as usize == opt.ll_opcodes.len() {
                            return None;
                        }
                        if u32::from(op) == a::SLE_CTRL_PARAM_REQ {
                            if opt.param_negotiated != 0 || names.peek().is_some() {
                                return None;
                            }
                            opt.param_negotiated = 1;
                        }
                        opt.ll_opcodes[opt.ll_count as usize] = op;
                        opt.ll_count += 1;
                    }
                }
                b"--ssap-write-every" => {
                    opt.write_options = 1;
                    opt.write_every = bounded(v, 1, 288000)?;
                }
                b"--ssap-write-len" => {
                    opt.write_options = 1;
                    opt.write_len = bounded(v, 8, 48)?;
                }
                b"--fastlock-access" => {
                    if probe.count != 0 {
                        return None;
                    }
                    if v.to_bytes() == b"auto" {
                        probe.dynamic_aux = 1;
                        probe.channels = [3, 11, 18, 19, 20, 21, 22];
                        probe.count = probe.channels.len() as u32;
                        continue;
                    }
                    for ch in v.to_bytes().split(|v| *v == b',') {
                        let ch = decimal(ch, 0, 75)? as u8;
                        let n = probe.count as usize;
                        if n == probe.channels.len() || probe.channels[..n].contains(&ch) {
                            return None;
                        }
                        probe.channels[n] = ch;
                        probe.count += 1;
                    }
                }
                _ => return None,
            }
        }
        let mut end = ptr::null_mut();
        let gain = os::strtod(opt.tx_gain, &mut end);
        if end.cast_const() == opt.tx_gain || *end != 0 || !gain.is_finite() {
            return None;
        }
        if !explicit_order && opt.events != 0 && opt.ssap_mtu != 0 {
            opt.order = 1;
        }
        if opt.connect_seconds != 0 && opt.validate_only == 0 && (!mirror || !lmac) {
            return None;
        }
        if opt.peer_slot_reply != 0
            && (opt.connection_format != 1 || opt.order != 1 || opt.events == 0)
        {
            return None;
        }
        if opt.ft2_pilot4 != 0 && opt.connection_format != 1 {
            return None;
        }
        if opt.fixed_16m != 0 && (opt.connection_bw != 0 || opt.connection_format != 0) {
            return None;
        }
        if (opt.fixed_16m != 0 || opt.connection_bw != 0 || opt.connection_format == 1)
            && opt.connect_seconds == 0
        {
            return None;
        }
        if opt.retained_fetch_repeat != 0 && opt.events == 0 {
            return None;
        }
        if opt.log.is_null() {
            opt.log = if probe.count != 0 {
                c"/dev/null"
            } else {
                c"/tmp/sle_pl_io_gnode.jsonl"
            }
            .as_ptr();
        }
        if opt.connect_seconds != 0 && opt.order != 0 && !w1(&opt) {
            return None;
        }
        opt.tx_lead_us = opt.tx_lead_us.max(1000);
        if ((opt.events > 48000 || opt.seconds > 600 || opt.connect_seconds > 600)
            && opt.compact_records == 0)
            || (opt.compact_records != 0
                && (opt.events == 0 || opt.order != 0 || opt.diag_events < 0))
            || (opt.diag_events >= 0 && opt.events == 0)
            || (opt.events != 0
                && (opt.event0_only != 0
                    || opt.connect_seconds == 0
                    || !opt.ssap_write.is_null()
                    || opt.witness_diag != 0))
            || (opt.events != 0 && opt.order == 0 && opt.ssap_mtu != 0)
            || (opt.ll_count != 0 && !w1(&opt))
            || (!opt.hopmap_update.is_null()
                && (!w1(&opt) || opt.hopmap_k + a::SLE_PARAM_INSTANT_GROUPS as i32 >= opt.events))
            || (opt.param_negotiated != 0 && opt.param_update.is_null())
            || (!opt.param_update.is_null()
                && (!w1(&opt)
                    || opt.param_k + a::SLE_PARAM_INSTANT_GROUPS as i32 + 1 >= opt.events))
            || (opt.write_options != 0 && !w1(&opt))
        {
            return None;
        }
        if w1(&opt)
            && (opt.ssap_mtu < 23
                || opt.g_to_t_max != 115
                || opt.t_to_g_max != 115
                || opt.ifs_us != 125
                || opt.inter_us != 125
                || opt.event_period != 100
                || opt.group_period != 100
                || opt.timeout_10ms != 100
                || (!opt.hop_map.is_null()
                    && CStr::from_ptr(opt.hop_map) != c"feffbfffffffffffff3f"))
        {
            return None;
        }
        if opt.event0_only != 0 && (opt.connect_seconds == 0 || opt.ssap_mtu != 0) {
            return None;
        }
        if !(0..=3900).contains(&opt.connect_seconds)
            || (opt.connect_seconds != 0
                && opt.event0_only == 0
                && opt.events == 0
                && opt.connect_seconds <= opt.hold_seconds)
            || !(1..=600).contains(&opt.hold_seconds)
            || !(1..=3900).contains(&opt.seconds)
            || opt.attempts < 1
            || !(50..=5000).contains(&opt.tx_lead_us)
            || !(-89.0..=-10.0).contains(&gain)
            || !(0..=1).contains(&opt.witness_diag)
            || !(0..=73).contains(&opt.rx_gain_db)
            || !(0..=2047).contains(&opt.ssap_mtu)
            || ((opt.ssap_mtu != 0 || !opt.ssap_write.is_null())
                && (opt.connect_seconds == 0 || opt.ssap_mtu < 23))
            || (opt.witness_diag != 0 && opt.connect_seconds == 0)
        {
            return None;
        }
        Some((opt, probe))
    }
}

#[cfg(test)]
mod tests {
    use super::parse;

    #[test]
    fn manual_gain_matches_board_profile_and_preserves_explicit_setting() {
        let args = [
            c"gateway".as_ptr(),
            c"--rx-gain-db".as_ptr(),
            c"30".as_ptr(),
        ];
        unsafe {
            assert_eq!(parse(&args[..1], true).unwrap().0.rx_gain_db, 15);
            assert_eq!(parse(&args, true).unwrap().0.rx_gain_db, 30);
        }
    }
}
