// SPDX-License-Identifier: AGPL-3.0-only

//! Shared G role adapters. Platform callbacks run without an owner reference.
use core::ffi::c_char;
pub(super) use sle_crypto::engine_abi as a;
#[derive(Clone, Copy)]
pub(super) struct Context {
    pub g: *mut a::sle_ll_g,
    pub calls: a::sle_ll_g_calls,
}
macro_rules! service {($cx:expr,$name:ident $(,$arg:expr)* $(,)?)=>{((*(*$cx.g).services).$name.unwrap())((*$cx.g).service_ctx $(,$arg)*)};}
macro_rules! port {($cx:expr,$name:ident $(,$arg:expr)* $(,)?)=>{((*(*$cx.g).port.ops).$name.unwrap())((*$cx.g).port.ctx $(,$arg)*)};}
macro_rules! upper {($cx:expr,$name:ident $(,$arg:expr)* $(,)?)=>{((*$cx.g).upper.$name.unwrap())((*$cx.g).upper.ctx $(,$arg)*)};}
macro_rules! trace {($cx:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{($cx.calls.record.unwrap())($cx.g,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
pub(super) use {port, service, trace, upper};
impl Context {
    pub unsafe fn new(g: *mut a::sle_ll_g, calls: *const a::sle_ll_g_calls) -> Self {
        Self {
            g,
            calls: unsafe { *calls },
        }
    }
    pub fn block(&self) -> i64 {
        i64::from(self.calls.block)
    }
    pub fn guard(&self) -> i64 {
        self.block() / 2
    }
    pub unsafe fn now(&self) -> i64 {
        unsafe { port!(self, now) }
    }
    pub unsafe fn mono(&self) -> i64 {
        unsafe { service!(self, mono_ns) }
    }
    pub unsafe fn live(&self) -> bool {
        unsafe { service!(self, live) != 0 }
    }
    pub unsafe fn issue(&self, cmd: *mut a::sle_ll_g_command) -> i32 {
        unsafe { service!(self, issue, cmd, 20_000_000) }
    }
}
pub(super) unsafe fn hex(out: &mut [c_char], p: *const u8, n: usize) {
    unsafe {
        let digits = b"0123456789abcdef";
        let mut i = 0;
        while i < n && 2 * i + 2 < out.len() {
            let b = p.add(i).read();
            out[2 * i] = digits[usize::from(b >> 4)] as c_char;
            out[2 * i + 1] = digits[usize::from(b & 15)] as c_char;
            i += 1;
        }
        out[2 * i] = 0;
    }
}
pub(super) fn wire_len(tx: &a::sle_link_tx_t) -> u32 {
    if tx.empty != 0 {
        0
    } else {
        u32::from(tx.len) + u32::from(tx.mic_bytes)
    }
}
