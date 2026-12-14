// SPDX-License-Identifier: AGPL-3.0-only

//! Owner-thread terminal buffers and PL-authenticated control dispatch.
use core::{ptr, slice};
use sle_crypto::{crypto, pairing_abi::*, terminal_runtime_abi::sle_link_tx_t};
use sle_host::pair_target::{self as target, Frame, Target};

pub(crate) unsafe fn terminal_pair_t_tx(
    p: *mut Target,
    tx: &sle_link_tx_t,
    retx: i32,
    out: *mut u8,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    let n = usize::from(tx.len);
    if !out_len.is_null() {
        unsafe {
            out_len.write(0);
        }
    }
    if p.is_null()
        || tx.data.is_null()
        || out.is_null()
        || out_len.is_null()
        || n == 0
        || tx.sn > 1
        || !(0..=1).contains(&retx)
        || !matches!(tx.ptype, 0 | 2 | 3)
    {
        return SLE_PAIR_ERR_ARGUMENT;
    }
    if unsafe { (*p).state } == terminal_pair_t_state_TERMINAL_T_FAILED {
        return unsafe { (*p).error };
    }
    if n > SLE_PAIR_PLAIN_MAX as usize {
        return SLE_PAIR_ERR_LENGTH;
    }
    let input = unsafe { slice::from_raw_parts(tx.data, n) };
    let mut wire = crypto::Secret([0; SLE_PAIR_WIRE_MAX as usize]);
    match target::transmit(
        unsafe { &mut *p },
        Frame {
            kind: tx.ptype,
            data: input,
            sn: tx.sn,
            duplicate: retx != 0,
        },
        &mut wire.0[..cap.min(SLE_PAIR_WIRE_MAX as usize)],
    ) {
        Ok(n) => {
            unsafe {
                ptr::copy_nonoverlapping(wire.0.as_ptr(), out, n);
                out_len.write(n);
            }
            0
        }
        Err(e) => e,
    }
}
pub(crate) unsafe fn terminal_pair_t_authenticated_control(
    p: *mut Target,
    peer: *const u8,
    plain: *const u8,
    n: usize,
    now: u64,
    is_pair: *mut i32,
) -> i32 {
    if p.is_null() || peer.is_null() || plain.is_null() || is_pair.is_null() {
        return SLE_PAIR_ERR_ARGUMENT;
    }
    unsafe {
        is_pair.write(0);
    }
    let data = if n > SLE_PAIR_CTRL_INPUT_MAX as usize {
        &[]
    } else {
        unsafe { slice::from_raw_parts(plain, n) }
    };
    let peer = unsafe { peer.cast::<[u8; 6]>().read() };
    match target::authenticated_control(unsafe { &mut *p }, &peer, data, now) {
        Ok(pair) => {
            unsafe {
                is_pair.write(i32::from(pair));
            }
            0
        }
        Err(e) => e,
    }
}
