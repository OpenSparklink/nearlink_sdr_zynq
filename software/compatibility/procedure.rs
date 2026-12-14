// SPDX-License-Identifier: AGPL-3.0-only

//! ABI for link control dispatch and request lifecycle.
use core::{ffi::c_char, slice};
use sle_controller::procedure::{self, Procedure, Reply};
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_proc_init(p: *mut Procedure, crypto: i32) {
    unsafe {
        p.write(Procedure::new(crypto != 0));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_proc_build(p: *const Procedure, op: u16, r: *mut Reply) -> i32 {
    let mut reply = Reply::default();
    let status = unsafe { (*p).build(op, &mut reply) };
    unsafe {
        r.write(reply);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_proc_effective(p: *mut Procedure) {
    unsafe {
        (*p).effective();
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_proc_request_start(p: *mut Procedure, op: u16) {
    unsafe {
        (*p).request_start(op);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_proc_request_sent(
    p: *mut Procedure,
    id: u32,
    k: i64,
    ns: i64,
) -> i32 {
    unsafe { (*p).request_sent(id, k, ns) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_proc_request_tick(p: *mut Procedure, k: i64, ns: i64) -> i32 {
    unsafe { (*p).request_tick(k, ns) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_proc_request_finish(
    p: *mut Procedure,
    outcome: u32,
    k: i64,
    reason: u8,
) {
    unsafe {
        (*p).request_finish(outcome, k, reason);
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_ll_request_outcome_name(outcome: u32) -> *const c_char {
    procedure::outcome_name(outcome).as_ptr()
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_ll_proc_action_name(action: u32) -> *const c_char {
    procedure::action_name(action).as_ptr()
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_proc_on_rx(
    p: *mut Procedure,
    role: u32,
    data: *const u8,
    n: usize,
    k: i64,
    r: *mut Reply,
) -> u32 {
    let data = if data.is_null() {
        None
    } else {
        Some(unsafe { slice::from_raw_parts(data, n) })
    };
    let mut reply = Reply::default();
    let status = unsafe { (*p).on_rx(role, false, data, n, k, &mut reply) };
    unsafe {
        r.write(reply);
    }
    status
}
