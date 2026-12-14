// SPDX-License-Identifier: AGPL-3.0-only

//! OBJECTS/RETAINED transport and receipt validation against the UAPI.
use core::{
    ffi::{c_ulong, c_void},
    ptr, slice,
};
use sle_crypto::pl_abi as a;

use crate::pl_radio::cmd;
use crate::pl_retained_frame::same_ref;
use crate::pl_transport_event::header;

const PROTO: i32 = -(a::EPROTO as i32);
const INVALID: i32 = -(a::EINVAL as i32);

// The wire structs have explicit reserved fields and no implicit padding.
const _: () = {
    assert!(size_of::<a::slio_header>() == 64);
    assert!(size_of::<a::slio_result>() == 256);
};
pub(super) fn result_bytes(v: &a::slio_result) -> &[u8] {
    unsafe {
        slice::from_raw_parts(
            (v as *const a::slio_result).cast(),
            size_of::<a::slio_result>(),
        )
    }
}

pub(super) fn same_header(a: &a::slio_header, b: &a::slio_header) -> bool {
    unsafe {
        let bytes = |x: *const a::slio_header| {
            slice::from_raw_parts(x.cast::<u8>(), size_of::<a::slio_header>())
        };
        bytes(a) == bytes(b)
    }
}

fn result_ref(id: u64) -> a::slio_ref {
    a::slio_ref {
        id,
        kind: (a::SLIO_RESULT as u16).to_le(),
        ..Default::default()
    }
}

