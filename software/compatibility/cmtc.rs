// SPDX-License-Identifier: AGPL-3.0-only

//! CMTC ABI; input and output may overlap, scalar outputs are caller-owned.
use core::{ptr, slice};
use sle_host::cmtc;
unsafe fn bytes<'a>(p: *const u8, n: usize) -> Option<&'a [u8]> {
    if p.is_null() || n > isize::MAX as usize {
        None
    } else {
        Some(unsafe { slice::from_raw_parts(p, n) })
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_cmtc_capability_req_pdu(p: *const u8, n: usize) -> i32 {
    i32::from(unsafe { bytes(p, n) }.is_some_and(cmtc::request_pdu))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_cmtc_capability_rsp_pdu(p: *const u8, n: usize) -> i32 {
    i32::from(unsafe { bytes(p, n) }.is_some_and(cmtc::response_pdu))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_cmtc_capability_request(
    id: u8,
    out: *mut u8,
    cap: usize,
    len: *mut usize,
) -> i32 {
    if !len.is_null() {
        unsafe {
            len.write(0);
        }
    }
    if out.is_null() || len.is_null() || cap < 12 {
        return -1;
    }
    unsafe {
        ptr::copy_nonoverlapping(cmtc::request(id).as_ptr(), out, 12);
        len.write(12);
    }
    0
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_cmtc_capability_reply(
    input: *const u8,
    n: usize,
    out: *mut u8,
    cap: usize,
    len: *mut usize,
) -> i32 {
    if !len.is_null() {
        unsafe {
            len.write(0);
        }
    }
    if out.is_null() || len.is_null() || cap < 16 {
        return -1;
    }
    let Some(reply) = unsafe { bytes(input, n) }.and_then(cmtc::reply) else {
        return -1;
    };
    unsafe {
        ptr::copy_nonoverlapping(reply.as_ptr(), out, 16);
        len.write(16);
    }
    0
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_cmtc_capability_parse_rsp(
    input: *const u8,
    n: usize,
    id: *mut u8,
    mps: *mut u16,
    version: *mut u16,
) -> i32 {
    let Some((i, m, v)) = unsafe { bytes(input, n) }.and_then(cmtc::parse_response) else {
        return -1;
    };
    unsafe {
        if !id.is_null() {
            id.write(i);
        }
        if !mps.is_null() {
            mps.write(m);
        }
        if !version.is_null() {
            version.write(v);
        }
    }
    0
}
