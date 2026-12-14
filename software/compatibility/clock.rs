// SPDX-License-Identifier: AGPL-3.0-only

//! C ABI for connection time and channel scheduling.
use sle_controller::clock::{self, AccessInput, AccessPlan, Event, PeerClock, Schedule};
use sle_controller::profile::{AccessResource, TxIndication};

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_peer_clock_observe(
    c: *mut PeerClock,
    nominal: i64,
    anchor: i64,
    half: i64,
    bound: i64,
    slew: i64,
    track: i32,
) -> i32 {
    let Some(c) = (unsafe { c.as_mut() }) else {
        return -1;
    };
    c.observe(nominal, anchor, half, bound, slew, track != 0)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_peer_clock_ppm(c: *const PeerClock) -> f64 {
    unsafe { (*c).ppm() }
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_phys_to_rf(p: i32) -> i32 {
    clock::phys_to_rf(p)
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_rf_to_phys(p: i32) -> i32 {
    clock::rf_to_phys(p)
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_phys_to_mhz(p: i32) -> i32 {
    clock::phys_to_mhz(p)
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_samples_to_ns(s: i64, fs: u32) -> i64 {
    clock::samples_to_ns(s, fs)
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_ns_to_samples(s: i64, fs: u32) -> i64 {
    clock::ns_to_samples(s, fs)
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_frame_air_ns(n: u32, empty: i32) -> i64 {
    clock::frame_air_ns(n, empty != 0)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_plan(
    input: *const AccessInput,
    unit: *const AccessResource,
    out: *mut AccessPlan,
) -> u32 {
    let value = clock::access_plan(unsafe { &*input }, unsafe { &*unit });
    let status = value.status;
    unsafe {
        out.write(value);
    }
    status
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_sync32_from_lid(lid: u32) -> u32 {
    clock::sync32(lid)
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_hop_prng(slot: u32, sync: u32) -> u16 {
    clock::hop_prng(slot, sync)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_hop_channel(r: u16, used: *const u8, n: u8) -> i32 {
    let used = if n == 0 {
        &[]
    } else {
        unsafe { core::slice::from_raw_parts(used, n.into()) }
    };
    clock::hop_channel(r, used)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_hop_map_used(map: *const u8, len: u8, out: *mut u8) -> u8 {
    let map = if len == 0 {
        &[]
    } else {
        unsafe { core::slice::from_raw_parts(map, len.into()) }
    };
    let mut used = [0; 76];
    let n = clock::hop_map_used(map, &mut used);
    unsafe {
        core::ptr::copy_nonoverlapping(used.as_ptr(), out, n.into());
    }
    n
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_conn_sched_init(
    s: *mut Schedule,
    anchor: i64,
    txi: *const TxIndication,
) -> i32 {
    let mut value = Schedule::default();
    let status = value.init(anchor, unsafe { &*txi });
    unsafe {
        s.write(value);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_conn_event(s: *const Schedule, k: u32, ev: *mut Event) {
    unsafe {
        ev.write((*s).event(k));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_conn_next_event(s: *const Schedule, earliest: i64) -> u32 {
    unsafe { (*s).next_event(earliest) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_second_sender_offset_ns(
    s: *const Schedule,
    len: u32,
    empty: i32,
) -> i64 {
    unsafe { (*s).second_offset(len, empty != 0) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_conn_timed_out(s: *const Schedule, last: i64, now: i64) -> i32 {
    i32::from(unsafe { (*s).timed_out(last, now) })
}
