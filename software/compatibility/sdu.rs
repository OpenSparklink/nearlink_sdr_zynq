// SPDX-License-Identifier: AGPL-3.0-only

//! Pointer validity, sizes, exclusive receiver ownership and callback lifetime
//! are the contracts in sle_sdu.h. No receiver reentry or overlapping buffers.
use core::{ffi::c_void, slice};
use sle_controller::sdu::{Error, Receiver, fragment};

type Deliver = unsafe extern "C" fn(*mut c_void, *const u8, usize, u32);

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_sdu_rx_init(receiver: *mut Receiver, limit: usize) {
    if !receiver.is_null() {
        // init accepts uninitialized C storage; do not create a reference first.
        unsafe { receiver.write(Receiver::new(limit)) };
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_sdu_rx_feed(
    receiver: *mut Receiver,
    pdu: *const u8,
    len: usize,
    deliver: Option<Deliver>,
    ctx: *mut c_void,
) -> i32 {
    let Some(receiver) = (unsafe { receiver.as_mut() }) else {
        return Error::Invalid as i32;
    };
    if pdu.is_null() || len == 0 || len > isize::MAX as usize || deliver.is_none() {
        receiver.reset();
        return Error::Invalid as i32;
    }
    let callback = deliver.unwrap();
    let pdu = unsafe { slice::from_raw_parts(pdu, len) };
    receiver
        .feed(pdu, |data, fragments| unsafe {
            callback(ctx, data.as_ptr(), data.len(), fragments);
        })
        .map_or_else(|error| error as i32, |()| 0)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_sdu_tx_fragment(
    sdu: *const u8,
    len: usize,
    offset: *mut usize,
    max_data: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if sdu.is_null()
        || offset.is_null()
        || out.is_null()
        || len > sle_controller::sdu::MAX
        || cap > isize::MAX as usize
    {
        return 0;
    }
    unsafe {
        fragment(
            slice::from_raw_parts(sdu, len),
            &mut *offset,
            max_data,
            slice::from_raw_parts_mut(out, cap),
        )
    }
}
