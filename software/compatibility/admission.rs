// SPDX-License-Identifier: AGPL-3.0-only

//! ABI bridge for reply admission. Null/invalid API inputs retain RANGE.
use core::{ffi::c_char, ptr};
use sle_controller::{
    admission::{self, Capability},
    profile::TxIndication,
};

#[unsafe(no_mangle)]
pub extern "C" fn sle_reply_capabilities(backend: u32) -> *const Capability {
    admission::capabilities(backend).map_or(ptr::null(), ptr::from_ref)
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_reply_admission_name(result: i32) -> *const c_char {
    admission::name(result).as_ptr()
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_reply_admission_reason(result: i32) -> i32 {
    admission::reason(result)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_standard_check(p: *const TxIndication) -> i32 {
    unsafe { p.as_ref() }.map_or(admission::RANGE, admission::standard)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_capability_check(p: *const TxIndication, backend: u32) -> i32 {
    unsafe { p.as_ref() }.map_or(admission::RANGE, |p| admission::capability(p, backend))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_admit_backend(p: *const TxIndication, backend: u32) -> i32 {
    unsafe { p.as_ref() }.map_or(admission::RANGE, |p| admission::admit(p, backend))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_reply_frame_budget_backend(
    p: *const TxIndication,
    backend: u32,
    first: u32,
    first_empty: i32,
    second: u32,
    second_empty: i32,
    offset: *mut i64,
    end: *mut i64,
) -> i32 {
    if !offset.is_null() {
        unsafe {
            offset.write(0);
        }
    }
    if !end.is_null() {
        unsafe {
            end.write(0);
        }
    }
    let Some(p) = (unsafe { p.as_ref() }) else {
        return admission::RANGE;
    };
    match admission::budget(p, backend, first, first_empty, second, second_empty) {
        Err(e) => e,
        Ok((off, tail)) => {
            if !offset.is_null() {
                unsafe {
                    offset.write(off);
                }
            }
            if !end.is_null() {
                unsafe {
                    end.write(tail);
                }
            }
            admission::OK
        }
    }
}
