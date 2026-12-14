// SPDX-License-Identifier: AGPL-3.0-only

//! EVENT transport: keep an uncertain submission owned until WAIT or END.
use sle_crypto::pl_abi as a;

use crate::pl_radio::cmd;

const PROTO: i32 = -(a::EPROTO as i32);
const INVALID: i32 = -(a::EINVAL as i32);

pub(super) fn header(
    b: &mut a::sle_io_backend,
    kind: u32,
    bytes: usize,
    id: u64,
) -> a::slio_header {
    b.command = b.command.wrapping_add(1);
    a::slio_header {
        kind: (kind as u16).to_le(),
        schema: (a::SLIO_SCHEMA as u16).to_le(),
        bytes: (bytes as u32).to_le(),
        session_id: b.session.to_le(),
        epoch: b.epoch.to_le(),
        command_id: b.command.to_le(),
        object_id: id.to_le(),
        object_gen: u32::from(id != 0).to_le(),
        profile_gen: b.profile_gen.to_le(),
        domain_id: a::SLIO_DOMAIN_PREPACK.to_le(),
        ..Default::default()
    }
}

pub(super) fn object_ref(id: u64, kind: u32) -> a::slio_ref {
    a::slio_ref {
        id: id.to_le(),
        generation: 1u32.to_le(),
        kind: (kind as u16).to_le(),
        reserved: 0,
    }
}

