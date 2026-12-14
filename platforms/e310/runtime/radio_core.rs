// SPDX-License-Identifier: AGPL-3.0-only

//! Access timing budgets and measured TX/RX calibration.
use core::ptr;
use sle_crypto::engine_abi as a;

#[unsafe(no_mangle)]
pub extern "C" fn radio_access_lead_for_config(block: u32, depth: u32) -> i64 {
    2300 * 4
        + i64::from(depth) * i64::from(block)
        + i64::from(block / 2)
        + crate::wave::radio_sync_in_wave()
        - 40
}
#[unsafe(no_mangle)]
pub extern "C" fn radio_access_response_lead_for_block(retune: i32, block: u32) -> i64 {
    (if retune != 0 { 2300 * 4 } else { 0 })
        + (512 + 2300 + 100) * 4
        + i64::from(block)
        + i64::from(a::RADIO_REPLY_TOL)
        + 40
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_cal_clear(c: *mut a::radio_cal) {
    unsafe {
        ptr::write_bytes(c, 0, 1);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_cal_observe(c: *mut a::radio_cal, tx: i64, rx: i64) -> i32 {
    unsafe {
        if c.is_null() || tx < 0 || rx < 0 {
            return 6;
        }
        let off = rx - tx;
        if off.unsigned_abs() > 800000 {
            radio_cal_clear(c);
            return 6;
        }
        if (*c).count != 0 && (off - (*c).offset).unsigned_abs() > 8 {
            radio_cal_clear(c);
            return 8;
        }
        if (*c).count == 0 {
            (*c).offset = off;
        }
        if (*c).count < 3 {
            (*c).count += 1;
        }
        (*c).valid = i32::from((*c).count == 3);
        (*c).last_sample = rx;
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_cal_fresh(c: *const a::radio_cal, now: i64, ttl: i64) -> i32 {
    unsafe {
        i32::from(
            !c.is_null()
                && (*c).valid != 0
                && now >= (*c).last_sample
                && now - (*c).last_sample <= ttl,
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_tx_index(
    c: *const a::radio_cal,
    rx: i64,
    head: i64,
    start: *mut i64,
) -> i32 {
    unsafe {
        if c.is_null() || (*c).valid == 0 {
            return 7;
        }
        if start.is_null()
            || !(0..=i64::MAX / 2).contains(&rx)
            || !(-4000000..=4000000).contains(&(*c).offset)
            || head < 0
        {
            return 6;
        }
        *start = rx - (*c).offset - crate::wave::radio_sync_in_wave();
        if *start < head { 5 } else { 0 }
    }
}
