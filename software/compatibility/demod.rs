// SPDX-License-Identifier: AGPL-3.0-only

//! C callback and raw-buffer boundary for the Rust receive DSP.
use super::wave::MATH;
use core::{ffi::c_void, slice};
use sle_controller::{
    demod::{Callback, Channel, FirKernel, Target},
    frame::{self, Config, Status},
};

#[cfg(target_arch = "arm")]
core::arch::global_asm!(
    r#"
    .text
    .syntax unified
    .fpu neon
    .arm
    .p2align 2
    .type sle_rust_neon_dot60,%function
sle_rust_neon_dot60:
    veor q0,q0,q0
    veor q1,q1,q1
    mov r12,#15
1:
    vld1.32 {q2},[r0]!
    vld1.32 {q3},[r1]!
    vld1.32 {q8},[r2]!
    vmla.f32 q0,q2,q3
    vmla.f32 q1,q2,q8
    subs r12,r12,#1
    bne 1b
    vst1.32 {q0},[r3]!
    vst1.32 {q1},[r3]
    bx lr
    .size sle_rust_neon_dot60,.-sle_rust_neon_dot60
"#,
    options(raw)
);
#[cfg(target_arch = "arm")]
unsafe extern "C" {
    fn sle_rust_neon_dot60(taps: *const f32, re: *const f32, im: *const f32, out: *mut f32);
}
#[cfg(target_arch = "arm")]
fn neon_mac(taps: &[f32; 63], re: &[f32], im: &[f32]) -> (f32, f32) {
    let mut accum = [0.0; 8];
    unsafe {
        sle_rust_neon_dot60(taps.as_ptr(), re.as_ptr(), im.as_ptr(), accum.as_mut_ptr());
    }
    let mut r = accum[0] + accum[1];
    let mut i = accum[4] + accum[5];
    r += accum[2] + accum[3];
    i += accum[6] + accum[7];
    for k in 60..63 {
        r += taps[k] * re[k];
        i += taps[k] * im[k];
    }
    (r, i)
}
unsafe fn init(
    ch: *mut Channel,
    fs: f64,
    offset: f64,
    mhz: i32,
    cb: Callback,
    user: *mut c_void,
    bypass: bool,
) -> i32 {
    if ch.is_null() {
        return -1;
    }
    unsafe {
        ch.write_bytes(0, 1);
        (*ch).initialize(fs, offset, mhz, cb, user, bypass, &MATH)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_channel_init(
    ch: *mut Channel,
    fs: f64,
    offset: f64,
    mhz: i32,
    cb: Callback,
    user: *mut c_void,
) -> i32 {
    unsafe { init(ch, fs, offset, mhz, cb, user, false) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_channel_init_bypass(
    ch: *mut Channel,
    fs: f64,
    offset: f64,
    mhz: i32,
    cb: Callback,
    user: *mut c_void,
) -> i32 {
    unsafe { init(ch, fs, offset, mhz, cb, user, true) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_set_boxcar(ch: *mut Channel, n: i32) -> i32 {
    unsafe { ch.as_mut() }.map_or(-1, |ch| ch.set_boxcar(n))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_set_fir_bypass(ch: *mut Channel, bypass: i32) {
    unsafe {
        (*ch).set_fir_bypass(bypass != 0, &MATH);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_set_dedup(ch: *mut Channel, on: i32) {
    unsafe {
        (*ch).dedup = i32::from(on != 0);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_add_target(ch: *mut Channel, target: *const Target) -> i32 {
    if ch.is_null() || target.is_null() {
        return -1;
    }
    let target = unsafe { *target };
    let result = unsafe { (*ch).add_target(&target) };
    if result == 0 {
        unsafe {
            let index = ((*ch).n_targets - 1) as usize;
            let slot = core::ptr::addr_of_mut!((*ch).targets)
                .cast::<Target>()
                .add(index);
            let packed = (*slot).sync_packed;
            slot.write_bytes(0, 1);
            core::ptr::addr_of_mut!((*slot).kind).write(target.kind);
            core::ptr::addr_of_mut!((*slot).sync_bits).write(target.sync_bits);
            core::ptr::addr_of_mut!((*slot).sync_packed).write(packed);
            core::ptr::addr_of_mut!((*slot).seed).write(target.seed);
            core::ptr::addr_of_mut!((*slot).max_bit_errors).write(target.max_bit_errors);
            core::ptr::addr_of_mut!((*slot).label).write(target.label);
            core::ptr::addr_of_mut!((*slot).has_connect_config).write(target.has_connect_config);
            core::ptr::addr_of_mut!((*slot).auto_white_seed).write(target.auto_white_seed);
            let cfg = core::ptr::addr_of_mut!((*slot).connect_config);
            core::ptr::addr_of_mut!((*cfg).lid).write(target.connect_config.lid);
            core::ptr::addr_of_mut!((*cfg).white_seed).write(target.connect_config.white_seed);
            core::ptr::addr_of_mut!((*cfg).crc_type).write(target.connect_config.crc_type);
            core::ptr::addr_of_mut!((*cfg).crc_init).write(target.connect_config.crc_init);
            core::ptr::addr_of_mut!((*cfg).max_payload_bytes)
                .write(target.connect_config.max_payload_bytes);
        }
    }
    result
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_add_broadcast_target(
    ch: *mut Channel,
    seed: u8,
    errors: i32,
) -> i32 {
    let mut target = Target {
        kind: 0,
        seed,
        max_bit_errors: errors,
        label: c"broadcast".as_ptr(),
        ..Target::default()
    };
    frame::u32_to_bits(frame::BROADCAST_SYNC, &mut target.sync_bits);
    unsafe { sle_demod_add_target(ch, &target) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_add_connect_target(
    ch: *mut Channel,
    lid: u32,
    errors: i32,
) -> i32 {
    if lid > 0xffffff {
        return -1;
    }
    let target = Target {
        kind: 1,
        sync_bits: frame::sync(lid),
        max_bit_errors: errors,
        label: c"connect".as_ptr(),
        ..Target::default()
    };
    unsafe { sle_demod_add_target(ch, &target) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_add_connect_config_target(
    ch: *mut Channel,
    config: *const Config,
    errors: i32,
) -> i32 {
    let Some(config) = (unsafe { config.as_ref() }) else {
        return -1;
    };
    if config.validate() != Status::Ok {
        return -1;
    }
    let target = Target {
        kind: 1,
        sync_bits: frame::sync(config.lid),
        max_bit_errors: errors,
        label: c"connect-configured".as_ptr(),
        has_connect_config: 1,
        connect_config: *config,
        ..Target::default()
    };
    unsafe { sle_demod_add_target(ch, &target) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_channel_finish(ch: *mut Channel) -> u64 {
    if ch.is_null() {
        return 0;
    }
    let cb = unsafe { (*ch).cb };
    let user = unsafe { (*ch).cb_user };
    unsafe {
        (*ch).finish(&mut |f| {
            if let Some(cb) = cb {
                cb(f, user);
            }
        })
    }
}
unsafe fn process(
    ch: *mut Channel,
    iq: *const i16,
    n: usize,
    base: u64,
    neon: Option<FirKernel>,
) -> i32 {
    if ch.is_null()
        || !(1..=16).contains(&unsafe { (*ch).sps })
        || (n != 0 && iq.is_null())
        || n > usize::MAX / 2
        || n as u64 > u64::MAX - base
    {
        return -1;
    }
    if n == 0 {
        return 0;
    }
    let cb = unsafe { (*ch).cb };
    let user = unsafe { (*ch).cb_user };
    unsafe {
        (*ch).process(
            slice::from_raw_parts(iq, n * 2),
            base,
            &MATH,
            neon,
            &mut |f| {
                if let Some(cb) = cb {
                    cb(f, user);
                }
            },
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_channel_process(
    ch: *mut Channel,
    iq: *const i16,
    n: usize,
    base: u64,
) -> i32 {
    unsafe { process(ch, iq, n, base, None) }
}
#[cfg(target_arch = "arm")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_demod_channel_process_neon(
    ch: *mut Channel,
    iq: *const i16,
    n: usize,
    base: u64,
) -> i32 {
    unsafe { process(ch, iq, n, base, Some(neon_mac)) }
}
