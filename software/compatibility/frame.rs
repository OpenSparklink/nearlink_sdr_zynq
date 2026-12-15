// SPDX-License-Identifier: AGPL-3.0-only

//! C ABI for the safe frame codec. Output objects are initialized before borrowing.
use core::slice;
use sle_controller::frame::{self, Config, ConnectHeader, Frame, Status};

unsafe fn input<'a>(p: *const u8, n: usize) -> &'a [u8] {
    if n == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(p, n) }
    }
}
unsafe fn output<'a>(p: *mut u8, n: usize) -> &'a mut [u8] {
    if n == 0 {
        return &mut [];
    }
    unsafe {
        p.write_bytes(0, n);
        slice::from_raw_parts_mut(p, n)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_crc_bits(
    p: *const u8,
    n: usize,
    width: u32,
    poly: u32,
    init: u32,
) -> u32 {
    frame::crc(unsafe { input(p, n) }, width, poly, init)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_crc_to_bits(state: u32, width: u32, out: *mut u8) {
    frame::crc_bits(state, unsafe { output(out, width as usize) });
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_whitening_bits(out: *mut u8, count: usize, seed: u8) {
    frame::whitening(unsafe { output(out, count) }, seed);
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_xor_bits(out: *mut u8, a: *const u8, b: *const u8, n: usize) {
    // This API explicitly permits out to alias either input.
    for i in 0..n {
        unsafe { out.add(i).write((a.add(i).read() ^ b.add(i).read()) & 1) };
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_bits_to_u32_lsb(p: *const u8, n: usize) -> u32 {
    frame::bits_to_u32(unsafe { input(p, n.min(32)) })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_u32_to_bits_lsb(value: u32, width: u32, out: *mut u8) {
    frame::u32_to_bits(value, unsafe { output(out, width as usize) });
}

// Byte i and its eight bits start at offsets i and 8*i. When buffers overlap,
// pack outwards from the crossing point so no write destroys unread input.
// Expansion uses the reverse order. Stage one byte to avoid aliasing slices.
fn pack_order(
    bytes: *const u8,
    bits: *const u8,
    n: usize,
) -> impl DoubleEndedIterator<Item = usize> {
    let split = (bytes.addr().saturating_sub(bits.addr()) / 7).min(n);
    (split..n).chain((0..split).rev())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_bytes_to_bits_lsb(bytes: *const u8, n: usize, bits: *mut u8) {
    for i in pack_order(bytes, bits, n).rev() {
        unsafe {
            let byte = bytes.add(i).read();
            frame::bytes_to_bits(&[byte], output(bits.add(i * 8), 8));
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_bits_to_bytes_lsb(bits: *const u8, n: usize, bytes: *mut u8) {
    for i in pack_order(bytes, bits, n) {
        let mut byte = [0];
        unsafe {
            frame::bits_to_bytes(input(bits.add(i * 8), 8), &mut byte);
            bytes.add(i).write(byte[0]);
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_sync_from_lid(lid: u32, out: *mut u8) {
    unsafe {
        out.cast::<[u8; 32]>().write(frame::sync(lid));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_sync_check_window(w: *const [u8; 32], lid: *mut u32) -> i32 {
    if let Some(value) = frame::check_sync(unsafe { &*w }) {
        if !lid.is_null() {
            unsafe {
                lid.write(value);
            }
        }
        1
    } else {
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_connect_config_validate(config: *const Config) -> Status {
    unsafe { config.as_ref() }.map_or(Status::BadConfig, Config::validate)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_encode_broadcast(
    out: *mut u8,
    payload: *const u8,
    n: usize,
    seed: u8,
    broadcast: u8,
    packet: u8,
    reserved: u8,
) -> usize {
    if n > 255 {
        return 0;
    }
    frame::encode_broadcast(
        unsafe { input(payload, n) },
        seed,
        broadcast,
        packet,
        reserved,
        unsafe { output(out, 88 + n * 8) },
    )
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_decode_broadcast(
    bits: *const u8,
    avail: usize,
    seed: u8,
    sync: *const [u8; 32],
    out: *mut Frame,
) -> Status {
    let mut value = Frame::default();
    let status = frame::decode_broadcast(
        unsafe { input(bits, avail) },
        seed,
        unsafe { &*sync },
        &mut value,
    );
    unsafe {
        out.write(value);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_decode_connect(
    bits: *const u8,
    avail: usize,
    sync: *const [u8; 32],
    out: *mut Frame,
) -> Status {
    let mut value = Frame::default();
    let status =
        frame::decode_connect(unsafe { input(bits, avail) }, unsafe { &*sync }, &mut value);
    unsafe {
        out.write(value);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_decode_connect_config(
    bits: *const u8,
    avail: usize,
    config: *const Config,
    out: *mut Frame,
) -> Status {
    if bits.is_null() || out.is_null() {
        return Status::BadConfig;
    }
    let Some(config) = (unsafe { config.as_ref() }) else {
        return Status::BadConfig;
    };
    if config.validate() == Status::BadConfig {
        return Status::BadConfig;
    }
    let mut value = Frame::default();
    let status = frame::decode_connect_config(unsafe { input(bits, avail) }, config, &mut value);
    unsafe {
        out.write(value);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_encode_connect_config(
    out: *mut u8,
    capacity: usize,
    payload: *const u8,
    n: usize,
    config: *const Config,
    packet: u8,
    empty: u8,
    sn: u8,
    nesn: u8,
    flow: u8,
    management: u8,
    reserved: u8,
) -> usize {
    if out.is_null() || (n != 0 && payload.is_null()) {
        return 0;
    }
    let Some(config) = (unsafe { config.as_ref() }) else {
        return 0;
    };
    let header = ConnectHeader {
        packet,
        empty,
        sn,
        nesn,
        flow,
        management,
        reserved,
    };
    let Some(needed) = frame::connect_length(n, config, &header) else {
        return 0;
    };
    if capacity < needed {
        return 0;
    }
    frame::encode_connect(unsafe { input(payload, n) }, config, &header, unsafe {
        output(out, needed)
    })
}
