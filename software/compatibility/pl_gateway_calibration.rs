// SPDX-License-Identifier: AGPL-3.0-only

//! G self-leak calibration and event/peer clock observations.
use crate::{
    iio::sle_iio_now_ns as mono,
    pl_gateway_radio::*,
    pl_radio::radio_cal_refresh,
    pl_retained::{sle_radio_pl_io_retained_finish, sle_radio_pl_io_retained_self},
    radio_core::{
        radio_access_lead_for_config, radio_access_response_lead_for_block, radio_cal_clear,
        radio_cal_fresh, radio_tx_index,
    },
    wave::radio_sync_in_wave,
};
use core::{
    ffi::{c_char, c_void},
    ptr,
};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_gateway_abi as a, runtime_abi as os};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_g_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_calibrate(ctx: *mut c_void) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let opt = (&raw const a::pl_g_options_value).read();
        let radio = (&raw mut (*p).r).cast();
        let cal = (&raw mut (*p).cal).cast();
        let err = sle_radio_pl_io_retained_finish(radio);
        if err != 0 {
            pl_g_fail(p, c"retained_calibration_drain".as_ptr(), err);
            return -1;
        }
        a::pl_g_retained_access_flush(p);
        (*p).r.retained.a1_open = 0;
        (*p).r.retained.a1_close = 0;
        let previous = (*p).cal;
        radio_cal_clear(cal);
        if pl_g_svc_tune(ctx, 1, 2424) != 0 || pl_g_ensure_rx(p, 2424, 77, 0, 0, 0) != 0 {
            return -1;
        }
        for round in 0..if a::pl_g_probe.count != 0 { 1 } else { 2 } {
            if (*p).cal.valid != 0 {
                break;
            }
            if round != 0 {
                (*p).cal_heals += 1;
                trace!(
                    p,
                    c"calibration_self_heal",
                    c",\"rx_mhz\":2440,\"heals\":%u",
                    (*p).cal_heals
                );
                if pl_g_svc_tune(ctx, 0, 2440) != 0 || pl_g_ensure_rx(p, 2424, 77, 0, 0, 0) != 0 {
                    return -1;
                }
            }
            for trial in 0..12 {
                if (*p).cal.valid != 0 {
                    break;
                }
                if pl_g_svc_live(ctx) == 0 {
                    return -1;
                }
                crate::pl_radio::next_calibration_marker(&mut (*p).marker);
                let now = pl_g_port_now(ctx);
                (*p).rx_min = now;
                let first = now + i64::from(opt.tx_lead_us + 1000) * 4;
                let sent = pl_g_send_frame(p, first, 77, 0, 0, (&raw const (*p).marker).cast(), 16);
                if sent == -(pl::ENOBUFS as i32) || sent == -(pl::ETIME as i32) {
                    continue;
                }
                if sent != 0 {
                    return -1;
                }
                let tx_sync = first + radio_sync_in_wave();
                let until = mono() + 50_000_000;
                let mut found = false;
                while pl_g_svc_live(ctx) != 0 && mono() < until {
                    let mut frame = e::sle_radio_rx::default();
                    let got = pl_g_svc_read(ctx, (*p).seq, &mut frame, 0);
                    if got < 0 {
                        return -1;
                    }
                    if got == 0 {
                        if pl_g_wait_poll(p, until, 200) < 0 {
                            return -1;
                        }
                        continue;
                    }
                    let v = &frame.f.frame;
                    if !crate::pl_radio::is_calibration_marker(
                        v.broadcast_type,
                        v.packet_type,
                        &v.payload[..usize::from(v.payload_len).min(v.payload.len())],
                        &(*p).marker,
                    ) {
                        if sle_radio_pl_io_retained_self(
                            radio,
                            cal.cast(),
                            frame.f.sample_index as i64,
                        ) != 0
                        {
                            (*p).r.retained.unexpected_self += 1;
                        } else {
                            (*p).r.retained.filtered += 1;
                        }
                        continue;
                    }
                    let rx = frame.f.sample_index as i64;
                    if sle_radio_pl_io_retained_self(radio, cal.cast(), rx) == 0 {
                        (*p).r.retained.unexpected_self += 1;
                        continue;
                    }
                    let mut err = if a::pl_g_probe.dynamic_aux != 0 && previous.valid != 0 {
                        // Renew a previously established three-marker offset with the current
                        // marker's independent DAC/ADC witness and the original drift tolerance.
                        let mut refreshed = previous;
                        let status = radio_cal_refresh((&raw mut refreshed).cast(), tx_sync, rx);
                        if status == 0 {
                            (*p).cal = refreshed;
                        }
                        status
                    } else {
                        pl_g_svc_observe_cal(ctx, tx_sync, rx)
                    };
                    if err == 0
                        && previous.valid != 0
                        && (rx - tx_sync - previous.offset).abs() > i64::from(e::RADIO_OFFSET_TOL)
                    {
                        err = e::radio_result_RADIO_OFFSET_JUMP as i32;
                        radio_cal_clear(cal);
                    }
                    trace!(p,c"calibration",c",\"trial\":%d,\"gate\":%lld,\"tx_sync\":%lld,\"rx_sync\":%lld,\"offset\":%lld,\"count\":%d,\"result\":\"%s\",\"previous_offset\":%lld,\"previous_valid\":%s",trial,first,tx_sync,rx,rx-tx_sync,(*p).cal.count,e::radio_result_name(err),previous.offset,if previous.valid!=0{c"true"}else{c"false"}.as_ptr());
                    if err != 0 {
                        if err != e::radio_result_RADIO_OFFSET_JUMP as i32 || previous.valid != 0 {
                            (*p).g.reason = if err == e::radio_result_RADIO_OFFSET_JUMP as i32 {
                                c"calibration_offset_jump"
                            } else {
                                c"calibration_invalid"
                            }
                            .as_ptr();
                            return -1;
                        }
                        trace!(p, c"calibration_restart", c",\"trial\":%d", trial);
                    }
                    found = true;
                    break;
                }
                if pl_g_tx_settle(p) != 0 {
                    return -1;
                }
                let err = sle_radio_pl_io_retained_finish(radio);
                if err != 0 {
                    pl_g_fail(p, c"retained_marker_drain".as_ptr(), err);
                    return -1;
                }
                if !found {
                    trace!(p, c"calibration_miss", c",\"trial\":%d", trial);
                    radio_cal_clear(cal);
                }
                os::nanosleep(
                    &os::timespec {
                        tv_sec: 0,
                        tv_nsec: 5_000_000,
                    },
                    ptr::null_mut(),
                );
            }
        }
        if (*p).cal.valid == 0 {
            (*p).g.reason = c"calibration_failed".as_ptr();
            return -1;
        }
        trace!(
            p,
            c"calibrated",
            c",\"offset\":%lld,\"last_sample\":%lld,\"heals\":%u",
            (*p).cal.offset,
            (*p).cal.last_sample,
            (*p).cal_heals
        );
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_cal_fresh(ctx: *mut c_void, sample: i64, ttl: i64) -> i32 {
    unsafe {
        radio_cal_fresh(
            (&raw const (*ctx.cast::<a::pl_g_app>()).cal).cast(),
            sample,
            ttl,
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_peer_observe(p: *mut a::pl_g_app, nominal: i64, anchor: i64) {
    unsafe {
        let c = &raw mut (*p).peer_clock;
        let applied = (*c).offset;
        let limited = (*c).slew_limited;
        if e::sle_peer_clock_observe(
            c.cast(),
            nominal,
            anchor,
            i64::from(a::PL_WINDOW_US) * 4,
            (*p).peer_bound,
            8,
            (*p).peer_tracking,
        ) != 0
        {
            return;
        }
        (*p).peer_pending = 1;
        let n = (*p).active;
        if !n.is_null() {
            (*n).peer_error = anchor - nominal - applied;
            (*n).peer_error_valid = 1;
            (*n).peer_offset_next = (*c).offset;
            (*n).peer_slew_limited = i32::from((*c).slew_limited != limited);
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_peer_summary(p: *mut a::pl_g_app) {
    unsafe {
        let c = &(*p).peer_clock;
        trace!(p,c"peer_tracking_summary",c",\"enabled\":%d,\"received\":%llu,\"final_offset\":%lld,\"error_min\":%lld,\"error_max\":%lld,\"fit_valid\":%d,\"drift_ppm\":%.9f,\"slew_limited\":%llu,\"half_window\":%lld,\"offset_bound\":%lld,\"slew\":8,\"anchor_transfer\":%d,\"anchor_samples\":%lld,\"anchor_ns\":%lld,\"anchor_step_max\":%lld,\"residual_min\":%lld,\"residual_max\":%lld",(*p).peer_tracking,c.received,c.offset,if c.received!=0{c.error_min}else{i64::MIN},if c.received!=0{c.error_max}else{i64::MIN},i32::from(c.sxx>0.0),e::sle_peer_clock_ppm((c as *const a::sle_peer_clock_t).cast()),c.slew_limited,i64::from(a::PL_WINDOW_US)*4,(*p).peer_bound,i32::from(a::pl_g_options_value.anchor_transfer!=0 && !(*p).peer_link.is_null() && a::pl_g_options_value.order==0),c.anchor_samples,c.anchor_ns,c.anchor_step_max,c.offset_min,c.offset_max);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_cal_refresh(p: *mut a::pl_g_app, tx: i64, rx: i64) -> i32 {
    unsafe {
        let error = rx - tx - (*p).cal.offset;
        if (*p).cal_refreshes == 0 && (*p).cal_drifts == 0 {
            (*p).cal_self_min = error;
            (*p).cal_self_max = error;
        }
        (*p).cal_self_min = (*p).cal_self_min.min(error);
        (*p).cal_self_max = (*p).cal_self_max.max(error);
        if crate::pl_connection_rate::calibrate(
            &mut *(&raw mut (*p).r).cast(),
            &mut *(&raw mut (*p).cal).cast(),
            tx,
            rx,
        ) != e::radio_result_RADIO_OK as i32
        {
            (*p).cal_drifts += 1;
            (*p).g.reason = c"calibration_drift".as_ptr();
            return -1;
        }
        (*p).cal_refreshes += 1;
        (*p).cal_refresh_last = rx;
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_access_lead(ctx: *mut c_void) -> i64 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        if a::pl_g_probe.count != 0 {
            i64::from(e::RADIO_BLOCK)
                + i64::from(a::pl_g_options_value.tx_lead_us) * 4
                + i64::from(e::RADIO_BLOCK / 2)
                + (*p).cal.offset.abs()
                + radio_sync_in_wave()
        } else {
            radio_access_lead_for_config(e::RADIO_BLOCK, e::RADIO_ACCESS_DEPTH)
        }
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn pl_g_svc_response_lead(_ctx: *mut c_void, tx: i32) -> i64 {
    radio_access_response_lead_for_block(tx, e::RADIO_BLOCK)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_tx_index(
    ctx: *mut c_void,
    sync: i64,
    head: i64,
    start: *mut i64,
) -> i32 {
    unsafe {
        radio_tx_index(
            (&raw const (*ctx.cast::<a::pl_g_app>()).cal).cast(),
            sync,
            head,
            start,
        )
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_access_slack(
    ctx: *mut c_void,
    plan: *const a::sle_access_plan_t,
    stage: *const c_char,
    now: i64,
    tx: i64,
    rx: i64,
) {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        (*p).g.selected_plan = *plan;
        if (*p).g.n_slack as usize >= (*p).g.slack.len() {
            pl_g_fail(p, c"access_trace_capacity".as_ptr(), -(pl::ENOSPC as i32));
            return;
        }
        (*p).g.slack[(*p).g.n_slack as usize] = a::sle_g_slack_trace {
            stage,
            mono: mono(),
            now,
            tx_slack: tx,
            rx_slack: rx,
            cal_sample: (*p).cal.last_sample,
            submitted: (*p).g.request_submitted,
        };
        (*p).g.n_slack += 1;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_access_flush(ctx: *mut c_void) {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        a::pl_g_retained_access_flush(p);
        if (*p).g.primary_pending != 0 {
            pl_g_log_frame(
                p,
                c"primary".as_ptr(),
                (&raw const (*p).g.selected_primary.f).cast(),
            );
            (*p).g.primary_pending = 0;
        }
        let plan = &(*p).g.selected_plan;
        for i in 0..(*p).g.n_slack as usize {
            let s = &(*p).g.slack[i];
            trace!(p,c"access_slack",c",\"stage\":\"%s\",\"aux_mhz\":%d,\"aux_channel\":%d,\"now\":%lld,\"tx_slack_us\":%.2f,\"rx_slack_us\":%.2f,\"observed_mono_ns\":%lld,\"deferred_log\":true",s.stage,plan.aux_mhz,i32::from(plan.aux_channel),s.now,s.tx_slack as f64/4.0,s.rx_slack as f64/4.0,s.mono);
        }
        (*p).g.n_slack = 0;
        os::fflush((*p).log.cast());
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_stop(ctx: *mut c_void) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let err = crate::pl_event::sle_radio_pl_io_stop((&raw mut (*p).r).cast());
        (*p).quiet = 0;
        trace!(p, c"pl_io_stop", c",\"result\":%d", err);
        err
    }
}
