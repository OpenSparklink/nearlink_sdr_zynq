// SPDX-License-Identifier: AGPL-3.0-only

//! External cipher handoff and authenticated control ABI.
use core::slice;
use sle_crypto::{crypto, pairing_abi::*};
use sle_host::pair::{self, Config, Material, Pair};
fn status(result: pair::Result<()>) -> i32 {
    result.map_or_else(|e| e, |()| 0)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pair_init(p: *mut Pair, cfg: *const Config) -> i32 {
    if p.is_null() || cfg.is_null() {
        return SLE_PAIR_ERR_ARGUMENT;
    }
    let cfg = unsafe { cfg.read() };
    unsafe {
        p.write(Pair::default());
    }
    status(pair::init(unsafe { &mut *p }, cfg))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pair_clear(p: *mut Pair) {
    if !p.is_null() {
        unsafe {
            crypto::clear_pair(&mut *p);
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pair_seed_plain_counters(p: *mut Pair, tx: u64, rx: u64) -> i32 {
    let Some(p) = (unsafe { p.as_mut() }) else {
        return SLE_PAIR_ERR_ARGUMENT;
    };
    status(pair::seed_counters(p, tx, rx))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pair_observe_counters(p: *mut Pair, tx: u64, rx: u64) -> i32 {
    let Some(p) = (unsafe { p.as_mut() }) else {
        return SLE_PAIR_ERR_ARGUMENT;
    };
    status(pair::observe_counters(p, tx, rx))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pair_handoff(p: *mut Pair, out: *mut Material) -> i32 {
    if p.is_null() || out.is_null() {
        return SLE_PAIR_ERR_ARGUMENT;
    }
    unsafe {
        out.write(Material::default());
    }
    status(pair::handoff(unsafe { &mut *p }, unsafe { &mut *out }))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pair_external_start_sent(p: *mut Pair) -> i32 {
    let Some(p) = (unsafe { p.as_mut() }) else {
        return SLE_PAIR_ERR_ARGUMENT;
    };
    status(pair::external_start_sent(p))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pair_on_authenticated_control(
    p: *mut Pair,
    peer: *const u8,
    input: *const u8,
    n: usize,
    now: u64,
    is_pair: *mut i32,
) -> i32 {
    if !is_pair.is_null() {
        unsafe {
            is_pair.write(0);
        }
    }
    if p.is_null() || peer.is_null() || input.is_null() || is_pair.is_null() {
        return SLE_PAIR_ERR_ARGUMENT;
    }
    let data = if n > SLE_PAIR_CTRL_INPUT_MAX as usize {
        &[]
    } else {
        unsafe { slice::from_raw_parts(input, n) }
    };
    match pair::authenticated_control(
        unsafe { &mut *p },
        unsafe { &*peer.cast::<[u8; 6]>() },
        data,
        now,
    ) {
        Ok(pairing) => {
            unsafe {
                is_pair.write(i32::from(pairing));
            }
            0
        }
        Err(e) => e,
    }
}
