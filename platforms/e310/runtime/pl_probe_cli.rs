// SPDX-License-Identifier: AGPL-3.0-only

//! PL probe discovery and argument validation. Finite board routines are
//! dispatched explicitly; a failed probe never falls back to another backend.
use core::{
    ffi::{CStr, c_char},
    ptr, slice,
};
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::{
    pl_probe_recovery::sle_pl_probe_recovery, pl_radio::cmd, pl_receipts::sle_io_transfer,
};

const LEGACY: &CStr = c"/dev/sle-pl_io-rx-record";
const OBJECTS: &CStr = c"/dev/sle-io";
const MODES: &[&[u8]] = &[
    b"ft2-factory-tx",
    b"ft2-factory-tx-pilot4",
    b"gfsk-2m-factory",
    b"gfsk-4m-factory",
    b"gfsk-2m-a1",
    b"gfsk-4m-a1",
    b"retained-schedule",
    b"slot-identity",
    b"slot-reassignment",
    b"schedule-latency",
    b"phy-reconfig",
    b"timed-fastlock",
    b"timed-fastlock-recall",
    b"rolling-fastlock",
    b"rx-ack-first",
    b"rx-release-first",
    b"rx-kill",
    b"rx-ack-kill",
    b"rx-orphan",
    b"rx-ack-orphan",
    b"rx-fetch-kill",
    b"rx-result-kill",
    b"rx-after-freeze",
    b"rx-stop",
    b"rx-lmac-owner",
    b"rx-crc-recovery",
    b"rx-pool-results",
    b"rx-pool-frames",
    b"legacy-retained-reject",
    b"diagnostic-disabled",
];

use crate::{
    pl_probe_lifecycle::rx_probe_check,
    pl_probe_lmac::rx_lmac_check,
    pl_probe_pool::rx_pool_check,
    pl_probe_refusal::{diagnostic_disabled, legacy_retained_reject},
    pl_probe_stop::rx_after_freeze,
};
unsafe fn sle_pl_probe_usage(name: *const c_char) {
    unsafe {
        os::fprintf(os::stderr, c"usage: %s [--backend legacy|v1-probe] [--device PATH] [--build SHA256] [--profile ID] [--sync-stimulus 1] [--check ft2-factory-tx|ft2-factory-tx-pilot4|gfsk-2m-factory|gfsk-4m-factory|gfsk-2m-a1|gfsk-4m-a1|production|retained-schedule|slot-identity|slot-reassignment|schedule-latency|phy-reconfig|timed-fastlock|timed-fastlock-recall|rolling-fastlock|recovery|recovery-stop|recovery-kill|recovery-stop-kill|rx-ack-first|rx-release-first|rx-kill|rx-ack-kill|rx-orphan|rx-ack-orphan|rx-fetch-kill|rx-result-kill|rx-stop|rx-after-freeze|rx-crc-recovery|rx-lmac-owner|rx-pool-results|rx-pool-frames|legacy-retained-reject|diagnostic-disabled]\n".as_ptr(), name);
    }
}
unsafe fn sle_pl_probe_dispatch(
    path: *const c_char,
    mode: *const c_char,
    synchronized: i32,
) -> i32 {
    unsafe {
        let name = CStr::from_ptr(mode);
        match name.to_bytes() {
            b"ft2-factory-tx" | b"ft2-factory-tx-pilot4" => {
                crate::pl_probe_stimulus::factory_tx(path, name == c"ft2-factory-tx-pilot4")
            }
            b"gfsk-2m-factory" => {
                crate::pl_probe_rx::passive_rx(path, a::PL_IO_PHY_RX_2M | a::PL_IO_PHY_RX_FACTORY)
            }
            b"gfsk-4m-factory" => {
                crate::pl_probe_rx::passive_rx(path, a::PL_IO_PHY_RX_4M | a::PL_IO_PHY_RX_FACTORY)
            }
            b"gfsk-2m-a1" => crate::pl_probe_rx::passive_rx(path, a::PL_IO_PHY_RX_2M),
            b"gfsk-4m-a1" => crate::pl_probe_rx::passive_rx(path, a::PL_IO_PHY_RX_4M),
            b"schedule-latency" => crate::pl_probe_recovery::schedule_latency_check(path),
            b"phy-reconfig" => crate::pl_probe_recovery::phy_reconfig_check(path),
            b"timed-fastlock" | b"timed-fastlock-recall" | b"rolling-fastlock" => {
                crate::pl_probe_stimulus::timed_fastlock(
                    path,
                    synchronized != 0,
                    name.to_bytes() != b"timed-fastlock-recall",
                    name.to_bytes() == b"rolling-fastlock",
                )
            }
            b"slot-identity" => crate::pl_probe_recovery::slot_identity_check(path, false),
            b"slot-reassignment" => crate::pl_probe_recovery::slot_identity_check(path, true),
            b"retained-schedule" => crate::pl_probe_recovery::schedule_check(path),
            b"rx-lmac-owner" => rx_lmac_check(path),
            b"diagnostic-disabled" => diagnostic_disabled(path),
            b"rx-pool-results" => rx_pool_check(path, false),
            b"rx-pool-frames" => rx_pool_check(path, true),
            b"legacy-retained-reject" => legacy_retained_reject(path),
            b"rx-after-freeze" => rx_after_freeze(path),
            _ => rx_probe_check(path, mode, synchronized),
        }
    }
}