fn control(b: &mut a::sle_io_backend, op: u32, target: a::slio_ref) -> a::slio_control {
    let mut c = a::slio_control {
        h: header(b, a::SLIO_CONTROL, size_of::<a::slio_control>(), 0),
        opcode: op.to_le(),
        target,
        ..Default::default()
    };
    if matches!(
        op,
        a::SLIO_FETCH_RESULT | a::SLIO_FETCH_OBJECT | a::SLIO_QUERY_COMMAND | a::SLIO_FETCH_STOP
    ) {
        b.command = b.command.wrapping_sub(1);
        c.h.command_id = 0;
    } else {
        c.h.object_id = target.id;
        c.h.object_gen = target.generation;
    }
    c
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_header(
    b: *mut a::sle_io_backend,
    kind: u32,
    bytes: u32,
    id: u64,
) -> a::slio_header {
    unsafe { header(&mut *b, kind, bytes as usize, id) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_control(
    b: *mut a::sle_io_backend,
    op: u32,
    target: a::slio_ref,
) -> a::slio_control {
    unsafe { control(&mut *b, op, target) }
}

fn xfer(object: *mut c_void, bytes: u32, retained: bool) -> a::slio_xfer {
    a::slio_xfer {
        size: size_of::<a::slio_xfer>() as u32,
        abi_major: a::SLIO_ABI_MAJOR as u16,
        abi_minor: if retained {
            a::SLIO_ABI_MINOR_RETAINED
        } else {
            a::SLIO_ABI_MINOR
        } as u16,
        buffer_bytes: bytes,
        user_address: object.addr() as u64,
        ..Default::default()
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_transfer(
    fd: i32,
    request: c_ulong,
    object: *mut c_void,
    bytes: u32,
    b: *mut a::sle_io_backend,
) -> i32 {
    unsafe {
        let retained = (*b).retained != 0;
        let mut x = xfer(object, bytes, retained);
        let rc = cmd(fd, request, &mut x);
        if rc != 0 {
            return rc;
        }
        if request == a::IOC_SLE_IO_INFO {
            return if x.returned_bytes == bytes { 0 } else { PROTO };
        }
        if x.returned_bytes == 0 {
            if retained && request == a::IOC_SLE_IO_EXEC {
                if (bytes as usize) < size_of::<a::slio_header>() {
                    return PROTO;
                }
                let h = &*object.cast::<a::slio_header>();
                let kind = u32::from(u16::from_le(h.kind));
                if matches!(kind, a::SLIO_CONTEXT | a::SLIO_SECURITY | a::SLIO_FRAME) {
                    if (bytes as usize) < size_of::<a::slio_frame>()
                        || (kind == a::SLIO_CONTEXT
                            && ![
                                size_of::<a::slio_context>(),
                                size_of::<a::slio_context_resume>(),
                            ]
                            .contains(&(bytes as usize)))
                    {
                        return PROTO;
                    }
                    let context = match kind {
                        a::SLIO_CONTEXT => a::slio_ref {
                            id: h.object_id,
                            generation: h.object_gen,
                            kind: (a::SLIO_CONTEXT as u16).to_le(),
                            reserved: 0,
                        },
                        a::SLIO_SECURITY => a::slio_ref::default(),
                        _ => (*object.cast::<a::slio_frame>()).context_ref,
                    };
                    return sle_io_retained_settle_ordinary(fd, b, h, &context);
                }
            }
            return 0;
        }
        if x.returned_bytes as usize != size_of::<a::slio_reject>() || x.returned_bytes > bytes {
            return PROTO;
        }
        // The returned voucher overlays the caller's original object.
        (*b).reject = ptr::read_unaligned(object.cast::<a::slio_reject>());
        match u32::from_le((*b).reject.reason) {
            a::SLIO_REASON_NO_CREDIT if retained => {
                (*b).no_credit += 1;
                -(a::ENOBUFS as i32)
            }
            a::SLIO_REASON_NO_CREDIT | a::SLIO_REASON_NOT_READY => -(a::EBUSY as i32),
            a::SLIO_REASON_STALE_ID
            | a::SLIO_REASON_ID_CONFLICT
            | a::SLIO_REASON_CONTEXT_MISMATCH => -(a::ESTALE as i32),
            a::SLIO_REASON_UNSUPPORTED => -(a::EOPNOTSUPP as i32),
            _ => INVALID,
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_fetch_request(
    fd: i32,
    c: *const a::slio_control,
    out: *mut c_void,
    capacity: u32,
) -> i32 {
    unsafe {
        if (capacity as usize) < size_of::<a::slio_control>() {
            return INVALID;
        }
        ptr::copy_nonoverlapping(
            c.cast::<u8>(),
            out.cast::<u8>(),
            size_of::<a::slio_control>(),
        );
        let mut x = xfer(out, capacity, true);
        let rc = cmd(fd, a::IOC_SLE_IO_FETCH, &mut x);
        if rc != 0 {
            return rc;
        }
        if x.returned_bytes <= capacity {
            x.returned_bytes as i32
        } else {
            PROTO
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_fetch(
    fd: i32,
    b: *mut a::sle_io_backend,
    op: u32,
    target: a::slio_ref,
    out: *mut c_void,
    capacity: u32,
) -> i32 {
    unsafe {
        let c = control(&mut *b, op, target);
        sle_io_retained_fetch_request(fd, &c, out, capacity)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_dispose(
    fd: i32,
    b: *mut a::sle_io_backend,
    op: u32,
    target: a::slio_ref,
) -> i32 {
    unsafe {
        if (*b).disposal.h.command_id == 0 {
            if (*b).command == u64::MAX {
                return -(a::EOVERFLOW as i32);
            }
            (*b).disposal = control(&mut *b, op, target);
        } else if u32::from_le((*b).disposal.opcode) != op
            || !same_ref(&(*b).disposal.target, &target)
        {
            return -(a::EINPROGRESS as i32);
        }
        let mut c = (*b).disposal;
        let rc = sle_io_transfer(
            fd,
            a::IOC_SLE_IO_EXEC,
            (&raw mut c).cast(),
            size_of::<a::slio_control>() as u32,
            b,
        );
        if rc == 0 {
            (*b).disposal = Default::default();
        }
        rc
    }
}

fn ordinary_valid(
    r: &a::slio_result,
    identity: &a::slio_header,
    context: &a::slio_ref,
    bytes: u32,
) -> bool {
    let expected = a::slio_result {
        h: a::slio_header {
            kind: (a::SLIO_RESULT as u16).to_le(),
            bytes: (size_of::<a::slio_result>() as u32).to_le(),
            ..*identity
        },
        result_id: r.result_id,
        context_ref: *context,
        result_kind: (a::SLIO_RESULT_COMMAND as u16).to_le(),
        ..Default::default()
    };
    bytes as usize == size_of::<a::slio_result>()
        && r.result_id != 0
        && result_bytes(r) == result_bytes(&expected)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_ordinary_valid(
    r: *const a::slio_result,
    identity: *const a::slio_header,
    context: *const a::slio_ref,
    bytes: u32,
) -> i32 {
    unsafe { i32::from(ordinary_valid(&*r, &*identity, &*context, bytes)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_settle_ordinary(
    fd: i32,
    b: *mut a::sle_io_backend,
    identity: *const a::slio_header,
    context: *const a::slio_ref,
) -> i32 {
    unsafe {
        let mut c = control(&mut *b, a::SLIO_QUERY_COMMAND, a::slio_ref::default());
        c.argument = (*identity).command_id;
        let bytes = sle_io_retained_fetch_request(
            fd,
            &c,
            (&raw mut (*b).ordinary).cast(),
            size_of::<a::slio_result>() as u32,
        );
        if bytes < 0 {
            return bytes;
        }
        let result = &(*b).ordinary;
        if !ordinary_valid(result, &*identity, &*context, bytes as u32) {
            return if u32::from(u16::from_le(result.result_kind)) == a::SLIO_RESULT_FAULT {
                -(a::EIO as i32)
            } else {
                PROTO
            };
        }
        sle_io_retained_dispose(fd, b, a::SLIO_ACK_RESULT, result_ref(result.result_id))
    }
}

/// A failed duplicate can accompany a silent LMAC EVENT. The driver
/// publishes no FRAME, sequence, MIC, ACK or counter update in that case.
/// Call only after ordinary session/epoch/event validation.
pub(crate) fn discarded_duplicate(r: &a::slio_result) -> bool {
    let pass = a::SLIO_CHECK_PASS as u8;
    let expected = a::slio_result {
        h: r.h,
        context_ref: r.context_ref,
        result_id: r.result_id,
        result_kind: (a::SLIO_RESULT_RX as u16).to_le(),
        status: (a::SLIO_FAILED as u16).to_le(),
        reason: a::SLIO_REASON_DUPLICATE.to_le(),
        crc_state: pass | (pass << 4),
        ..Default::default()
    };
    result_bytes(&expected) == result_bytes(r)
}

fn producer_valid(r: &a::slio_result) -> bool {
    match u32::from_le(r.producer) {
        0 => true,
        a::SLIO_PRODUCER_DRIVER => {
            let expected = a::slio_result {
                h: r.h,
                result_id: r.result_id,
                context_ref: r.context_ref,
                result_kind: r.result_kind,
                status: (a::SLIO_UNKNOWN as u16).to_le(),
                reason: r.reason,
                producer: a::SLIO_PRODUCER_DRIVER.to_le(),
                ..Default::default()
            };
            (a::SLIO_REASON_CLOCK_FAULT..=a::SLIO_REASON_UNKNOWN_OWNERSHIP)
                .contains(&u32::from_le(r.reason))
                && result_bytes(&expected) == result_bytes(r)
        }
        _ => false,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_producer_valid(r: *const a::slio_result) -> i32 {
    unsafe { i32::from(producer_valid(&*r)) }
}

fn result_valid(b: &a::sle_io_backend, r: &a::slio_result, bytes: u32) -> bool {
    if bytes as usize != size_of::<a::slio_result>() || !producer_valid(r) {
        return false;
    }
    let kind = u32::from(u16::from_le(r.result_kind));
    if kind == a::SLIO_RESULT_FAULT {
        let expected = a::slio_result {
            h: a::slio_header {
                kind: (a::SLIO_RESULT as u16).to_le(),
                schema: (a::SLIO_SCHEMA as u16).to_le(),
                bytes: bytes.to_le(),
                session_id: b.session.to_le(),
                epoch: b.epoch.to_le(),
                profile_gen: b.profile_gen.to_le(),
                domain_id: a::SLIO_DOMAIN_PREPACK.to_le(),
                ..Default::default()
            },
            result_id: 1u64.to_le(),
            result_kind: (a::SLIO_RESULT_FAULT as u16).to_le(),
            status: (a::SLIO_UNKNOWN as u16).to_le(),
            reason: r.reason,
            ..Default::default()
        };
        return matches!(
            u32::from_le(r.reason),
            a::SLIO_REASON_CLOCK_FAULT | a::SLIO_REASON_IO_FAULT | a::SLIO_REASON_UNKNOWN_OWNERSHIP
        ) && result_bytes(&expected) == result_bytes(r);
    }
    let expected = a::slio_header {
        kind: (a::SLIO_RESULT as u16).to_le(),
        schema: (a::SLIO_SCHEMA as u16).to_le(),
        bytes: bytes.to_le(),
        session_id: b.session.to_le(),
        epoch: b.epoch.to_le(),
        command_id: b.event_command.to_le(),
        object_id: b.event_id.to_le(),
        object_gen: 1u32.to_le(),
        profile_gen: b.profile_gen.to_le(),
        domain_id: a::SLIO_DOMAIN_PREPACK.to_le(),
        ..Default::default()
    };
    same_header(&expected, &r.h)
        && r.result_id != 0
        && matches!(kind, a::SLIO_RESULT_EVENT | a::SLIO_RESULT_RX)
        && u64::from_le(r.context_ref.id) == b.context
        && u32::from_le(r.context_ref.generation) == 1
        && u32::from(u16::from_le(r.context_ref.kind)) == a::SLIO_CONTEXT
        && r.context_ref.reserved == 0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_result_valid(
    b: *const a::sle_io_backend,
    r: *const a::slio_result,
    bytes: u32,
) -> i32 {
    unsafe { i32::from(result_valid(&*b, &*r, bytes)) }
}

fn frame_valid(r: &a::slio_result, f: &a::slio_frame, bytes: u32) -> bool {
    let n = u32::from_le(f.data_bytes);
    if n > 2047 {
        return false;
    }
    let storage = (n + 7) & !7;
    let secure = u32::from(r.mic_state) == a::SLIO_CHECK_PASS;
    let expected = a::slio_header {
        kind: (a::SLIO_FRAME as u16).to_le(),
        bytes: bytes.to_le(),
        object_id: r.rx_frame_ref.id,
        object_gen: r.rx_frame_ref.generation,
        ..r.h
    };
    bytes as usize == size_of::<a::slio_frame>() + storage as usize
        && same_header(&f.h, &expected)
        && same_ref(&f.context_ref, &r.context_ref)
        && u32::from_le(f.data_offset) as usize == size_of::<a::slio_frame>()
        && u32::from_le(f.storage_bytes) == storage
        && u32::from_le(f.wire_bytes) == n + if secure { 4 } else { 0 }
        && u32::from_le(r.actual_length) == n
        && u32::from(u16::from_le(f.direction)) == a::SLIO_RX
        && u32::from_le(f.representation)
            == if secure {
                a::SLIO_RX_AUTHENTICATED
            } else {
                a::SLIO_RX_UNENCRYPTED
            }
        && (!secure
            || (f.security_ref.id != 0
                && f.security_ref.generation != 0
                && u32::from(u16::from_le(f.security_ref.kind)) == a::SLIO_SECURITY
                && f.security_ref.reserved == 0))
        && u32::from_le(f.observation_id) == a::SLIO_OBSERVATION_RX_FRAME
        && u32::from_le(f.time_valid) & a::SLIO_FRAME_FIRST_VALID != 0
        && u32::from_le(r.valid_flags) & a::SLIO_VALID_BODY_ANCHOR != 0
        && f.rx_first_sample == r.body_anchor
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_retained_frame_valid(
    r: *const a::slio_result,
    f: *const a::slio_frame,
    bytes: u32,
) -> i32 {
    unsafe { i32::from(frame_valid(&*r, &*f, bytes)) }
}