fn reject(b: &mut a::sle_io_backend, s: &a::slio_event_submit) -> i32 {
    let r = &s.reject;
    let reason = u32::from_le(r.reason);
    // NO_CREDIT can be issued by the shell before parsing the EVENT.
    let unparsed = b.retained != 0
        && s.ack == a::SLIO_ACK_BUSY
        && reason == a::SLIO_REASON_NO_CREDIT
        && r.parsed_mask == 0
        && r.session_id == 0
        && r.command_id == 0;
    if s.ack == 0
        || s.ack > a::SLIO_ACK_QUARANTINED
        || r.reserved != 0
        || (!unparsed
            && (u64::from_le(r.session_id) != b.session
                || u64::from_le(r.command_id) != b.event_command
                || u32::from_le(r.parsed_mask) != 3))
    {
        return PROTO;
    }
    b.reject = *r;
    if b.retained != 0 && reason == a::SLIO_REASON_NO_CREDIT {
        b.no_credit += 1;
        return -(a::ENOBUFS as i32);
    }
    if s.ack == a::SLIO_ACK_LATE && reason == a::SLIO_REASON_SUBMIT_LATE {
        -(a::ETIME as i32)
    } else {
        -(a::ECANCELED as i32)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_event_reject(
    b: *mut a::sle_io_backend,
    s: *const a::slio_event_submit,
) -> i32 {
    unsafe { reject(&mut *b, &*s) }
}

fn event_metadata(b: &a::sle_io_backend, mut m: a::slio_event_metadata) -> a::slio_event_metadata {
    // The resident session stays in bidirectional LMAC mode when the access
    // slot disables per-slot LMAC handling. V2 takes the A1 header from FRAME.
    if b.tx_lmac != 0 || b.resident_lmac != 0 {
        m.info = 0;
        m.flags &= !(a::SLIO_REPLY_E | a::SLIO_REPLY_PEER_NESN);
    }
    m
}

fn submit_result(b: &mut a::sle_io_backend, s: &a::slio_event_submit, rc: i32) -> i32 {
    if rc != 0 {
        // Fastlock can return ETIME before reserving the EVENT. Release known
        // admission failures, but keep ownership on DMA or copy-out failures.
        if matches!(
            -rc,
            libc::ETIME
                | libc::ENOBUFS
                | libc::EBADF
                | libc::ENOTTY
                | libc::EINVAL
                | libc::EOPNOTSUPP
                | libc::EPROTONOSUPPORT
                | libc::ERANGE
                | libc::ESTALE
                | libc::EPIPE
                | libc::EBUSY
                | libc::EAGAIN
                | libc::EOVERFLOW
        ) {
            b.event_pending = 0;
        }
        return rc;
    }
    if s.ack == 0 {
        return 0;
    }
    let rc = reject(b, s);
    if rc != PROTO {
        b.event_pending = 0;
    }
    rc
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_event_submit(
    fd: i32,
    b: *mut a::sle_io_backend,
    event: *const a::slio_event,
    metadata: *const a::slio_event_metadata,
) -> i32 {
    unsafe {
        let b = &mut *b;
        let action = u32::from(u16::from_le((*event).action));
        let rx_only = b.retained != 0 && action == a::SLIO_RX_ONLY;
        if b.selected == 0
            || b.event_selected == 0
            || b.session == 0
            || b.context == 0
            || (!rx_only && b.previous == 0)
        {
            return INVALID;
        }
        if b.event_pending != 0 {
            return -(a::EBUSY as i32);
        }
        if b.next_id == u64::MAX || b.command == u64::MAX {
            return -(a::EOVERFLOW as i32);
        }
        let mut s = a::slio_event_submit {
            size: size_of::<a::slio_event_submit>() as u32,
            event: *event,
            metadata: event_metadata(b, *metadata),
            ..Default::default()
        };
        b.next_id += 1;
        let id = b.next_id;
        s.event.h = header(b, a::SLIO_EVENT, size_of::<a::slio_event>(), id);
        s.event.context_ref = object_ref(b.context, a::SLIO_CONTEXT);
        if !rx_only {
            s.event.tx_offer_ref = object_ref(b.previous, a::SLIO_FRAME);
        }
        if b.tx_lmac != 0 {
            if !rx_only && b.lmac_current != 0 {
                let next = if b.lmac_next != 0 {
                    b.lmac_next
                } else {
                    b.lmac_empty
                };
                s.event.lookahead_offer_ref = object_ref(next, a::SLIO_FRAME);
            }
            b.lmac_valid = 0;
        }
        b.reject = Default::default();
        b.terminal = Default::default();
        b.event_action = action;
        b.event_id = id;
        b.event_command = b.command;
        b.event_pending = 1;
        let rc = cmd(fd, a::IOC_SLE_IO_EVENT_SUBMIT, &mut s);
        submit_result(b, &s, rc)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_event_wait(
    fd: i32,
    b: *mut a::sle_io_backend,
    timeout: u32,
) -> i32 {
    unsafe {
        let b = &mut *b;
        if b.event_pending == 0 || timeout > 100 {
            return INVALID;
        }
        let mut w = a::slio_event_wait {
            size: size_of::<a::slio_event_wait>() as u32,
            timeout_ms: timeout,
            session_id: b.session,
            epoch: b.epoch,
            command_id: b.event_command,
            event_id: b.event_id,
            event_gen: 1,
            profile_gen: b.profile_gen,
            ..Default::default()
        };
        let rc = cmd(fd, a::IOC_SLE_IO_EVENT_WAIT, &mut w);
        if rc == -(a::EAGAIN as i32)
            || (b.retained != 0 && (rc == -(a::EINTR as i32) || rc == -(a::ENOMEM as i32)))
        {
            return rc;
        }
        if rc != 0 {
            if w.status != a::SLIO_UNKNOWN {
                w.status = a::SLIO_UNKNOWN;
                w.reason = a::SLIO_REASON_UNKNOWN_OWNERSHIP;
                w.flags = a::SLIO_EVENT_DRIVER_UNKNOWN;
            }
            b.terminal = w;
            return rc;
        }
        if w.session_id != b.session
            || w.epoch != b.epoch
            || w.event_id != b.event_id
            || w.command_id != b.event_command
            || w.event_gen != 1
            || w.profile_gen != b.profile_gen
            || w.status > a::SLIO_FAILED
            || w.reserved0 != 0
        {
            return PROTO;
        }
        b.terminal = w;
        if b.retained == 0 {
            b.event_pending = 0;
        }
        0
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub(super) enum Event {
    Ok = a::sle_io_event_class_SLE_IO_EVENT_OK,
    NoReply = a::sle_io_event_class_SLE_IO_EVENT_NO_REPLY,
    PrepareLate = a::sle_io_event_class_SLE_IO_EVENT_PREPARE_LATE,
    Mismatch = a::sle_io_event_class_SLE_IO_EVENT_MISMATCH,
    Incomplete = a::sle_io_event_class_SLE_IO_EVENT_INCOMPLETE,
    Unknown = a::sle_io_event_class_SLE_IO_EVENT_UNKNOWN,
    Kernel = a::sle_io_event_class_SLE_IO_EVENT_KERNEL,
    Unclassified = a::sle_io_event_class_SLE_IO_EVENT_UNCLASSIFIED,
}

pub(super) fn classify(w: &a::slio_event_wait) -> Event {
    match (w.status, w.reason) {
        (a::SLIO_UNKNOWN, _) => Event::Unknown,
        (a::SLIO_OK, 0) => Event::Ok,
        (a::SLIO_FAILED, a::SLIO_REASON_NO_RX) => Event::NoReply,
        (a::SLIO_FAILED, a::SLIO_REASON_PREPARE_LATE) => Event::PrepareLate,
        (a::SLIO_FAILED, a::SLIO_REASON_CONTEXT_MISMATCH) => Event::Mismatch,
        (a::SLIO_CANCELLED | a::SLIO_PARTIAL, _)
        | (a::SLIO_FAILED, a::SLIO_REASON_EVENT_EXPIRED | a::SLIO_REASON_NOT_READY) => {
            Event::Incomplete
        }
        (
            a::SLIO_FAILED,
            a::SLIO_REASON_STOPPED
            | a::SLIO_REASON_CLOCK_FAULT
            | a::SLIO_REASON_IO_FAULT
            | a::SLIO_REASON_UNKNOWN_OWNERSHIP,
        ) => Event::Kernel,
        _ => Event::Unclassified,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_event_classify(
    w: *const a::slio_event_wait,
) -> a::sle_io_event_class {
    unsafe { classify(&*w) as a::sle_io_event_class }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_definite_submit_rejections_release_the_event() {
        let mut b = a::sle_io_backend::default();
        let s = a::slio_event_submit::default();
        for (rc, pending) in [
            (-(a::ETIME as i32), 0),
            (-(a::ENOBUFS as i32), 0),
            (INVALID, 0),
            (-(a::EIO as i32), 1),
            (-libc::EFAULT, 1),
            (-libc::ETIMEDOUT, 1),
            (0, 1),
        ] {
            b.event_pending = 1;
            assert_eq!(submit_result(&mut b, &s, rc), rc);
            assert_eq!(b.event_pending, pending);
        }
    }

    #[test]
    fn resident_access_submit_uses_frame_header() {
        let mut b = a::sle_io_backend {
            retained: 1,
            resident_lmac: 1,
            ..Default::default()
        };
        let metadata = a::slio_event_metadata {
            info: (16 << 12) | 1,
            flags: a::SLIO_PS_RADIO_READY | a::SLIO_PS_CAL_VALID,
            calibration_gen: 1,
            ..Default::default()
        };

        let resident = event_metadata(&b, metadata);
        assert_eq!(resident.info, 0);
        assert_eq!(resident.flags, metadata.flags);
        assert_eq!(resident.calibration_gen, metadata.calibration_gen);

        b.resident_lmac = 0;
        assert_eq!(event_metadata(&b, metadata).info, metadata.info);
    }
}
