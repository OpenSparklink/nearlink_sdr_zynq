// SPDX-License-Identifier: AGPL-3.0-only

//! Existing C ABI for the Rust release gate and timing calculation.
use core::ffi::c_char;
use sle_controller::reply::{self, Gate, Release, Timing};
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_gate_init(g: *mut Gate) {
    unsafe {
        g.write(Gate::default());
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_gate_begin(g: *mut Gate, group: i64, event: i64) -> i32 {
    unsafe { (*g).begin(group, event) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_gate_fail(g: *mut Gate, group: i64, event: i64) {
    unsafe {
        (*g).fail(group, event);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_gate_receive(
    g: *mut Gate,
    group: i64,
    event: i64,
    crc: i32,
) -> i32 {
    unsafe { (*g).receive(group, event, crc != 0) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_gate_take(g: *mut Gate, group: i64, event: i64) -> i32 {
    unsafe { (*g).take(group, event) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_first_slot(input: *const Timing, out: *mut Release) -> i32 {
    if out.is_null() {
        return -1;
    }
    unsafe {
        out.write(Release::default());
    }
    let Some(input) = (unsafe { input.as_ref() }) else {
        return -1;
    };
    reply::first_slot(input, unsafe { &mut *out })
}
#[unsafe(no_mangle)]
pub extern "C" fn radio_maintained(
    first: i64,
    last: i64,
    now: i64,
    hold: i64,
    supervision: i64,
    fresh: i64,
) -> i32 {
    i32::from(sle_application::maintained(
        first,
        last,
        now,
        hold,
        supervision,
        fresh,
    ))
}
#[unsafe(no_mangle)]
pub extern "C" fn radio_result_name(result: i32) -> *const c_char {
    sle_application::result_name(result).as_ptr()
}
