// SPDX-License-Identifier: AGPL-3.0-only

//! Target libm and C buffer adapters for the Rust waveform implementation.
use core::{ffi::c_long, ptr, slice};
use sle_controller::wave::{self, Config, Math};
unsafe extern "C" {
    fn exp(x: f64) -> f64;
    fn sqrt(x: f64) -> f64;
    fn cos(x: f64) -> f64;
    fn sin(x: f64) -> f64;
    fn lround(x: f64) -> c_long;
    fn lrint(x: f64) -> c_long;
}
pub(super) const MATH: Math = Math {
    exp: |x| unsafe { exp(x) },
    sqrt: |x| unsafe { sqrt(x) },
    cos: |x| unsafe { cos(x) },
    sin: |x| unsafe { sin(x) },
    round: |x| unsafe { lround(x) as i64 },
    rint: |x| unsafe { lrint(x) as i64 },
};
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_gfsk_default(c: *mut Config, fs: i32) {
    unsafe {
        c.write(Config::new(fs, &MATH));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_gfsk_len(c: *const Config, n: usize) -> usize {
    unsafe { (*c).len(n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_gfsk_with_preamble(
    bits: *const u8,
    n: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if cap < n + 10 {
        return 0;
    }
    unsafe {
        for i in 0..10 {
            out.add(i).write((i & 1) as u8);
        }
        if n != 0 {
            ptr::copy_nonoverlapping(bits, out.add(10), n);
        }
    }
    n + 10
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_gfsk_mod(
    c: *const Config,
    bits: *const u8,
    n: usize,
    offset: f64,
    iq: *mut i16,
    cap: usize,
) -> usize {
    if c.is_null() || bits.is_null() || iq.is_null() {
        return 0;
    }
    let c = unsafe { *c };
    let Some(total) = c.output_len(n, cap) else {
        return 0;
    };
    unsafe {
        iq.write_bytes(0, total * 2);
        wave::modulate(
            &c,
            slice::from_raw_parts(bits, n),
            offset,
            slice::from_raw_parts_mut(iq, total * 2),
            &MATH,
        )
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn radio_sync_in_wave() -> i64 {
    48
}
