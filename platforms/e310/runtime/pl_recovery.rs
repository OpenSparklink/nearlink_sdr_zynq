// SPDX-License-Identifier: AGPL-3.0-only

//! Recovery can dispose existing objects, but cannot submit or calibrate.
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::pl_event::sle_pl_retained_failure;
use crate::pl_radio::{mono_ns, open_node};
use crate::pl_receipts::{
    same_header, sle_io_retained_dispose, sle_io_retained_fetch, sle_io_retained_producer_valid,
    sle_io_transfer,
};
use crate::pl_retained::{query_result, retained_wait_us, sle_radio_pl_io_retained_idle};
use crate::pl_retained_frame::sle_pl_retained_word;
use crate::pl_session::{sle_io_caps, sle_io_end};

const PROTO: i32 = -(a::EPROTO as i32);
const BUSY: i32 = -(a::EBUSY as i32);

fn check(rc: i32) -> Result<(), i32> {
    if rc == 0 { Ok(()) } else { Err(rc) }
}
fn pending(rc: i32) -> bool {
    rc == -(a::EAGAIN as i32) || rc == -(a::EINTR as i32)
}

unsafe fn snapshot(r: *mut a::sle_radio_pl_io) -> Result<a::slio_recovery, i32> {
    unsafe {
        let b = &raw mut (*r).io_backend;
        let bytes = size_of::<a::slio_recovery>() as u32;
        let mut s = a::slio_recovery {
            h: a::slio_header {
                kind: (a::SLIO_RECOVERY as u16).to_le(),
                schema: (a::SLIO_SCHEMA as u16).to_le(),
                bytes: bytes.to_le(),
                ..Default::default()
            },
            ..Default::default()
        };
        let mut expected = s.h;
        check(sle_io_transfer(
            (*r).fd,
            a::IOC_SLE_IO_INFO,
            (&raw mut s).cast(),
            bytes,
            b,
        ))?;
        expected.session_id = (*b).session.to_le();
        expected.epoch = (*b).epoch.to_le();
        expected.profile_gen = (*b).profile_gen.to_le();
        expected.domain_id = a::SLIO_DOMAIN_PREPACK.to_le();
        if !same_header(&s.h, &expected) || s.reserved != 0 || u32::from_le(s.flags) & !7 != 0 {
            return Err(PROTO);
        }
        for (f, kind) in s
            .frames
            .iter()
            .zip([a::SLIO_FRAME; 2])
            .chain(core::iter::once((&s.stop, a::SLIO_STOP)))
        {
            if f.reserved != 0
                || if f.id == 0 {
                    f.generation != 0 || f.kind != 0
                } else {
                    u32::from(u16::from_le(f.kind)) != kind || u32::from_le(f.generation) != 1
                }
            {
                return Err(PROTO);
            }
        }
        let high = u64::from_le(s.command_high);
        if high == u64::MAX {
            return Err(-(a::EOVERFLOW as i32));
        }
        (*b).command = (*b).command.max(high);
        Ok(s)
    }
}

fn result_valid(b: &a::sle_io_backend, x: &a::slio_result, bytes: i32) -> bool {
    let size = size_of::<a::slio_result>();
    let kind = u32::from(u16::from_le(x.result_kind));
    bytes as usize == size
        && unsafe { sle_io_retained_producer_valid(x) } != 0
        && u32::from(u16::from_le(x.status)) <= a::SLIO_FAILED
        && u32::from_le(x.valid_flags) & !a::SLIO_VALID_MASK == 0
        && u32::from(u16::from_le(x.h.kind)) == a::SLIO_RESULT
        && u32::from(u16::from_le(x.h.schema)) == a::SLIO_SCHEMA
        && u32::from_le(x.h.bytes) as usize == size
        && u64::from_le(x.h.session_id) == b.session
        && u64::from_le(x.h.epoch) == b.epoch
        && u32::from_le(x.h.profile_gen) == b.profile_gen
        && u32::from_le(x.h.domain_id) == a::SLIO_DOMAIN_PREPACK
        && x.h.flags == 0
        && x.h.reserved0 == 0
        && x.h.reserved1 == 0
        && x.result_id != 0
        && (a::SLIO_RESULT_COMMAND..=a::SLIO_RESULT_FAULT).contains(&kind)
}

fn stop_valid(stop: &a::slio_stop, snapshot: &a::slio_recovery, bytes: i32) -> bool {
    let size = size_of::<a::slio_stop>();
    let expected = a::slio_header {
        kind: (a::SLIO_STOP as u16).to_le(),
        bytes: (size as u32).to_le(),
        command_id: snapshot.stop.id,
        ..snapshot.h
    };
    bytes as usize == size
        && same_header(&stop.h, &expected)
        && u32::from_le(stop.completion_flags) & !3 == 0
        && u32::from_le(stop.participants) == a::SLIO_PARTICIPANTS_ALL
        && u32::from_le(stop.freeze_ack | stop.drain_ack | stop.clear_ack)
            & !a::SLIO_PARTICIPANTS_ALL
            == 0
}

