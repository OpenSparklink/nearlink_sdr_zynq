// SPDX-License-Identifier: AGPL-3.0-only

#![no_std]
#![forbid(unsafe_code)]

pub mod terminal;

pub fn maintained(
    first: i64,
    last: i64,
    now: i64,
    hold: i64,
    supervision: i64,
    fresh: i64,
) -> bool {
    first >= 0
        && last > first
        && now >= last
        && hold > supervision
        && supervision > 0
        && fresh > 0
        && fresh < supervision
        && last - first >= hold
        && now - last <= fresh
}

pub fn result_name(result: i32) -> &'static core::ffi::CStr {
    const NAMES: [&core::ffi::CStr; 13] = [
        c"ok",
        c"ignore",
        c"bad_frame",
        c"identity",
        c"rejected",
        c"late",
        c"range",
        c"no_calibration",
        c"offset_jump",
        c"timeout",
        c"busy",
        c"overlap",
        c"cancelled",
    ];
    usize::try_from(result)
        .ok()
        .and_then(|i| NAMES.get(i).copied())
        .unwrap_or(c"unknown")
}
