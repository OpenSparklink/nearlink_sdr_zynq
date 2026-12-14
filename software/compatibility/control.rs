// SPDX-License-Identifier: AGPL-3.0-only

//! C ABI for control frame codecs.
use core::{ptr, slice};
use sle_controller::{
    control::{self, ParamUpdate},
    procedure::ParamRequest,
};
unsafe fn input<'a>(p: *const u8, n: usize) -> &'a [u8] {
    if p.is_null() || n == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(p, n) }
    }
}
unsafe fn copy(out: *mut u8, bytes: &[u8], n: usize) -> usize {
    if n != 0 {
        unsafe {
            ptr::copy_nonoverlapping(bytes.as_ptr(), out, n);
        }
    }
    n
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ctrl_param_req_build(
    op: u16,
    p: *const ParamRequest,
    out: *mut u8,
    cap: usize,
) -> usize {
    if p.is_null() || out.is_null() {
        return 0;
    }
    let mut bytes = [0; 30];
    let n = unsafe { (*p).build(op, &mut bytes[..cap.min(30)]) };
    unsafe { copy(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ctrl_param_req_parse(
    op: u16,
    data: *const u8,
    n: usize,
    out: *mut ParamRequest,
) -> i32 {
    if out.is_null() {
        return -1;
    }
    match ParamRequest::parse(op, unsafe { input(data, n) }) {
        None => -1,
        Some(value) => {
            unsafe {
                out.write(value);
            }
            0
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ctrl_param_update_build(
    p: *const ParamUpdate,
    out: *mut u8,
    cap: usize,
) -> usize {
    let mut bytes = [0; 20];
    let n = unsafe { (*p).build(&mut bytes[..cap.min(20)]) };
    unsafe { copy(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ctrl_param_update_parse(
    data: *const u8,
    n: usize,
    out: *mut ParamUpdate,
) -> i32 {
    match ParamUpdate::parse(unsafe { input(data, n) }) {
        None => -1,
        Some((value, valid)) => {
            unsafe {
                out.write(value);
            }
            if valid { 0 } else { -1 }
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ctrl_hopmap_build(
    map: *const [u8; 10],
    instant: u32,
    out: *mut u8,
    cap: usize,
) -> usize {
    if cap < 17 {
        return 0;
    }
    let mut bytes = [0; 17];
    let n = control::hopmap_build(unsafe { &*map }, instant, &mut bytes);
    unsafe { copy(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ctrl_hopmap_parse(
    data: *const u8,
    n: usize,
    map: *mut [u8; 10],
    instant: *mut u32,
) -> i32 {
    match control::hopmap_parse(unsafe { input(data, n) }) {
        None => -1,
        Some((m, i)) => {
            unsafe {
                map.write(m);
                instant.write(i);
            }
            0
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ctrl_disconnect_build(
    lid: u32,
    reason: u8,
    out: *mut u8,
    cap: usize,
) -> usize {
    let mut bytes = [0; 7];
    let n = control::disconnect_build(lid, reason, &mut bytes[..cap.min(7)]);
    unsafe { copy(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ctrl_disconnect_parse(
    data: *const u8,
    n: usize,
    lid: *mut u32,
    reason: *mut u8,
) -> i32 {
    match control::disconnect_parse(unsafe { input(data, n) }) {
        None => -1,
        Some((l, r)) => {
            unsafe {
                lid.write(l);
                reason.write(r);
            }
            0
        }
    }
}