unsafe fn recover(
    r: *mut a::sle_radio_pl_io,
    rec: &mut a::sle_pl_io_retained_recovery,
) -> Result<(), i32> {
    unsafe {
        let b = &raw mut (*r).io_backend;
        // Discovery before MODE also runs on an ordinary mode-0 fd.
        let mut discovery = a::sle_io_backend::default();
        let mut caps = a::slio_caps::default();
        check(sle_io_caps((*r).fd, &mut caps, &mut discovery))?;
        if caps.profile_id == 0 {
            return Ok(());
        }
        rec.retained = 1;
        (*r).retained.recovering = 1;
        rec.session = u64::from_le(caps.h.session_id);
        rec.epoch = u64::from_le(caps.h.epoch);
        rec.profile_gen = u32::from_le(caps.h.profile_gen);
        (*b).session = rec.session;
        (*b).epoch = rec.epoch;
        (*b).profile_gen = rec.profile_gen;
        if !matches!(
            u32::from_le(caps.selected_mode),
            a::SLIO_IO_MODE_RETAINED | a::SLIO_IO_MODE_LMAC_RX | a::SLIO_IO_MODE_LMAC_BIDIRECTIONAL
        ) {
            return Err(PROTO);
        }
        let deadline = mono_ns().saturating_add(200_000_000);
        rec.command = u64::from_le(snapshot(r)?.command_high);
        loop {
            if mono_ns() >= deadline {
                return Err(-(a::ETIMEDOUT as i32));
            }
            let mut x = a::slio_result::default();
            let n = sle_io_retained_fetch(
                (*r).fd,
                b,
                a::SLIO_FETCH_RESULT,
                query_result(0),
                (&raw mut x).cast(),
                size_of::<a::slio_result>() as u32,
            );
            if n >= 0 {
                if !result_valid(&*b, &x, n) {
                    return Err(PROTO);
                }
                if let Some(trace) = (*r).trace_result {
                    let mut w = a::sle_pl_io_retained_word::default();
                    sle_pl_retained_word(&mut w, &x);
                    trace(
                        (*r).retained_trace_ctx,
                        c"retained_recovered_result".as_ptr(),
                        &w,
                    );
                }
                check(sle_io_retained_dispose(
                    (*r).fd,
                    b,
                    a::SLIO_ACK_RESULT,
                    query_result(x.result_id),
                ))?;
                rec.results += 1;
                match u32::from(u16::from_le(x.result_kind)) {
                    a::SLIO_RESULT_EVENT => rec.events += 1,
                    a::SLIO_RESULT_RX => rec.rx += 1,
                    a::SLIO_RESULT_COMMAND => rec.commands += 1,
                    a::SLIO_RESULT_FAULT => rec.faults += 1,
                    _ => {}
                }
                rec.unknown += u32::from(u32::from_le(x.producer) == a::SLIO_PRODUCER_DRIVER);
                continue;
            }
            if n != -(a::ENODATA as i32) && !pending(n) {
                return Err(n);
            }
            let s = snapshot(r)?;
            for f in s.frames.into_iter().filter(|f| f.id != 0) {
                // The old process may have ACKed its RESULT already.
                check(sle_io_retained_dispose(
                    (*r).fd,
                    b,
                    a::SLIO_RELEASE_OBJECT,
                    f,
                ))?;
                rec.frames += 1;
            }
            if s.stop.id != 0 {
                let mut stop = a::slio_stop::default();
                let n = sle_io_retained_fetch(
                    (*r).fd,
                    b,
                    a::SLIO_FETCH_STOP,
                    s.stop,
                    (&raw mut stop).cast(),
                    size_of::<a::slio_stop>() as u32,
                );
                if n >= 0 {
                    if !stop_valid(&stop, &s, n) {
                        return Err(PROTO);
                    }
                    if let Some(trace) = (*r).trace_stop {
                        trace((*r).retained_trace_ctx, &stop);
                    }
                    check(sle_io_retained_dispose(
                        (*r).fd,
                        b,
                        a::SLIO_CONSUME_STOP,
                        s.stop,
                    ))?;
                } else if !pending(n) {
                    return Err(n);
                }
            }
            // END_SESSION also fences objects that settled after the snapshot.
            let rc = sle_io_end((*r).fd, b);
            if rc == 0 {
                break;
            }
            if rc != BUSY {
                return Err(rc);
            }
            let waited = sle_radio_pl_io_retained_idle(r, retained_wait_us(deadline));
            if waited < 0 {
                return Err(waited);
            }
        }
        rec.end = 1;
        os::close((*r).fd);
        (*r).fd = open_node();
        if (*r).fd < 0 {
            return Err(-*os::__errno_location());
        }
        check(sle_io_caps((*r).fd, &mut caps, &mut discovery))?;
        if caps.profile_id != 0 {
            return Err(PROTO);
        }
        (*r).retained.recovering = 0;
        (*r).retained.done_ids = [0; 8];
        Ok(())
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_retained_recover(
    r: *mut a::sle_radio_pl_io,
    rec: *mut a::sle_pl_io_retained_recovery,
) -> i32 {
    unsafe {
        rec.write(a::sle_pl_io_retained_recovery::default());
        if (*r).io_backend.retained == 0 {
            return 0;
        }
        if let Err(e) = recover(r, &mut *rec) {
            let why = if e == -(a::ESTALE as i32) {
                c"recovery_stale_identity"
            } else if e == -(a::ESHUTDOWN as i32) {
                c"recovery_quarantined"
            } else {
                c"recovery_incomplete"
            };
            (*rec).reason = why.as_ptr();
            return sle_pl_retained_failure(r, why.as_ptr(), e);
        }
        0
    }
}
