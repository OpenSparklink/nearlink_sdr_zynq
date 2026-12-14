// SPDX-License-Identifier: AGPL-3.0-only

//! PL EVENT scheduling, terminal interpretation and configuration stop.
use core::{
    ffi::{c_char, c_void},
    ptr, slice,
};
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::pl_objects::{ensure_lmac_empty, load_lmac_next, sle_io_context, sle_io_load};
use crate::pl_radio::{cmd, mono_ns, sle_radio_pl_io_event_tail, sle_radio_pl_io_now};
use crate::pl_retained::{sle_pl_retained_collect, sle_radio_pl_io_retained_finish};
use crate::pl_session::sle_io_end;
use crate::pl_transport_event::{Event, classify, sle_io_event_submit, sle_io_event_wait};

const IO: i32 = -(a::EIO as i32);
const PROTO: i32 = -(a::EPROTO as i32);
const TIME: i32 = -(a::ETIME as i32);
const SHUTDOWN: i32 = -(a::ESHUTDOWN as i32);
const EVENT_DRAIN_GRACE_NS: u64 = 100_000_000;
const EVENT_OBSERVE_LEAD_NS: u64 = 1_000_000;
const EVENT_EXPIRY_MARGIN_SAMPLES: u64 = 1200;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_retained_failure(
    r: *mut a::sle_radio_pl_io,
    reason: *const c_char,
    error: i32,
) -> i32 {
    unsafe {
        if (*r).retained.fatal.is_null() {
            (*r).retained.fatal = reason;
        }
        error
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_retained_close(
    r: *mut a::sle_radio_pl_io,
    reason: *const c_char,
    error: i32,
) -> i32 {
    unsafe {
        if (*r).retained.closing.is_null() {
            (*r).retained.closing = reason;
            (*r).retained.closing_error = error;
        }
        sle_pl_retained_failure(r, reason, error)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_retained_submit_error(
    r: *mut a::sle_radio_pl_io,
    error: i32,
) -> i32 {
    unsafe {
        if (*r).io_backend.retained == 0 {
            return error;
        }
        if error == SHUTDOWN {
            return sle_pl_retained_close(r, c"submission_shutdown".as_ptr(), error);
        }
        if error == -(a::EBUSY as i32) && (*r).io_backend.session == 0 {
            return sle_pl_retained_failure(r, c"bind_busy_stop_unconsumed".as_ptr(), error);
        }
        error
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_event_submit(
    r: *mut a::sle_radio_pl_io,
    event: *const a::slio_event,
    metadata: *const a::slio_event_metadata,
    lid: u32,
    crc: u32,
    seed: u32,
    info: u32,
    payload: *const u8,
    n: usize,
) -> i32 {
    unsafe { event_submit(r, event, metadata, lid, crc, seed, info, payload, n, &[]) }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Existing EVENT fields and the optional second frame"
)]
pub(crate) unsafe fn event_submit(
    r: *mut a::sle_radio_pl_io,
    event: *const a::slio_event,
    metadata: *const a::slio_event_metadata,
    lid: u32,
    crc: u32,
    seed: u32,
    info: u32,
    payload: *const u8,
    n: usize,
    next: &[u8],
) -> i32 {
    unsafe {
        (*r).submit_slack = i64::MIN;
        let retained = (*r).io_backend.retained != 0;
        if retained && !(*r).retained.fatal.is_null() {
            return SHUTDOWN;
        }
        if (*r).running == 0
            || (*r).io_backend.event_selected == 0
            || (*r).io_backend.event_pending != 0
        {
            return -(a::EBUSY as i32);
        }
        if n > 2047 || (n != 0 && payload.is_null()) || seed > 127 {
            return -(a::EINVAL as i32);
        }
        let rx_only = retained && u32::from(u16::from_le((*event).action)) == a::SLIO_RX_ONLY;
        if retained && (*r).retained.queued != 0 {
            return -(a::EBUSY as i32);
        }
        let mut m = *metadata;
        if !rx_only {
            let rc = sle_radio_pl_io_event_tail(r);
            if rc != 0 {
                return rc;
            }
            m.tail_samples = (*r).event_tail;
        }
        (*r).job = (*r).job.wrapping_add(1);
        let flags = if (*r).link & a::PL_IO_PHY_LINK_CONNECT == 0 {
            0
        } else {
            a::PL_IO_PHY_TX_CONNECT
                | if (*r).link & a::PL_IO_PHY_LINK_CRC32 != 0 {
                    a::PL_IO_PHY_TX_CRC32
                } else {
                    0
                }
        };
        let mut tx = a::pl_io_phy_tx_load {
            epoch: (*r).epoch,
            job: (*r).job,
            flags,
            length: n as u32,
            lid,
            seed,
            crc_init: crc,
            rawinfo: info,
            ..Default::default()
        };
        if n != 0 {
            tx.payload[..n].copy_from_slice(slice::from_raw_parts(payload, n));
        }
        let b = &raw mut (*r).io_backend;
        let rc = if rx_only {
            sle_io_context((*r).fd, b, &tx)
        } else {
            sle_io_load((*r).fd, b, &tx)
        };
        if rc != 0 {
            return sle_pl_retained_submit_error(r, rc);
        }
        if !rx_only && (*b).tx_lmac != 0 && (*b).lmac_current != 0 {
            // Secure DATA consumes the second physical FRAME bank. Do not
            // retain an empty alternate in that bank when a real one is queued.
            let offer = if !next.is_empty() {
                load_lmac_next((*r).fd, b, &tx, next)
            } else if (*b).lmac_next == 0 {
                ensure_lmac_empty((*r).fd, b, &tx)
            } else {
                Err(PROTO)
            };
            if let Err(rc) = offer {
                return sle_pl_retained_submit_error(r, rc);
            }
        }
        let mut now = 0;
        let rc = sle_radio_pl_io_now(r, &mut now);
        if rc != 0 {
            return rc;
        }
        let submit_by = u64::from_le((*event).submit_by_sample);
        (*r).submit_slack = (submit_by as i64).wrapping_sub(now);
        if now < 0 || now as u64 > submit_by {
            if retained {
                (*r).retained.submit_late += 1;
            }
            return TIME; // FRAME may be sealed; EVENT was not submitted.
        }
        let end = u64::from_le((*event).event_end_sample);
        (*r).event_end = end;
        if end <= now as u64 || end > i64::MAX as u64 - EVENT_EXPIRY_MARGIN_SAMPLES {
            return -(a::ERANGE as i32);
        }
        let Some(deadline) = (end - now as u64)
            .checked_mul(250)
            .and_then(|delta| delta.checked_add(EVENT_DRAIN_GRACE_NS))
            .and_then(|delta| mono_ns().checked_add(delta))
        else {
            return -(a::ERANGE as i32);
        };
        (*r).event_deadline_ns = deadline;
        (*r).tx_first = u64::from_le((*event).tx_target_sample) as i64;
        (*r).tx_actual = -1;
        (*r).tx_code = 0;
        (*r).retained.event_acked = 0;
        (*r).retained.event_valid = 0;
        (*r).retained.words = Default::default();
        (*r).retained.stage = 0;
        (*r).retained.idle_ready = 0;
        (*r).retained.empty_since = 0;
        if !rx_only {
            (*r).retained.scan_repeat = 0;
        }
        let mut raw_event = *event;
        if (*r).io_backend.sample_scale > 1
            && crate::pl_connection_rate::event(&*r, &mut raw_event, &mut m).is_none()
        {
            return -(a::ERANGE as i32);
        }
        let rc = sle_io_event_submit((*r).fd, b, &raw_event, &m);
        if rc == 0 && (*r).link & a::PL_IO_PHY_ACTIVE != 0 && (*r).rate_trace.event_id == 0 {
            let trace = &mut (*r).rate_trace;
            trace.submitted_event = (*b).event_id;
            trace.rx_open = u64::from_le(raw_event.rx_open_sample);
            trace.rx_close = u64::from_le(raw_event.rx_close_sample);
            trace.tx_target = u64::from_le(raw_event.tx_target_sample);
        }
        if retained && rc == TIME {
            (*r).retained.submit_late += 1;
        }
        (*r).rp_job = (*b).event_id;
        if (*b).tx_lmac != 0 && (rc == 0 || (*b).event_pending != 0) {
            (*r).seed = u32::from(u16::from_le((*event).rx_seed));
        }
        if rc == 0 || (*b).event_pending != 0 {
            (*r).tx_state = a::SLE_PL_IO_TX_PENDING as i32;
        }
        sle_pl_retained_submit_error(r, rc)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_event_poll(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe {
        let b = &raw mut (*r).io_backend;
        let retained = (*b).retained != 0;
        let rc = if retained {
            if (*b).event_pending != 0 {
                let rc = sle_pl_retained_collect(r);
                if rc != 0 {
                    return rc;
                }
            }
            if (*b).event_pending != 0 {
                return 0;
            }
            if !(*r).retained.fatal.is_null() {
                return if (*r).retained.closing.is_null() {
                    IO
                } else {
                    (*r).retained.closing_error
                };
            }
            if (*b).terminal.size == 0 {
                return -(a::EINVAL as i32);
            }
            0
        } else {
            if (*b).event_pending == 0 {
                return if (*b).terminal.size != 0 {
                    1
                } else {
                    -(a::EINVAL as i32)
                };
            }
            sle_io_event_wait((*r).fd, b, 0)
        };
        if rc == -(a::EAGAIN as i32) {
            // The wall deadline includes a drain grace beyond the 4 MHz event end.
            let observe_at = (*r)
                .event_deadline_ns
                .saturating_sub(EVENT_DRAIN_GRACE_NS + EVENT_OBSERVE_LEAD_NS);
            let now_ns = mono_ns();
            if now_ns != 0 && now_ns < observe_at {
                return 0;
            }
            let mut now = 0;
            let rc = sle_radio_pl_io_now(r, &mut now);
            if rc != 0 {
                return rc;
            }
            if (now as u64) <= (*r).event_end + EVENT_EXPIRY_MARGIN_SAMPLES
                && mono_ns() <= (*r).event_deadline_ns
            {
                return 0;
            }
            (*b).terminal.status = a::SLIO_UNKNOWN;
            (*b).terminal.reason = a::SLIO_REASON_EVENT_EXPIRED;
            (*b).terminal.flags = a::SLIO_EVENT_DRIVER_UNKNOWN;
            return -(a::ETIMEDOUT as i32);
        }
        if rc != 0 {
            return rc;
        }
        let w = &(*b).terminal;
        match classify(w) {
            Event::Ok => {
                let first_valid = w.flags & a::SLIO_EVENT_FIRST_VALID != 0;
                if !(first_valid || retained && (*b).event_action == a::SLIO_RX_ONLY) {
                    return PROTO;
                }
                (*r).tx_actual = if first_valid {
                    crate::pl_connection_rate::logical(&*r, w.first_sample as i64)
                } else {
                    -1
                };
                (*r).tx_state = a::SLE_PL_IO_TX_DONE as i32;
            }
            Event::NoReply | Event::Mismatch | Event::PrepareLate => {
                (*r).tx_state = a::SLE_PL_IO_TX_STOPPED as i32;
            }
            _ if retained
                && w.status == a::SLIO_FAILED
                && matches!(
                    w.reason,
                    a::SLIO_REASON_NO_CREDIT | a::SLIO_REASON_EVENT_EXPIRED
                ) =>
            {
                // A failed EVENT does not invalidate its separate RX observations.
                (*r).tx_state = a::SLE_PL_IO_TX_STOPPED as i32;
            }
            _ if retained => return sle_pl_retained_failure(r, c"event_terminal".as_ptr(), PROTO),
            _ => return PROTO,
        }
        1
    }
}

fn quarantine(error: i32) -> *const c_char {
    if error == 0 {
        c"no"
    } else if error == -(a::EOPNOTSUPP as i32) || error == SHUTDOWN {
        c"yes_module_reload_required"
    } else {
        c"unconfirmed"
    }
    .as_ptr()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_stop(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe {
        if (*r).retained.recovering != 0 {
            return -(a::EPERM as i32);
        }
        let retained = (*r).io_backend.retained != 0;
        let b = &raw mut (*r).io_backend;
        if retained {
            let drained = sle_radio_pl_io_retained_finish(r);
            if drained != 0 {
                let clear = sle_io_end((*r).fd, b);
                let why = if (*r).retained.fatal.is_null() {
                    c"drain_failed".as_ptr()
                } else {
                    (*r).retained.fatal
                };
                os::fprintf(
                    os::stderr,
                    c"retained_stop reason=%s drain_error=%d clear_error=%d quarantine=%s\n"
                        .as_ptr(),
                    why,
                    drained,
                    clear,
                    quarantine(clear),
                );
                if clear != 0 {
                    return drained;
                }
                (*r).retained.stop_discarded += (*r).retained.queued as u64;
                (*r).retained.queued = 0;
                (*r).retained.head = 0;
            }
        }
        if (*b).selected != 0 {
            let rc = sle_io_end((*r).fd, b);
            if rc != 0 {
                if retained {
                    sle_pl_retained_failure(r, c"end_session".as_ptr(), rc);
                    os::fprintf(os::stderr,
                        c"retained_stop reason=end_session drain_error=0 clear_error=%d quarantine=%s\n".as_ptr(),
                        rc, quarantine(rc));
                }
                return rc;
            }
        }
        let rc = cmd((*r).fd, a::IOC_PL_IO_STOP, ptr::null_mut::<c_void>());
        if rc != 0 {
            return if retained {
                sle_pl_retained_failure(r, c"configuration_stop".as_ptr(), rc)
            } else {
                rc
            };
        }
        (*r).running = 0;
        if (*r).link & a::PL_IO_PHY_ACTIVE != 0 {
            crate::pl_connection_rate::report_trace(&*r);
            (*r).rate_trace = Default::default();
        }
        // STOP fences transmission but does not establish that a burst played.
        if matches!(
            (*r).tx_state as u32,
            a::SLE_PL_IO_TX_PENDING | a::SLE_PL_IO_TX_PREPARED
        ) {
            (*r).tx_state = a::SLE_PL_IO_TX_STOPPED as i32;
        }
        (*r).tx_epoch = 0;
        0
    }
}
