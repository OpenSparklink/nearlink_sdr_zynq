// SPDX-License-Identifier: AGPL-3.0-only

//! Decoder for saved PL receive records.
use a::{
    sle_pl_io_error as Error, sle_pl_io_error_SLE_PL_IO_CRC as CRC,
    sle_pl_io_error_SLE_PL_IO_EPOCH as EPOCH, sle_pl_io_error_SLE_PL_IO_GAP as GAP,
    sle_pl_io_error_SLE_PL_IO_HEADER as HEADER, sle_pl_io_error_SLE_PL_IO_RANGE as RANGE,
    sle_pl_io_error_SLE_PL_IO_SEQUENCE as SEQUENCE,
};
use core::{
    ffi::{c_char, c_uint, c_ulong},
    slice,
};
use sle_crypto::runtime_abi as a;

const BYTES: usize = a::SLE_PL_IO_RECORD_BYTES as usize;
const SAMPLES: u64 = a::SLE_PL_IO_SAMPLES as u64;

unsafe extern "C" {
    // zlib 1.3.2 is selected by the existing scanner and benchmark link rules.
    fn crc32(crc: c_ulong, data: *const u8, len: c_uint) -> c_ulong;
}

fn le32(p: &[u8; BYTES], at: usize) -> u32 {
    u32::from_le_bytes(p[at..][..4].try_into().unwrap())
}
fn le64(p: &[u8; BYTES], at: usize) -> u64 {
    u64::from_le_bytes(p[at..][..8].try_into().unwrap())
}
fn record_crc(p: &[u8; BYTES]) -> u32 {
    // The checksum field is four virtual zero bytes.
    unsafe {
        let crc = crc32(0, p.as_ptr(), 56);
        let crc = crc32(crc, [0u8; 4].as_ptr(), 4);
        crc32(crc, p.as_ptr().add(60), (BYTES - 60) as u32) as u32
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_record_init(s: *mut a::sle_pl_io_record_state, epoch: u64) {
    unsafe {
        s.write(a::sle_pl_io_record_state {
            epoch,
            error: if epoch == 0 { EPOCH } else { 0 },
            ..Default::default()
        });
    }
}

fn decode(s: &mut a::sle_pl_io_record_state, p: &[u8; BYTES], iq: &mut [i16]) -> Result<(), Error> {
    let flags = le32(p, 12);
    if le32(p, 0) != 0x3058_5248
        || le32(p, 4) != 0x0040_8003
        || le32(p, 8) as usize != BYTES
        || !matches!(flags, 5 | 7)
        || u64::from(le32(p, 48)) != SAMPLES
    {
        return Err(HEADER);
    }
    if record_crc(p) != le32(p, 56) {
        return Err(CRC);
    }
    let m = a::sle_pl_io_meta {
        epoch: le64(p, 16),
        sequence: le64(p, 24),
        first: le64(p, 32),
        last: le64(p, 40),
        flags,
        base: u64::from(le32(p, 52)) | (u64::from(le32(p, 60)) << 32),
    };
    s.last = m;
    if m.epoch != s.epoch {
        return Err(EPOCH);
    }
    if m.base >= u64::MAX - m.last
        || (s.records != 0 && m.base != s.base)
        || m.first > i64::MAX as u64 - SAMPLES
        || m.sequence.checked_mul(SAMPLES) != Some(m.first)
        || m.last != m.first + SAMPLES - 1
    {
        return Err(RANGE);
    }
    if m.sequence < s.next_sequence {
        return Err(SEQUENCE);
    }
    let gap = m.sequence > s.next_sequence;
    if (m.flags & 2 != 0) != gap {
        return Err(HEADER);
    }
    if gap && (s.allow_initial_prefix == 0 || s.records != 0) {
        return Err(GAP);
    }

    for (dst, src) in iq.iter_mut().zip(p[64..].as_chunks::<2>().0) {
        *dst = i16::from_le_bytes(*src);
    }
    if s.records == 0 {
        s.initial_sequence = m.sequence;
        s.initial_first = m.first;
    }
    s.base = m.base;
    s.next_sequence = m.sequence + 1;
    s.records += 1;
    Ok(())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_record_decode(
    s: *mut a::sle_pl_io_record_state,
    data: *const u8,
    bytes: usize,
    iq: *mut i16,
) -> i32 {
    let Some(s) = (unsafe { s.as_mut() }) else {
        return -1;
    };
    if s.error != 0 {
        return -1;
    }
    let result = if data.is_null() || iq.is_null() || bytes != BYTES {
        Err(HEADER)
    } else {
        // The caller owns separate record and IQ buffers; only publish IQ after validation.
        unsafe {
            decode(
                s,
                &*data.cast::<[u8; BYTES]>(),
                slice::from_raw_parts_mut(iq, SAMPLES as usize * 2),
            )
        }
    };
    match result {
        Ok(()) => 0,
        Err(err) => {
            s.error = err;
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn sle_pl_io_error_name(error: Error) -> *const c_char {
    [
        c"ok",
        c"record_header",
        c"record_crc",
        c"epoch",
        c"sequence",
        c"transport_gap",
        c"sample_range",
        c"io",
        c"profile",
        c"state",
        c"dma",
    ]
    .get(error as usize)
    .copied()
    .unwrap_or(c"unknown")
    .as_ptr()
}
