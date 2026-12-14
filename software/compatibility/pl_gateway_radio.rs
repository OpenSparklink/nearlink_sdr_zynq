// SPDX-License-Identifier: AGPL-3.0-only

//! PL G radio port and access services. Driver receipts remain authoritative.
use crate::{
    iio::sle_iio_now_ns as mono,
    pl_fastlock::sle_radio_pl_io_tune,
    pl_radio::{sle_radio_pl_io_now, sle_radio_pl_io_start, sle_radio_pl_io_start_a2},
    pl_retained::{
        retained_read, sle_radio_pl_io_retained_finish, sle_radio_pl_io_retained_idle,
        sle_radio_pl_io_retained_scan, sle_radio_pl_io_retained_self,
    },
    pl_tx::{sle_radio_pl_io_tx, sle_radio_pl_io_tx_poll},
    pl_wait::{MAX_WAIT_US, remaining_us, sample_deadline_ns, wait_readable},
};
use core::ffi::{c_char, c_long, c_void};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_gateway_abi as a};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_g_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
const PENDING: i32 = pl::SLE_PL_IO_TX_PENDING as i32;
static mut MUTE: i32 = 0;
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_fail(p: *mut a::pl_g_app, reason: *const c_char, err: i32) {
    unsafe {
        if (*p).quiet != 0 && (*p).deferred_error.is_null() {
            (*p).deferred_error = reason;
            (*p).deferred_errno = err;
            (*p).deferred_reject = (*p).r.io_backend.reject;
            (*p).deferred_event = (*p).r.io_backend.event_id;
            (*p).deferred_command = (*p).r.io_backend.event_command;
        }
        if (*p).g.reason.is_null() || err == 0 {
            (*p).g.reason = reason;
        }
        trace!(
            p,
            c"pl_io_error", c",\"reason\":\"%s\",\"errno\":%d", reason, -err
        );
        (*p).err = 1;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_port_now(ctx: *mut c_void) -> i64 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let mut sample = 0;
        let err = sle_radio_pl_io_now((&raw mut (*p).r).cast(), &mut sample);
        if err != 0 {
            pl_g_fail(p, c"pl_io_observe".as_ptr(), err);
            0
        } else {
            sample
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_port_tx_head(ctx: *mut c_void) -> i64 {
    unsafe { pl_g_port_now(ctx) + i64::from(a::pl_g_options_value.tx_lead_us) * 4 }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_port_mute(_ctx: *mut c_void) -> i32 {
    unsafe { MUTE }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_port_set_mute(_ctx: *mut c_void, v: i32) {
    unsafe {
        MUTE = v;
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn pl_g_port_depth(_ctx: *mut c_void) -> i32 {
    e::RADIO_ACCESS_DEPTH as i32
}
#[unsafe(no_mangle)]
pub extern "C" fn pl_g_port_caps(_ctx: *mut c_void) -> u32 {
    e::sle_radio_cap_SLE_RADIO_CAP_PL_SAMPLE_COUNTER
        | e::sle_radio_cap_SLE_RADIO_CAP_PL_TX_AT_SAMPLE
        | e::sle_radio_cap_SLE_RADIO_CAP_PL_TX_STATUS
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_interrupted(_ctx: *mut c_void) -> i32 {
    unsafe { i32::from((&raw const a::pl_g_interrupted).read_volatile() != 0) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_live(ctx: *mut c_void) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let interrupted = pl_g_svc_interrupted(ctx) != 0;
        if !interrupted && (*p).err == 0 && mono() >= (*p).deadline_ns && (*p).g.reason.is_null() {
            (*p).g.reason = c"time_budget".as_ptr();
        }
        i32::from(!interrupted && (*p).err == 0 && mono() < (*p).deadline_ns)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_pause(ctx: *mut c_void) {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let mut deadline = (*p).g.deadline;
        if (*p).r.io_backend.event_pending != 0 {
            deadline = deadline.min((*p).r.event_deadline_ns as i64 + 1);
        } else if (*p).r.retained.scan_repeat != 0 {
            // An unadmitted scan has no fd notification. Bound its retry.
            deadline = deadline.min(mono() + MAX_WAIT_US * 1000);
        }
        if (*p).r.retained.scan_repeat != 0 && (*p).cal.valid != 0 {
            let start_ns = mono();
            let now = pl_g_port_now(ctx);
            let expiry = (*p).cal.last_sample + i64::from(e::RADIO_FS / 4) + 1;
            // Dynamic discovery can continue with stale calibration.
            if now < expiry {
                deadline = deadline.min(sample_deadline_ns(start_ns, now, expiry));
            }
        }
        pl_g_wait_poll(p, deadline, 1);
    }
}

unsafe fn pl_g_idle(p: *mut a::pl_g_app, us: c_long) -> i32 {
    unsafe {
        let rc = sle_radio_pl_io_retained_idle((&raw mut (*p).r).cast(), us);
        if rc < 0 {
            pl_g_fail(p, c"pl_io_poll".as_ptr(), rc);
        }
        rc
    }
}

pub(super) unsafe fn pl_g_wait_poll(p: *mut a::pl_g_app, deadline_ns: i64, min_us: i64) -> i32 {
    unsafe {
        let rc = wait_readable(
            (&raw mut (*p).r).cast(),
            deadline_ns.min((*p).deadline_ns),
            min_us,
            || pl_g_svc_live(p.cast()) != 0,
        );
        if rc < 0 {
            pl_g_fail(p, c"pl_io_poll".as_ptr(), rc);
        }
        rc
    }
}

pub(super) unsafe fn pl_g_wait_sample(ctx: *mut c_void, target: i64) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        while pl_g_svc_live(ctx) != 0 {
            let start_ns = mono();
            let now = pl_g_port_now(ctx);
            if (*p).err != 0 || now >= target {
                break;
            }
            let rc = pl_g_wait_poll(p, sample_deadline_ns(start_ns, now, target), 1);
            if rc < 0 {
                return -1;
            }
            // A compact event can publish before its deferred read. Hand it
            // straight to the collector instead of waiting on a readable fd.
            if rc > 0
                || (*p).r.retained.stage != 0
                || ((*p).r.io_backend.event_pending == 0 && (*p).r.retained.queued != 0)
            {
                break;
            }
        }
        if pl_g_svc_live(ctx) != 0 { 0 } else { -1 }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn pl_g_svc_mono(_ctx: *mut c_void) -> i64 {
    unsafe { mono() }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_tx_settle(p: *mut a::pl_g_app) -> i32 {
    unsafe {
        let deadline = mono() + MAX_WAIT_US * 1000;
        loop {
            if (*p).r.tx_state != PENDING {
                break;
            }
            if pl_g_svc_interrupted(p.cast()) != 0 || pl_g_poll_tx(p) != 0 {
                return -1;
            }
            let now = mono();
            if now > deadline {
                pl_g_fail(p, c"pl_io_tx_not_terminal".as_ptr(), 0);
                return -1;
            }
            if (*p).r.tx_state != PENDING {
                break;
            }
            let rem_us = remaining_us(now, deadline);
            if pl_g_idle(p, rem_us.clamp(200, MAX_WAIT_US) as c_long) < 0 {
                return -1;
            }
        }
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_ensure_rx(
    p: *mut a::pl_g_app,
    mhz: i32,
    seed: i32,
    connect: i32,
    lid: u32,
    crc: u32,
) -> i32 {
    unsafe {
        let radio = (&raw mut (*p).r).cast();
        let err = sle_radio_pl_io_retained_finish(radio);
        if err != 0 {
            pl_g_fail(p, c"retained_context_drain".as_ptr(), err);
            return -1;
        }
        if (*p).r.dynamic_aux != 0 && (*p).r.nslots != 0 && mhz == 2424 && connect == 0 {
            // A skipped AUX window is now terminal and its frames have been reclaimed.
            // Export this window before scanning or buffering the next AUX transaction.
            a::pl_g_retained_access_flush(p);
        }
        let n = (*p).active;
        if !n.is_null() && (*n).tune_start_ns == 0 {
            (*n).tune_start_ns = mono();
        }
        let err = sle_radio_pl_io_tune(radio, 0, mhz);
        if !n.is_null() {
            (*n).tune_end_ns = mono();
            (*n).rx_start_ns = mono();
        }
        if err != 0 {
            pl_g_fail(p, c"pl_io_rx_tune".as_ptr(), err);
            return -1;
        }
        let event_seed = (*p).r.io_backend.event_rx_seed != 0;
        if (*p).r.running == 0
            || ((*p).r.io_backend.tx_lmac == 0 && !event_seed && (*p).r.seed != seed as u32)
            || ((*p).r.link == 0) != (connect == 0)
            || (connect != 0 && ((*p).r.lid != lid || (*p).r.crc_init != crc & 0xffffff))
        {
            if pl_g_tx_settle(p) != 0 {
                return -1;
            }
            if !n.is_null() {
                (*n).rx_restarted = 1;
            }
            let err = if connect != 0 {
                (*p).r.connection_bw = (*p).g.peer.txi.first_bw;
                (*p).r.connection_format = (*p).g.peer.txi.first_frame_type;
                (*p).r.ft2_pilot4 = u8::from(
                    (*p).g.peer.txi.first_frame_type == 1 && (*p).g.peer.txi.first_pilot == 0,
                );
                sle_radio_pl_io_start_a2(radio, seed as u32, lid, crc & 0xffffff, 0)
            } else {
                sle_radio_pl_io_start(radio, seed as u32)
            };
            if err != 0 {
                pl_g_fail(
                    p,
                    if connect != 0 {
                        c"pl_io_start_a2"
                    } else {
                        c"pl_io_start"
                    }
                    .as_ptr(),
                    err,
                );
                return -1;
            }
        }
        if event_seed {
            (*p).r.seed = seed as u32;
        }
        if !n.is_null() {
            (*n).rx_end_ns = mono();
        }
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_send_frame(
    p: *mut a::pl_g_app,
    first: i64,
    seed: i32,
    bt: u32,
    pt: u32,
    data: *const u8,
    n: usize,
) -> i32 {
    unsafe {
        let now = pl_g_port_now(p.cast());
        if pl_g_svc_live(p.cast()) == 0 {
            return -1;
        }
        if a::pl_g_probe.count != 0
            && pt == 4
            && (a::pl_g_probe.sync < 0
                || seed != a::pl_g_probe.channel
                || first - now < i64::from(a::pl_g_options_value.tx_lead_us) * 4)
        {
            pl_g_fail(p, c"request_gate_guard".as_ptr(), 0);
            return -1;
        }
        let err = sle_radio_pl_io_tx(
            (&raw mut (*p).r).cast(),
            first,
            seed as u32,
            bt,
            pt,
            data,
            n,
        );
        (*p).g.command_submitted = i32::from((*p).r.tx_state == PENDING);
        trace!(p,c"pl_io_tx",c",\"job\":%llu,\"seed\":%d,\"btype\":%u,\"ptype\":%u,\"length\":%zu,\"gate\":%lld,\"now_before\":%lld,\"lead_us\":%.2f,\"after_fire_us\":%.2f,\"result\":%d",(*p).r.job,seed,bt,pt,n,first,now,(first-now) as f64/4.0,(first-pl_g_port_now(p.cast())) as f64/4.0,err);
        if err == -(pl::ENOBUFS as i32) || err == -(pl::ETIME as i32) {
            return err;
        }
        if a::pl_g_probe.count != 0 && err == -(pl::EDQUOT as i32) && (*p).r.requests_fired == 0 {
            (*p).g.reason = c"access_marker_budget".as_ptr();
            trace!(
                p,
                c"access_marker_budget",
                c",\"markers\":%u",
                (*p).r.markers_fired
            );
            return err;
        }
        if err != 0 {
            pl_g_fail(p, c"pl_io_tx".as_ptr(), err);
            return -1;
        }
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_issue(
    ctx: *mut c_void,
    c: *mut e::sle_ll_g_command,
    _timeout: i64,
) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let c = &mut *c;
        if !(0..=127).contains(&c.seed) {
            pl_g_fail(p, c"pl_io_seed_range".as_ptr(), 0);
            return -1;
        }
        let arm_first = a::pl_g_probe.arm_aux_first != 0
            && (*p).r.nslots != 0
            && c.frame.is_null()
            && c.rx_end != i64::MAX
            && c.connect == 0;
        // EVENT carries the new seed in the continuing broadcast sample epoch.
        // Keep the primary LO through submission; no RX records are consumed here.
        let setup_mhz = if arm_first { (*p).r.rx_mhz } else { c.mhz };
        if pl_g_ensure_rx(p, setup_mhz, c.seed, c.connect, c.lid, c.crc) != 0 {
            return -1;
        }
        (*p).seq += 1;
        c.seq = (*p).seq;
        (*p).rx_min = c.rx_start.max(0);
        let radio = (&raw mut (*p).r).cast();
        let err = sle_radio_pl_io_retained_finish(radio);
        if err != 0 {
            pl_g_fail(p, c"retained_phase_drain".as_ptr(), err);
            return -1;
        }
        if c.frame.is_null() {
            let close = if c.rx_end == i64::MAX {
                i64::MAX
            } else {
                c.rx_start + 1080
            };
            let err = sle_radio_pl_io_retained_scan(radio, c.rx_start, close);
            if c.rx_end == i64::MAX && c.connect == 0 && (*p).r.dynamic_aux != 0 {
                // The first SCAN binds the capabilities for this broadcast epoch.
                a::pl_g_probe.arm_aux_first = i32::from((*p).r.io_backend.event_rx_seed != 0);
            }
            if err != 0 && err != -(pl::ENOBUFS as i32) && err != -(pl::ETIME as i32) {
                pl_g_fail(p, c"retained_scan_submit".as_ptr(), err);
            }
            if err == -(pl::ENOBUFS as i32) || err == -(pl::ETIME as i32) {
                if (*p).r.io_backend.event_pending != 0 {
                    pl_g_fail(p, c"retained_scan_ownership".as_ptr(), err);
                    return err;
                }
                if c.rx_end == i64::MAX {
                    return 0;
                }
                trace!(
                    p,
                    c"pl_io_rx_not_admitted",
                    c",\"error\":%d,\"seed\":%d,\"open\":%lld,\"submit_slack\":%lld",
                    err,
                    c.seed,
                    c.rx_start,
                    (*p).r.submit_slack
                );
                return e::SLE_LL_G_RX_NOT_ADMITTED as i32;
            }
            if err == 0
                && (*p).r.dynamic_aux != 0
                && (*p).r.nslots != 0
                && c.rx_end != i64::MAX
                && c.connect == 0
            {
                // The PL already owns the timed AUX RX, prepare only the inactive TX profile.
                // Record the actual RX admission time before doing the TX-side SPI work.
                a::pl_g_probe.armed = pl_g_port_now(ctx);
                if arm_first {
                    a::pl_g_probe.tune_start = pl_g_port_now(ctx);
                    if pl_g_svc_tune(ctx, 0, c.mhz) != 0 {
                        return -1;
                    }
                    a::pl_g_probe.recalled = pl_g_port_now(ctx);
                    let ready = a::pl_g_probe.recalled + 400 + i64::from(e::RADIO_BLOCK);
                    if ready >= c.rx_start || a::pl_g_probe.armed >= c.rx_start {
                        // Discard all records of this unqualified RX window before retuning.
                        let drain = crate::pl_retained::finish_rejected_scan(radio);
                        if drain != 0 {
                            pl_g_fail(p, c"late_aux_drain".as_ptr(), drain);
                            return -1;
                        }
                        return 0;
                    }
                }
                if let Err(e) = crate::pl_fastlock::prepare_aux_tx(&mut *radio, c.mhz) {
                    pl_g_fail(p, c"aux_tx_profile_load".as_ptr(), e);
                    return -1;
                }
            }
            return err;
        }
        let response = c.rx_end - 2400;
        (*p).r.retained.a1_open = response - 540;
        (*p).r.retained.a1_close = response + 540;
        let err = sle_radio_pl_io_tune(radio, 1, c.mhz);
        if err != 0 {
            pl_g_fail(p, c"pl_io_tx_tune".as_ptr(), err);
            return -1;
        }
        pl_g_send_frame(
            p,
            c.tx_start,
            c.seed,
            u32::from(c.frame_btype),
            u32::from(c.frame_ptype),
            c.frame,
            c.frame_len,
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_tune(ctx: *mut c_void, tx: i32, mhz: i32) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let n = (*p).active;
        if !n.is_null() && (*n).tune_start_ns == 0 {
            (*n).tune_start_ns = mono();
        }
        let err = sle_radio_pl_io_tune((&raw mut (*p).r).cast(), tx, mhz);
        if !n.is_null() {
            (*n).tune_end_ns = mono();
            if tx != 0 {
                (*n).tx_tune_ns = (*n).tune_end_ns - (*n).tune_start_ns;
            }
        }
        if err != 0 {
            pl_g_fail(
                p,
                if tx != 0 {
                    c"pl_io_tx_tune"
                } else {
                    c"pl_io_rx_tune"
                }
                .as_ptr(),
                err,
            );
            -1
        } else {
            0
        }
    }
}
unsafe fn terminal_observe(p: *mut a::pl_g_app, before: i32) -> i32 {
    unsafe {
        if before == PENDING && (*p).r.tx_state != PENDING {
            let t = a::pl_g_tx_record {
                job: (*p).r.job,
                state: (*p).r.tx_state,
                code: (*p).r.tx_code,
                action: (*p).r.io_backend.event_action,
                gate: (*p).r.tx_first,
                first_dac: (*p).r.tx_actual,
                observed_ns: mono(),
            };
            if a::pl_g_retained_access_observation(p) != 0 {
                if (*p).access_tx_valid != 0 {
                    (*p).r.retained.trace_overflow += 1;
                    pl_g_fail(
                        p,
                        c"access_tx_trace_capacity".as_ptr(),
                        -(pl::ENOSPC as i32),
                    );
                    return -1;
                }
                (*p).access_tx = t;
                (*p).access_tx_valid = 1;
            } else {
                a::pl_g_tx_terminal_log(p, &t, 0);
            }
        }
        if (*p).r.tx_state == pl::SLE_PL_IO_TX_LATE as i32 {
            pl_g_fail(p, c"pl_io_tx_late".as_ptr(), 0);
            -1
        } else {
            0
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_poll_tx(p: *mut a::pl_g_app) -> i32 {
    unsafe {
        let before = (*p).r.tx_state;
        let err = sle_radio_pl_io_tx_poll((&raw mut (*p).r).cast());
        if err != 0 {
            pl_g_fail(p, c"pl_io_tx_status".as_ptr(), err);
            -1
        } else {
            terminal_observe(p, before)
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_read(
    ctx: *mut c_void,
    seq: u32,
    rx: *mut e::sle_radio_rx,
    _log_current: i32,
) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let rx = &mut *rx;
        if (*p).r.link == 0 && pl_g_poll_tx(p) != 0 {
            return -1;
        }
        let before = (*p).r.tx_state;
        let radio = (&raw mut (*p).r).cast();
        let got = retained_read(radio, (*p).rx_min, (&raw mut rx.f).cast());
        if got < 0 {
            pl_g_fail(p, c"pl_io_read".as_ptr(), got);
            return -1;
        }
        if a::pl_g_retained_access_observation(p) != 0 && terminal_observe(p, before) != 0 {
            return -1;
        }
        if got != 0
            && (*p).r.link == 0
            && (*p).r.retained.a1_open > 0
            && (*p).r.io_backend.event_action == pl::SLIO_TX_FIRST_RX
        {
            let v = &rx.f.frame;
            let own = sle_radio_pl_io_retained_self(
                radio,
                (&raw const (*p).cal).cast(),
                rx.f.sample_index as i64,
            ) != 0;
            let request = v.kind == e::sle_frame_kind_t_SLE_FRAME_BROADCAST
                && v.broadcast_type == 1
                && u32::from(v.packet_type) == e::SLE_PTYPE_ACCESS_REQ
                && v.payload_len == 84
                && v.payload[..84] == (&(*p).g.request)[..84];
            if own != request {
                (*p).r.retained.unexpected_self += 1;
                return 0;
            }
        }
        rx.seq = seq;
        rx.cfo_hz = f64::NAN;
        got
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_log_frame(
    p: *mut a::pl_g_app,
    kind: *const c_char,
    f: *const e::sle_found_frame_t,
) {
    unsafe {
        let f = &*f;
        let mut hex = [0; 33];
        crate::g_engine::hex(
            &mut hex,
            f.frame.payload.as_ptr(),
            usize::from(f.frame.payload_len).min(16),
        );
        a::pl_g_record(p,kind,c",\"sample\":%llu,\"mhz\":%d,\"seed\":%u,\"btype\":%u,\"ptype\":%u,\"length\":%u,\"phase\":%d,\"%s\":\"%s\"".as_ptr(),f.sample_index,f.channel_mhz,u32::from(f.frame.seed),u32::from(f.frame.broadcast_type),u32::from(f.frame.packet_type),u32::from(f.frame.length),f.phase,if a::pl_g_probe.count!=0{c"payload"}else{c"payload16"}.as_ptr(),hex.as_ptr());
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_frame_record(
    ctx: *mut c_void,
    _seq: u32,
    rx: *const e::sle_radio_rx,
    _mono: i64,
) {
    unsafe {
        pl_g_log_frame(ctx.cast(), c"frame".as_ptr(), &raw const (*rx).f);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_observe_cal(ctx: *mut c_void, tx: i64, rx: i64) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let err = crate::radio_core::radio_cal_observe((&raw mut (*p).cal).cast(), tx, rx);
        if err != 0 {
            trace!(p,c"calibration_failure",c",\"tx_sync\":%lld,\"rx_sync\":%lld,\"candidate_offset\":%lld,\"offset\":%lld,\"result\":\"%s\"",tx,rx,rx-tx,(*p).cal.offset,e::radio_result_name(err));
        }
        err
    }
}

#[cfg(test)]
mod tests {
    extern crate std;

    use super::*;
    use std::{boxed::Box, io::Write, os::fd::AsRawFd, os::unix::net::UnixStream};

    #[test]
    fn access_wait_obeys_ll_deadline_and_wakes_on_event_fd() {
        let (reader, mut writer) = UnixStream::pair().unwrap();
        writer.write_all(&[1]).unwrap();
        unsafe {
            let mut app = Box::<a::pl_g_app>::new_zeroed().assume_init();
            app.r.fd = reader.as_raw_fd();
            app.r.io_backend.retained = 1;
            app.r.io_backend.event_pending = 1;
            app.deadline_ns = mono() + 1_000_000_000;
            app.r.event_deadline_ns = app.deadline_ns as u64;
            app.g.deadline = mono();
            pl_g_svc_pause((&raw mut *app).cast());
            assert_eq!(app.r.retained.poll_ready, 0);
            app.g.deadline = app.deadline_ns;
            pl_g_svc_pause((&raw mut *app).cast());
            assert_eq!(app.r.retained.poll_ready, 1);
            assert_eq!(app.r.retained.idle_ready, 1);
            assert_eq!(app.err, 0);
        }
    }
}
