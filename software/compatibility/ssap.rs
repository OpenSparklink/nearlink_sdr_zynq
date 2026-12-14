// SPDX-License-Identifier: AGPL-3.0-only

//! C ABI for SSAP. Non-null pointers must name valid, aligned allocations of
//! the supplied length/type; output storage is exclusive and does not overlap
//! inputs. Parsed pointer fields borrow the input until the caller releases it.
use core::{ptr, slice};
use sle_host::ssap::{self, Codec, Error, *};

unsafe fn bytes<'a>(p: *const u8, n: usize) -> Option<&'a [u8]> {
    if n == 0 {
        Some(&[])
    } else if p.is_null() || n > isize::MAX as usize {
        None
    } else {
        Some(unsafe { slice::from_raw_parts(p, n) })
    }
}
unsafe fn output<'a>(p: *mut u8, n: usize) -> Option<&'a mut [u8]> {
    if n == 0 {
        Some(&mut [])
    } else if p.is_null() || n > isize::MAX as usize {
        None
    } else {
        Some(unsafe { slice::from_raw_parts_mut(p, n) })
    }
}
unsafe fn encode<T: Codec>(mode: u8, input: *const T, out: *mut u8, cap: usize) -> usize {
    let Some(v) = (unsafe { input.as_ref() }) else {
        return 0;
    };
    let (p, n) = v.payload();
    let Some(data) = (unsafe { bytes(p, n) }) else {
        return 0;
    };
    let Some(out) = (unsafe { output(out, cap) }) else {
        return 0;
    };
    v.encode(mode, data, out).unwrap_or(0)
}
unsafe fn decode<T: Codec>(
    mode: u8,
    p: *const u8,
    n: usize,
    out: *mut T,
    consumed: *mut usize,
) -> i32 {
    if out.is_null() {
        return Error::Range as i32;
    }
    let Some(data) = (unsafe { bytes(p, n) }) else {
        return Error::Truncated as i32;
    };
    match T::decode(mode, data) {
        Ok((value, n)) => {
            unsafe {
                out.write(value);
                if !consumed.is_null() {
                    consumed.write(n);
                }
            }
            0
        }
        Err(error) => error as i32,
    }
}
macro_rules! plain {
    ($ty:ty,$build:ident,$parse:ident) => {
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $build(input: *const $ty, out: *mut u8, cap: usize) -> usize {
            unsafe { encode(0, input, out, cap) }
        }
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $parse(p: *const u8, n: usize, out: *mut $ty) -> i32 {
            unsafe { decode(0, p, n, out, ptr::null_mut()) }
        }
    };
}
macro_rules! mode {
    ($ty:ty,$build:ident,$parse:ident) => {
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $build(
            op: u8,
            input: *const $ty,
            out: *mut u8,
            cap: usize,
        ) -> usize {
            unsafe { encode(op, input, out, cap) }
        }
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $parse(op: u8, p: *const u8, n: usize, out: *mut $ty) -> i32 {
            unsafe { decode(op, p, n, out, ptr::null_mut()) }
        }
    };
}
macro_rules! item {
    ($ty:ty,$build:ident,$parse:ident) => {
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $build(
            input: *const $ty,
            standard: i32,
            out: *mut u8,
            cap: usize,
        ) -> usize {
            unsafe { encode(u8::from(standard != 0), input, out, cap) }
        }
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $parse(
            p: *const u8,
            n: usize,
            standard: i32,
            out: *mut $ty,
            consumed: *mut usize,
        ) -> i32 {
            unsafe { decode(u8::from(standard != 0), p, n, out, consumed) }
        }
    };
}
plain!(ErrorRsp, sle_ssap_error_rsp_build, sle_ssap_error_rsp_parse);
mode!(
    FindStructureReq,
    sle_ssap_find_structure_req_build,
    sle_ssap_find_structure_req_parse
);
mode!(
    FindStructureRsp,
    sle_ssap_find_structure_rsp_build,
    sle_ssap_find_structure_rsp_parse
);
item!(
    FindStructureItem,
    sle_ssap_find_structure_item_build,
    sle_ssap_find_structure_item_parse
);
item!(
    FindPropertyItem,
    sle_ssap_find_property_item_build,
    sle_ssap_find_property_item_parse
);
plain!(ReadReq, sle_ssap_read_req_build, sle_ssap_read_req_parse);
plain!(ReadRsp, sle_ssap_read_rsp_build, sle_ssap_read_rsp_parse);
plain!(
    ReadByUuidReq,
    sle_ssap_read_by_uuid_req_build,
    sle_ssap_read_by_uuid_req_parse
);
plain!(
    ReadByUuidRsp,
    sle_ssap_read_by_uuid_rsp_build,
    sle_ssap_read_by_uuid_rsp_parse
);
mode!(Write, sle_ssap_write_build, sle_ssap_write_parse);
plain!(WriteRsp, sle_ssap_write_rsp_build, sle_ssap_write_rsp_parse);
mode!(Value, sle_ssap_value_build, sle_ssap_value_parse);
plain!(ValueAck, sle_ssap_value_ack_build, sle_ssap_value_ack_parse);
mode!(
    CallMethod,
    sle_ssap_call_method_build,
    sle_ssap_call_method_parse
);
plain!(
    CallMethodRsp,
    sle_ssap_call_method_rsp_build,
    sle_ssap_call_method_rsp_parse
);
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_exchange_info_build(
    op: u8,
    input: *const ExchangeInfo,
    out: *mut u8,
    cap: usize,
) -> usize {
    unsafe { encode(op, input, out, cap) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_exchange_info_parse(
    p: *const u8,
    n: usize,
    out: *mut ExchangeInfo,
) -> i32 {
    unsafe { decode(0, p, n, out, ptr::null_mut()) }
}

#[unsafe(no_mangle)]
pub static sle_ssap_vendor_base_uuid: [u8; 16] = ssap::VENDOR_UUID;
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_uuid16(value: u16, out: *mut Uuid) {
    unsafe {
        out.write(Uuid::standard(value));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_uuid128(base: *const u8, value: u16, out: *mut Uuid) {
    let base = unsafe { &*base.cast::<[u8; 16]>() };
    unsafe {
        out.write(Uuid::custom(base, value));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_uuid128_vendor(value: u16, out: *mut Uuid) {
    unsafe {
        out.write(Uuid::custom(&ssap::VENDOR_UUID, value));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_uuid128_std_part(input: *const Uuid) -> u16 {
    unsafe { (*input).standard_part() }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_uuid_equal(a: *const Uuid, b: *const Uuid) -> i32 {
    i32::from(unsafe { (*a).equals(&*b) })
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_ssap_opcode_is_frag_capable(op: u8) -> i32 {
    i32::from(ssap::frag_capable(op))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_is_frag_pkt(p: *const u8, n: usize) -> i32 {
    i32::from(unsafe { bytes(p, n) }.is_some_and(ssap::is_fragment))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_reassem_init(
    ctx: *mut ReassemCtx,
    buf: *mut u8,
    cap: usize,
    mtu: u32,
) {
    unsafe {
        ctx.write(ReassemCtx {
            buf,
            cap,
            mtu,
            ..ReassemCtx::default()
        });
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_reassem_reset(ctx: *mut ReassemCtx) {
    unsafe {
        (*ctx).reset();
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_reassem_feed(
    ctx: *mut ReassemCtx,
    p: *const u8,
    n: usize,
    out_len: *mut usize,
) -> u32 {
    let Some(ctx) = (unsafe { ctx.as_mut() }) else {
        return 2;
    };
    let Some(pdu) = (unsafe { bytes(p, n) }) else {
        return 2;
    };
    let Some(buf) = (unsafe { output(ctx.buf, ctx.cap) }) else {
        ctx.reset();
        return 2;
    };
    let result = ctx.feed(buf, pdu);
    if result == 1 && !out_len.is_null() {
        unsafe {
            out_len.write(ctx.len);
        }
    }
    result
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_ssap_frag_count(n: usize, mtu: usize) -> usize {
    ssap::frag_count(n, mtu)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ssap_frag_build(
    op: u8,
    ctrl: u8,
    p: *const u8,
    n: usize,
    mtu: usize,
    index: usize,
    out: *mut u8,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    let Some(data) = (unsafe { bytes(p, n) }) else {
        return Error::Range as i32;
    };
    let Some(out) = (unsafe { output(out, cap) }) else {
        return Error::Capacity as i32;
    };
    match ssap::frag_build(op, ctrl, data, mtu, index, out) {
        Ok(n) => {
            if !out_len.is_null() {
                unsafe {
                    out_len.write(n);
                }
            }
            0
        }
        Err(error) => error as i32,
    }
}
