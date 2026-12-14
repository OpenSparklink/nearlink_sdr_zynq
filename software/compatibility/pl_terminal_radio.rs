// SPDX-License-Identifier: AGPL-3.0-only

//! PL T command servicing and RF context transitions. Sample timing remains in PL.
use crate::{
    iio::sle_iio_now_ns,
    pl_fastlock::sle_radio_pl_io_tune,
    pl_radio::{sle_radio_pl_io_now, sle_radio_pl_io_start, sle_radio_pl_io_start_a2},
    pl_retained::retained_read,
    pl_retained::{sle_radio_pl_io_retained_finish, sle_radio_pl_io_retained_idle},
    pl_tx::{sle_radio_pl_io_tx, sle_radio_pl_io_tx_poll},
    pl_wait::{
        MAX_WAIT_US, remaining_us, sample_deadline_ns, sample_pause_us, sleep_us, wait_readable,
    },
};
use core::{
    ffi::{c_char, c_long},
    ptr,
};
use sle_crypto::{pl_abi as pl, pl_terminal_abi as a};
const PENDING: i32 = pl::SLE_PL_IO_TX_PENDING as i32;
const DONE: i32 = pl::SLE_PL_IO_TX_DONE as i32;
const LATE: i32 = pl::SLE_PL_IO_TX_LATE as i32;
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_t_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_fail(p: *mut a::pl_t_app, reason: *const c_char, e: i32) {
    unsafe {
        if (*p).quiet != 0 && (*p).deferred_error.is_null() {
            (*p).deferred_error = reason;
            (*p).deferred_errno = e;
        }
        if (*p).reason.is_null() {
            (*p).reason = reason;
        }
        trace!(
            p,
            c"pl_io_error", c",\"reason\":\"%s\",\"errno\":%d", reason, -e
        );
        (*p).err = 1;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_live(p: *mut a::pl_t_app) -> i32 {
    unsafe {
        if (&raw const a::pl_t_interrupted).read_volatile() == 0
            && (*p).err == 0
            && (*p).reason.is_null()
            && sle_iio_now_ns() >= (*p).deadline_ns
        {
            (*p).reason = c"time_budget".as_ptr();
        }
        i32::from(
            (&raw const a::pl_t_interrupted).read_volatile() == 0
                && (*p).err == 0
                && (*p).reason.is_null(),
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_pause_us(p: *mut a::pl_t_app, us: c_long) {
    unsafe {
        pl_t_idle(p, us);
    }
}

unsafe fn pl_t_idle(p: *mut a::pl_t_app, us: c_long) -> i32 {
    unsafe {
        let rc = sle_radio_pl_io_retained_idle((*p).r.cast(), us);
        if rc < 0 {
            pl_t_fail(p, c"pl_io_poll".as_ptr(), rc);
        }
        rc
    }
}

pub(super) unsafe fn pl_t_wait_poll(p: *mut a::pl_t_app, deadline_ns: i64, min_us: i64) -> i32 {
    unsafe {
        let rc = wait_readable(
            (*p).r.cast(),
            deadline_ns.min((*p).deadline_ns),
            min_us,
            || pl_t_live(p) != 0,
        );
        if rc < 0 {
            pl_t_fail(p, c"pl_io_poll".as_ptr(), rc);
        }
        rc
    }
}

// These receive windows stay open through the sample limit and drain retained
// results even when their publication falls after that limit.
pub(super) unsafe fn pl_t_wait_rx(
    p: *mut a::pl_t_app,
    limit: i64,
    wake_ns: &mut i64,
) -> Result<bool, ()> {
    unsafe {
        let r = (*p).r.cast::<pl::sle_radio_pl_io>();
        let pending = (*r).io_backend.event_pending != 0;
        let start_ns = sle_iio_now_ns();
        let mut deadline_ns = *wake_ns;
        if start_ns >= deadline_ns {
            if pending {
                deadline_ns = (*r).event_deadline_ns as i64 + 1;
            } else if (*r).retained.queued == 0 {
                let now = pl_t_now(p);
                if (*p).err != 0 {
                    return Err(());
                }
                if now >= limit {
                    return Ok(false);
                }
                *wake_ns = sample_deadline_ns(start_ns, now, limit);
                deadline_ns = *wake_ns;
            }
        }
        if pl_t_wait_poll(p, deadline_ns, if pending { 100 } else { 1 }) < 0 {
            return Err(());
        }
        Ok(true)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_now(p: *mut a::pl_t_app) -> i64 {
    unsafe {
        let mut sample = 0;
        let e = sle_radio_pl_io_now((*p).r.cast(), &mut sample);
        if e != 0 {
            pl_t_fail(p, c"pl_io_observe".as_ptr(), e);
            0
        } else {
            sample
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_poll_tx(p: *mut a::pl_t_app) -> i32 {
    unsafe {
        let t = (*p).tx_pending;
        let begin = if t.is_null() { 0 } else { sle_iio_now_ns() };
        let before = (*(*p).r).tx_state;
        let e = sle_radio_pl_io_tx_poll((*p).r.cast());
        if !t.is_null() {
            (*t).polls += 1;
            if e != 0 || (*(*p).r).tx_state != PENDING {
                (*t).poll_ns = [begin, sle_iio_now_ns()];
                (*t).poll_result = e;
                (*t).code = if (*(*p).r).tx_state == PENDING {
                    -1
                } else {
                    (*(*p).r).tx_code as i32
                };
                (*t).actual = (*(*p).r).tx_actual;
                (*t).terminal = match (*(*p).r).tx_state {
                    DONE => c"done",
                    LATE => c"late",
                    _ => c"poll_error",
                }
                .as_ptr();
                (*p).tx_pending = ptr::null_mut();
            }
        }
        if e != 0 {
            pl_t_fail(p, c"pl_io_tx_status".as_ptr(), e);
            return -1;
        }
        if before == PENDING && (*(*p).r).tx_state != PENDING {
            trace!(
                p,
                c"pl_io_tx_terminal",
                c",\"job\":%llu,\"state\":\"%s\",\"code\":%u,\"gate\":%lld,\"first_dac\":%lld",
                (*(*p).r).job,
                if (*(*p).r).tx_state == DONE {
                    c"done"
                } else {
                    c"late"
                }
                .as_ptr(),
                (*(*p).r).tx_code,
                (*(*p).r).tx_first,
                (*(*p).r).tx_actual
            );
        }
        if (*(*p).r).tx_state == LATE {
            pl_t_fail(p, c"pl_io_tx_late".as_ptr(), 0);
            return -1;
        }
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_tx_settle(p: *mut a::pl_t_app) -> i32 {
    unsafe {
        let deadline = sle_iio_now_ns() + MAX_WAIT_US * 1000;
        loop {
            if (*(*p).r).tx_state != PENDING {
                break;
            }
            if (&raw const a::pl_t_interrupted).read_volatile() != 0 || pl_t_poll_tx(p) != 0 {
                return -1;
            }
            let now = sle_iio_now_ns();
            if now > deadline {
                pl_t_fail(p, c"pl_io_tx_not_terminal".as_ptr(), 0);
                return -1;
            }
            if (*(*p).r).tx_state != PENDING {
                break;
            }
            let rem_us = remaining_us(now, deadline);
            if pl_t_idle(p, rem_us.clamp(100, MAX_WAIT_US) as c_long) < 0 {
                return -1;
            }
        }
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_traced_settle(p: *mut a::pl_t_app, phase: u32) -> i32 {
    unsafe {
        let t = (*p).tx_active;
        a::pl_t_tx_phase_edge(t, phase, 0);
        let e = pl_t_tx_settle(p);
        a::pl_t_tx_phase_edge(t, phase, 1);
        e
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_traced_tx(
    p: *mut a::pl_t_app,
    first: i64,
    seed: u32,
    bt: u32,
    pt: u32,
    data: *const u8,
    n: usize,
) -> i32 {
    unsafe {
        let t = (*p).tx_active;
        let previous = (*(*p).r).job;
        if !t.is_null() {
            (*t).first = first;
        }
        a::pl_t_tx_phase_edge(t, a::JT_SUBMIT, 0);
        let e = sle_radio_pl_io_tx((*p).r.cast(), first, seed, bt, pt, data, n);
        a::pl_t_tx_phase_edge(t, a::JT_SUBMIT, 1);
        if !t.is_null() {
            (*t).submit_end_ns = (*t).phase[a::JT_SUBMIT as usize].ns[1];
            (*t).submit_result = e;
            if (*(*p).r).job != previous {
                (*t).job = (*(*p).r).job;
            }
            (*t).terminal = if e != 0 { c"submit_error" } else { c"pending" }.as_ptr();
            if (*t).job != 0 && (*(*p).r).tx_state == PENDING {
                (*p).tx_pending = t;
            }
        }
        e
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_tune(p: *mut a::pl_t_app, tx: i32, mhz: i32) -> i32 {
    unsafe {
        let event = (*p).active;
        let trace = (*p).adv_active;
        if !event.is_null() && (*event).tune_start_ns == 0 {
            (*event).tune_start_ns = sle_iio_now_ns();
        }
        if !trace.is_null() {
            (*trace).ns[if tx != 0 {
                a::AT_TX_BEGIN
            } else {
                a::AT_RX_BEGIN
            } as usize] = sle_iio_now_ns();
        }
        let phase = if tx != 0 {
            a::JT_TX_TUNE
        } else if mhz == 2440 {
            a::JT_HEAL_RX
        } else {
            a::JT_RX_TUNE
        };
        a::pl_t_tx_phase_edge((*p).tx_active, phase, 0);
        let e = sle_radio_pl_io_tune((*p).r.cast(), tx, mhz);
        a::pl_t_tx_phase_edge((*p).tx_active, phase, 1);
        if !trace.is_null() {
            (*trace).ns[if tx != 0 { a::AT_TX_END } else { a::AT_RX_END } as usize] =
                sle_iio_now_ns();
        }
        if !event.is_null() {
            (*event).tune_end_ns = sle_iio_now_ns();
        }
        if e != 0 {
            pl_t_fail(
                p,
                if tx != 0 {
                    c"pl_io_tx_tune"
                } else {
                    c"pl_io_rx_tune"
                }
                .as_ptr(),
                e,
            );
            -1
        } else {
            0
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_ensure(
    p: *mut a::pl_t_app,
    mhz: i32,
    seed: i32,
    connect: i32,
    lid: u32,
    crc: u32,
) -> i32 {
    unsafe {
        let e = sle_radio_pl_io_retained_finish((*p).r.cast());
        if e != 0 {
            pl_t_fail(p, c"retained_context_drain".as_ptr(), e);
            return -1;
        }
        let j = (*p).tx_active;
        a::pl_t_tx_phase_edge(j, a::JT_ENSURE, 0);
        if pl_t_tune(p, 0, mhz) != 0 || pl_t_tune(p, 1, mhz) != 0 {
            a::pl_t_tx_phase_edge(j, a::JT_ENSURE, 1);
            return -1;
        }
        if !(*p).active.is_null() {
            (*(*p).active).rx_start_ns = sle_iio_now_ns();
        }
        if (*(*p).r).running == 0
            || ((*(*p).r).io_backend.tx_lmac == 0 && (*(*p).r).seed != seed as u32)
            || ((*(*p).r).link == 0) != (connect == 0)
            || (connect != 0 && ((*(*p).r).lid != lid || (*(*p).r).crc_init != (crc & 0xffffff)))
        {
            if pl_t_traced_settle(p, a::JT_ENSURE_SETTLE) != 0 {
                a::pl_t_tx_phase_edge(j, a::JT_ENSURE, 1);
                return -1;
            }
            if !(*p).active.is_null() {
                (*(*p).active).rx_restarted = 1;
            }
            if !(*p).adv_active.is_null() {
                (*(*p).adv_active).restarted = 1;
                (*(*p).adv_active).ns[a::AT_RESTART_BEGIN as usize] = sle_iio_now_ns();
            }
            a::pl_t_tx_phase_edge(j, a::JT_RESTART, 0);
            let e =
                if a::pl_t_options_value.dual_peer != 0 && (*(*p).r).running != 0 && connect == 0 {
                    // The dual executor keeps the initial calibration epoch even
                    // when bootstrap advertising changes its access channel.
                    crate::pl_radio::reconfigure_radio(
                        (*p).r.cast(),
                        seed as u32,
                        if a::pl_t_options_value.connection_bw == 1 {
                            pl::PL_IO_PHY_ACCESS_16M
                        } else {
                            0
                        },
                        0xff_ffff,
                        0x55_5555,
                        false,
                    )
                } else if connect != 0 {
                    (*(*p).r).connection_bw = (*p).txi.first_bw;
                    (*(*p).r).connection_format = (*p).txi.first_frame_type;
                    (*(*p).r).ft2_pilot4 =
                        u8::from((*p).txi.first_frame_type == 1 && (*p).txi.first_pilot == 0);
                    sle_radio_pl_io_start_a2((*p).r.cast(), seed as u32, lid, crc & 0xffffff, 0)
                } else {
                    sle_radio_pl_io_start((*p).r.cast(), seed as u32)
                };
            a::pl_t_tx_phase_edge(j, a::JT_RESTART, 1);
            if !(*p).adv_active.is_null() {
                (*(*p).adv_active).ns[a::AT_RESTART_END as usize] = sle_iio_now_ns();
            }
            if e != 0 {
                a::pl_t_tx_phase_edge(j, a::JT_ENSURE, 1);
                pl_t_fail(
                    p,
                    if connect != 0 {
                        c"pl_io_start_a2"
                    } else {
                        c"pl_io_start"
                    }
                    .as_ptr(),
                    e,
                );
                return -1;
            }
        }
        if !(*p).active.is_null() {
            (*(*p).active).rx_end_ns = sle_iio_now_ns();
        }
        a::pl_t_tx_phase_edge(j, a::JT_ENSURE, 1);
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_read_frame(
    p: *mut a::pl_t_app,
    frame: *mut a::sle_found_frame_t,
) -> i32 {
    unsafe {
        if pl_t_poll_tx(p) != 0 {
            return -1;
        }
        let got = retained_read((*p).r.cast(), (*p).rx_min, frame.cast());
        if got < 0 {
            pl_t_fail(p, c"pl_io_read".as_ptr(), got);
            -1
        } else {
            got
        }
    }
}

// One access window. Leave time for result collection, admission and
// submission before the advertised response; the PL guard is unchanged.
pub(super) fn request_end_us(opt: &a::pl_t_options) -> i64 {
    (i64::from(opt.access_response_us) - i64::from(opt.tx_lead_us) - 1250)
        .max(i64::from(a::T_REQ_US) + 1100)
}
pub(super) fn request_close_us(opt: &a::pl_t_options) -> i64 {
    let body = sle_controller::clock::frame_air_ns(
        sle_controller::access_policy::ACCESS_REQUEST_MAX.into(),
        false,
    );
    request_end_us(opt) - body / 1000 - i64::from(pl::SLE_PL_IO_RETAINED_END_MARGIN) / 4
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_send_a1(
    p: *mut a::pl_t_app,
    rx_sync: i64,
    seed: i32,
    bt: u32,
    pt: u32,
    data: *const u8,
    n: usize,
    gate: *mut i64,
) -> i32 {
    use sle_crypto::engine_abi as e;
    unsafe {
        if pt == e::SLE_PTYPE_ACCESS_RSP {
            a::pl_t_tx_trace_begin(p, c"access_rsp".as_ptr(), (*p).adverts);
        }
        let job = (*p).tx_active;
        let adv = (*p).adv_active;
        if !adv.is_null() {
            (*adv).ns[a::AT_OBSERVE_BEGIN as usize] = sle_iio_now_ns();
        }
        a::pl_t_tx_phase_edge(job, a::JT_HEAD, 0);
        let head = pl_t_now(p);
        let mut first = -1;
        a::pl_t_tx_phase_edge(job, a::JT_HEAD, 1);
        if !adv.is_null() {
            (*adv).ns[a::AT_OBSERVE_END as usize] = sle_iio_now_ns();
        }
        a::pl_t_tx_phase_edge(job, a::JT_INDEX, 0);
        let result = crate::radio_core::radio_tx_index(
            (&raw const (*p).cal).cast(),
            rx_sync,
            head + i64::from(a::pl_t_options_value.tx_lead_us) * 4,
            &mut first,
        );
        a::pl_t_tx_phase_edge(job, a::JT_INDEX, 1);
        if !job.is_null() {
            (*job).head = head;
            (*job).first = first;
            (*job).index_checked = 1;
            (*job).index_result = result;
        }
        if !adv.is_null() {
            (*adv).ns[a::AT_INDEX_END as usize] = sle_iio_now_ns();
            (*adv).rx_sync = rx_sync;
            (*adv).offset = (*p).cal.offset;
            (*adv).head = head;
            (*adv).first = first;
            (*adv).index_checked = 1;
            (*adv).index_result = result;
            a::pl_t_adv_trace_end(p);
        }
        if result == e::radio_result_RADIO_LATE as i32 {
            (*(*p).r).retained.submit_late += 1;
            return -(pl::ETIME as i32);
        }
        if result != 0 {
            pl_t_fail(p, e::radio_result_name(result), 0);
            return -1;
        }
        if pl_t_traced_settle(p, a::JT_SUBMIT_SETTLE) != 0 {
            return -1;
        }
        let result = sle_radio_pl_io_retained_finish((*p).r.cast());
        if result != 0 {
            pl_t_fail(p, c"retained_a1_drain".as_ptr(), result);
            return -1;
        }
        (*(*p).r).retained.a1_open = if pt == 1 {
            rx_sync + (i64::from(a::T_REQ_US) - i64::from(e::SLE_ACCESS_TOL_US)) * 4
        } else {
            0
        };
        (*(*p).r).retained.a1_close = if pt == 1 {
            rx_sync + request_close_us(&(&raw const a::pl_t_options_value).read()) * 4
        } else {
            0
        };
        let result = pl_t_traced_tx(p, first, seed as u32, bt, pt, data, n);
        trace!(p,c"pl_io_tx",c",\"job\":%llu,\"seed\":%d,\"btype\":%u,\"ptype\":%u,\"length\":%zu,\"gate\":%lld,\"rx_sync\":%lld,\"lead_us\":%.2f,\"result\":%d",(*(*p).r).job,seed,bt,pt,n,first,rx_sync,(first-head) as f64/4.0,result);
        if [-(pl::ENOBUFS as i32), -(pl::ETIME as i32)].contains(&result) {
            return result;
        }
        if result != 0 {
            pl_t_fail(p, c"pl_io_tx".as_ptr(), result);
            return -1;
        }
        if !gate.is_null() {
            gate.write(first);
        }
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_calibrate(p: *mut a::pl_t_app) -> i32 {
    use crate::pl_retained::sle_radio_pl_io_retained_self;
    use crate::radio_core::{radio_cal_clear, radio_cal_observe};
    use sle_crypto::engine_abi as e;
    unsafe {
        radio_cal_clear((&raw mut (*p).cal).cast());
        a::pl_t_tx_trace_begin(p, c"cal".as_ptr(), 0);
        if pl_t_ensure(p, 2424, 77, 0, 0, 0) != 0 {
            return -1;
        }
        for round in 0..2 {
            if (*p).cal.valid != 0 {
                break;
            }
            if round != 0 {
                a::pl_t_tx_trace_begin(p, c"cal".as_ptr(), 0);
                trace!(p, c"calibration_self_heal", c",\"rx_mhz\":2440");
                if pl_t_tune(p, 0, 2440) != 0 || pl_t_ensure(p, 2424, 77, 0, 0, 0) != 0 {
                    return -1;
                }
            }
            for trial in 0..12 {
                if (*p).cal.valid != 0 {
                    break;
                }
                if trial != 0 {
                    a::pl_t_tx_trace_begin(p, c"cal".as_ptr(), 0);
                }
                if pl_t_live(p) == 0 {
                    return -1;
                }
                crate::pl_radio::next_calibration_marker(&mut (*p).marker);
                a::pl_t_tx_phase_edge((*p).tx_active, a::JT_HEAD, 0);
                let head = pl_t_now(p);
                a::pl_t_tx_phase_edge((*p).tx_active, a::JT_HEAD, 1);
                (*(*p).tx_active).head = head;
                (*p).rx_min = head;
                let first = head + i64::from(a::pl_t_options_value.tx_lead_us + 1000) * 4;
                (*(*p).tx_active).first = first;
                if pl_t_traced_settle(p, a::JT_SUBMIT_SETTLE) != 0 {
                    return -1;
                }
                let result =
                    pl_t_traced_tx(p, first, 77, 0, 0, (*p).marker.as_ptr(), (*p).marker.len());
                if [-(pl::ENOBUFS as i32), -(pl::ETIME as i32)].contains(&result) {
                    continue;
                }
                if result != 0 {
                    pl_t_fail(p, c"pl_io_tx".as_ptr(), result);
                    return -1;
                }
                let tx_sync = first + crate::wave::radio_sync_in_wave();
                let until = sle_iio_now_ns() + 50_000_000;
                let mut found = false;
                while pl_t_live(p) != 0 && sle_iio_now_ns() < until && !found {
                    let mut f = a::sle_found_frame_t::default();
                    let got = pl_t_read_frame(p, &mut f);
                    if got < 0 {
                        return -1;
                    }
                    if got == 0 {
                        if pl_t_wait_poll(p, until, 100) < 0 {
                            return -1;
                        }
                        continue;
                    }
                    let v = &f.frame;
                    if !crate::pl_radio::is_calibration_marker(
                        v.broadcast_type,
                        v.packet_type,
                        &v.payload[..usize::from(v.payload_len).min(v.payload.len())],
                        &(*p).marker,
                    ) {
                        if sle_radio_pl_io_retained_self(
                            (*p).r.cast(),
                            (&raw const (*p).cal).cast(),
                            f.sample_index as i64,
                        ) != 0
                        {
                            (*(*p).r).retained.unexpected_self += 1;
                        } else {
                            (*(*p).r).retained.filtered += 1;
                        }
                        continue;
                    }
                    let rx = f.sample_index as i64;
                    if sle_radio_pl_io_retained_self(
                        (*p).r.cast(),
                        (&raw const (*p).cal).cast(),
                        rx,
                    ) == 0
                    {
                        (*(*p).r).retained.unexpected_self += 1;
                        continue;
                    }
                    let result = radio_cal_observe((&raw mut (*p).cal).cast(), tx_sync, rx);
                    trace!(p,c"calibration",c",\"trial\":%d,\"gate\":%lld,\"tx_sync\":%lld,\"rx_sync\":%lld,\"offset\":%lld,\"count\":%d,\"result\":\"%s\"",trial,first,tx_sync,rx,rx-tx_sync,(*p).cal.count,e::radio_result_name(result));
                    if result != 0 && result != e::radio_result_RADIO_OFFSET_JUMP as i32 {
                        (*p).reason = c"calibration_invalid".as_ptr();
                        return -1;
                    }
                    found = true;
                }
                if pl_t_traced_settle(p, a::JT_POST_SETTLE) != 0 {
                    return -1;
                }
                let result = sle_radio_pl_io_retained_finish((*p).r.cast());
                if result != 0 {
                    pl_t_fail(p, c"retained_marker_drain".as_ptr(), result);
                    return -1;
                }
                if !found {
                    trace!(p, c"calibration_miss", c",\"trial\":%d", trial);
                    radio_cal_clear((&raw mut (*p).cal).cast());
                }
                pl_t_pause_us(p, 5000);
            }
        }
        if (*p).cal.valid == 0 {
            if (*p).reason.is_null() {
                (*p).reason = c"calibration_failed".as_ptr();
            }
            return -1;
        }
        trace!(p, c"calibrated", c",\"offset\":%lld", (*p).cal.offset);
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_wait_sample(p: *mut a::pl_t_app, target: i64) -> i32 {
    if unsafe { wait_until_sample(p, target) }.is_some() {
        0
    } else {
        -1
    }
}

pub(super) unsafe fn wait_until_sample(p: *mut a::pl_t_app, target: i64) -> Option<i64> {
    unsafe {
        let r = (*p).r;
        while pl_t_live(p) != 0 {
            let start_ns = sle_iio_now_ns();
            let now = pl_t_now(p);
            if (*p).err != 0 || now >= target {
                return (pl_t_live(p) != 0).then_some(now);
            }
            if (*r).tx_state == LATE {
                pl_t_fail(p, c"pl_io_tx_late".as_ptr(), 0);
                return None;
            }
            if ((*r).tx_state == PENDING || (*r).io_backend.event_pending != 0)
                && pl_t_poll_tx(p) != 0
            {
                return None;
            }
            let now_ns = sle_iio_now_ns();
            let us = sample_pause_us(start_ns, now, target, now_ns)
                .min(remaining_us(now_ns, (*p).deadline_ns).min(MAX_WAIT_US) as c_long);
            if us == 0 {
                continue;
            }
            if (*r).io_backend.event_pending != 0 || (*r).retained.recovering != 0 {
                if pl_t_idle(p, us) < 0 {
                    return None;
                }
            } else {
                sleep_us(us);
            }
        }
        None
    }
}
pub(super) unsafe fn build_adv(
    primary: *mut u8,
    np: *mut usize,
    aux: *mut u8,
    na: *mut usize,
    aux_offset: u16,
    rsp_offset_us: u16,
) -> i32 {
    use sle_crypto::engine_abi as e;
    unsafe {
        let mut p = e::sle_bcast_pdu_t::default();
        e::sle_bcast_pdu_init(&mut p);
        p.present = (e::SLE_PRESENT_LOCAL_ID | e::SLE_PRESENT_RESOURCE) as u8;
        p.local_id = (&raw const a::pl_t_options_value.local).read();
        let word = e::sle_resource_word_t {
            channel: 22,
            unit: 0,
            offset: aux_offset,
            ..Default::default()
        };
        if e::sle_resource_word_encode(&word, &mut p.resource_word) != 0 {
            return -1;
        }
        np.write(e::sle_bcast_pdu_build(&p, primary, 256));
        e::sle_bcast_pdu_init(&mut p);
        p.present = e::SLE_PRESENT_LOCAL_ID as u8;
        p.local_id = (&raw const a::pl_t_options_value.local).read();
        let mut tlv = [0; 64];
        let resource = e::sle_access_resource_t {
            req_offset_us: a::T_REQ_US as _,
            req_max_len: sle_controller::access_policy::ACCESS_REQUEST_MAX,
            rsp_offset_us,
            count: 1,
            req_type: 1,
            ..Default::default()
        };
        let n = e::sle_access_resource_build(&resource, 1, tlv.as_mut_ptr(), tlv.len());
        if n == 0
            || e::sle_bcast_pdu_add_tlv(&mut p, e::SLE_TLV_DISC_ACCESS_CFG as u8, tlv.as_ptr(), n)
                != 0
        {
            return -1;
        }
        let name = b"\x01\x02\x01\x10\x0bsle_uart_server";
        if e::sle_bcast_pdu_add_tlv(
            &mut p,
            e::SLE_TLV_HIGH_LAYER as u8,
            name.as_ptr(),
            name.len(),
        ) != 0
        {
            return -1;
        }
        na.write(e::sle_bcast_pdu_build(&p, aux, 256));
        if *np == 0 || *np > 255 || *na == 0 || *na > 255 {
            -1
        } else {
            0
        }
    }
}