struct Args<'a> {
    backend: &'a CStr,
    device: Option<&'a CStr>,
    build: Option<&'a CStr>,
    profile: u32,
    production: bool,
    recovery: i32,
    killed: bool,
    synchronized: bool,
    mode: Option<&'a CStr>,
}
impl Default for Args<'_> {
    fn default() -> Self {
        Self {
            backend: c"legacy",
            device: None,
            build: None,
            profile: 0,
            production: false,
            recovery: 0,
            killed: false,
            synchronized: false,
            mode: None,
        }
    }
}
fn errno() -> i32 {
    unsafe { *os::__errno_location() }
}
fn set_errno(e: i32) {
    unsafe {
        *os::__errno_location() = e;
    }
}
fn unsigned(value: &CStr) -> Option<u64> {
    unsafe {
        let mut end = ptr::null_mut();
        set_errno(0);
        let n = os::strtoull(value.as_ptr(), &mut end, 0);
        (errno() == 0 && end.cast_const() != value.as_ptr() && *end == 0).then_some(n)
    }
}
unsafe fn parse<'a>(argv: &[*const c_char]) -> Option<Args<'a>> {
    unsafe {
        let mut a = Args::default();
        let (pairs, remainder) = argv[1..].as_chunks::<2>();
        if !remainder.is_empty() {
            return None;
        }
        for [key, value] in pairs {
            let key = CStr::from_ptr(*key);
            let value = CStr::from_ptr(*value);
            match key.to_bytes() {
                b"--backend" => a.backend = value,
                b"--device" => a.device = Some(value),
                b"--build" => a.build = Some(value),
                b"--sync-stimulus" if value == c"1" => a.synchronized = true,
                b"--profile" => a.profile = u32::try_from(unsigned(value)?).ok()?,
                b"--check" => match value.to_bytes() {
                    b"production" => a.production = true,
                    b"recovery" => a.recovery = 1,
                    b"recovery-stop" => a.recovery = 2,
                    b"recovery-kill" => {
                        a.recovery = 1;
                        a.killed = true;
                    }
                    b"recovery-stop-kill" => {
                        a.recovery = 2;
                        a.killed = true;
                    }
                    v if MODES.contains(&v) => a.mode = Some(value),
                    _ => return None,
                },
                _ => return None,
            }
        }
        let legacy = a.backend == c"legacy";
        let restricted = !legacy || a.build.is_some() || a.profile != 0;
        if (!legacy && a.backend != c"v1-probe")
            || (legacy && (a.build.is_some() || a.profile != 0))
            || (a.production && restricted)
            || (a.recovery != 0 && (a.production || restricted))
            || (a.mode.is_some() && (a.production || a.recovery != 0 || restricted))
        {
            None
        } else {
            Some(a)
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_probe_info(
    fd: i32,
    h: *mut a::slio_header,
    bytes: u32,
    kind: u32,
) -> i32 {
    unsafe {
        (*h).kind = (kind as u16).to_le();
        (*h).schema = (a::SLIO_SCHEMA as u16).to_le();
        (*h).bytes = bytes.to_le();
        let mut b = a::sle_io_backend::default();
        let rc = sle_io_transfer(fd, a::IOC_SLE_IO_INFO, h.cast(), bytes, &mut b);
        if rc != 0 {
            set_errno(-rc);
            return -1;
        }
        if u32::from(u16::from_le((*h).kind)) != kind
            || u32::from(u16::from_le((*h).schema)) != a::SLIO_SCHEMA
            || u32::from_le((*h).bytes) != bytes
            || (*h).flags != 0
            || (*h).reserved0 != 0
            || (*h).reserved1 != 0
        {
            set_errno(a::EPROTO as i32);
            return -1;
        }
        0
    }
}

unsafe fn discovery(fd: i32, caps: &mut a::slio_caps) -> bool {
    unsafe {
        if sle_pl_probe_info(
            fd,
            (&raw mut *caps).cast(),
            size_of::<a::slio_caps>() as u32,
            a::SLIO_CAPS,
        ) != 0
        {
            return false;
        }
        let mmio = 1 << a::SLIO_CAP_MMIO;
        let allow = mmio
            | (1 << a::SLIO_CAP_EXTENDED_LENGTH)
            | (1 << a::SLIO_CAP_FT2_CACHED_REPLY)
            | (1 << a::SLIO_CAP_CCM_AC2)
            | (1 << a::SLIO_CAP_EVENT_RX_SEED)
            | (1 << a::SLIO_CAP_SEC_SUBSYSTEM)
            | (1 << a::SLIO_CAP_PHY_INSTANT)
            | (1 << a::SLIO_CAP_RADIO_TIMED);
        if u32::from_le(caps.implemented[0]) & mmio == 0
            || u32::from_le(caps.implemented[0]) & !allow != 0
            || caps.implemented[1..].iter().any(|v| *v != 0)
            || caps.eligible.iter().any(|v| *v != 0)
            || caps.profile_id != 0
            || caps.bound_valid != 0
        {
            set_errno(a::EOPNOTSUPP as i32);
            return false;
        }
        os::printf(
            c"CAPS session=%llu build=".as_ptr(),
            u64::from_le(caps.h.session_id),
        );
        for byte in caps.build_id {
            os::printf(c"%02x".as_ptr(), u32::from(byte));
        }
        os::printf(
            c" profile=%u bound_valid=%08x\nimplemented=".as_ptr(),
            u32::from_le(caps.profile_id),
            u32::from_le(caps.bound_valid),
        );
        for v in caps.implemented.into_iter().rev() {
            os::printf(c"%08x".as_ptr(), u32::from_le(v));
        }
        os::printf(c" eligible=".as_ptr());
        for v in caps.eligible.into_iter().rev() {
            os::printf(c"%08x".as_ptr(), u32::from_le(v));
        }
        os::printf(c"\n".as_ptr());
        let mut t = a::slio_time::default();
        if sle_pl_probe_info(
            fd,
            (&raw mut t).cast(),
            size_of::<a::slio_time>() as u32,
            a::SLIO_TIME,
        ) != 0
        {
            return false;
        }
        os::printf(c"TIME now=%llu epoch=%llu base=%llu domain=%u profile_gen=%u valid=%08x observation=%u\n".as_ptr(),
            u64::from_le(t.now_sample), u64::from_le(t.h.epoch), u64::from_le(t.epoch_base),
            u32::from_le(t.h.domain_id), u32::from_le(t.h.profile_gen), u32::from_le(t.valid_flags), u32::from_le(t.observation_id));
        true
    }
}

fn hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}
fn build_id(s: &[u8]) -> Option<[u8; 32]> {
    let mut id = [0; 32];
    if s.len() != 2 * id.len() {
        return None;
    }
    for (dst, &[hi, lo]) in id.iter_mut().zip(s.as_chunks::<2>().0) {
        *dst = (hex(hi)? << 4) | hex(lo)?;
    }
    Some(id)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_probe_main(argc: i32, argv: *const *const c_char) -> i32 {
    unsafe {
        let argv = slice::from_raw_parts(argv, argc as usize);
        if argv.len() == 2 && CStr::from_ptr(argv[1]) == c"--help" {
            sle_pl_probe_usage(argv[0]);
            return 0;
        }
        let Some(a) = parse(argv) else {
            sle_pl_probe_usage(argv[0]);
            return 2;
        };
        if let Some(mode) = a.mode {
            let rc = sle_pl_probe_dispatch(
                a.device.unwrap_or(LEGACY).as_ptr(),
                mode.as_ptr(),
                i32::from(a.synchronized),
            );
            if rc != 0 {
                set_errno(-rc);
                os::perror(mode.as_ptr());
            }
            return i32::from(rc != 0);
        }
        if a.recovery != 0 {
            let rc = sle_pl_probe_recovery(
                a.device.unwrap_or(LEGACY).as_ptr(),
                i32::from(a.recovery == 2),
                i32::from(a.killed),
            );
            if rc != 0 {
                set_errno(-rc);
                os::perror(c"recovery".as_ptr());
            }
            return i32::from(rc != 0);
        }
        let mut caps = a::slio_caps::default();
        if let Some(build) = a.build {
            let Some(id) = build_id(build.to_bytes()) else {
                sle_pl_probe_usage(argv[0]);
                return 2;
            };
            caps.build_id = id;
        }
        caps.profile_id = a.profile.to_le();
        let path = a.device.unwrap_or(if a.backend == c"legacy" {
            LEGACY
        } else {
            OBJECTS
        });
        let fd = os::open(
            path.as_ptr(),
            (os::O_RDWR | os::O_CLOEXEC | os::O_NOFOLLOW) as i32,
        );
        if fd < 0 {
            os::perror(a.backend.as_ptr());
            return 1;
        }
        let ok = if a.production {
            let rc = cmd(fd, a::IOC_PL_IO_ALLOC, ptr::null_mut::<core::ffi::c_void>());
            let expected = a::EOPNOTSUPP as i32;
            os::printf(
                c"production PL_IO_ALLOC result=%d errno=%d expected=%d\n".as_ptr(),
                if rc == 0 { 0 } else { -1 },
                -rc,
                expected,
            );
            if rc != -expected {
                set_errno(if rc == 0 { a::EPROTO as i32 } else { -rc });
            }
            rc == -expected
        } else if a.backend == c"legacy" {
            let mut h = a::pl_io_health::default();
            let rc = cmd(fd, a::IOC_PL_IO_HEALTH, &mut h);
            if rc == 0 {
                os::printf(c"legacy experimental: health=%08x\n".as_ptr(), h.status);
            }
            rc == 0
        } else {
            discovery(fd, &mut caps)
        };
        if !ok {
            os::perror(a.backend.as_ptr());
        }
        if os::close(fd) != 0 && ok {
            os::perror(c"close".as_ptr());
            return 1;
        }
        i32::from(!ok)
    }
}
