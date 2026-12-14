// SPDX-License-Identifier: AGPL-3.0-only

//! PL T advertising and access admission using observed, sample-domain timing.
use crate::{
    iio::sle_iio_now_ns, pl_retained::sle_radio_pl_io_retained_self, pl_terminal_cli::direct_ft2,
    pl_terminal_radio::*, pl_tx::sle_radio_pl_io_tx_samples, pl_wait::sample_deadline_ns,
    radio_core::radio_cal_observe,
};
use core::ptr;
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_terminal_abi as a, runtime_abi as os};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_t_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
fn us(n: i64) -> i64 {
    n * 4
}

// From the last A1 DAC sample through PL acceptance of the first A2
// reservation. The 5.2 ms budget covers the measured 4.60 ms startup path.
const FIXED_16M_FIRST_A2_SETUP_US: i64 = 5_200;
// The direct path also binds PL and loads, selects and settles its first slot.
const DIRECT_FT2_FIRST_A2_SETUP_US: i64 = 10_000;

fn first_a2_budget_us(opt: &a::pl_t_options, compact_g_first: bool) -> i64 {
    let prepare_us = i64::from(opt.prepare_us + opt.fire_us + opt.guard_us);
    if direct_ft2(opt) || (opt.fixed_16m != 0 && compact_g_first) {
        let setup = if direct_ft2(opt) {
            DIRECT_FT2_FIRST_A2_SETUP_US
        } else {
            FIXED_16M_FIRST_A2_SETUP_US
        };
        let pl_guard_us = (i64::from(pl::SLE_PL_IO_EVENT_GUARD) + 3) / 4;
        return setup + prepare_us.max(pl_guard_us) + i64::from(a::PEER_WINDOW_US);
    }
    i64::from(opt.recover_us) + prepare_us
}

fn first_a2_slack(
    event0: i64,
    response_end: i64,
    budget_us: i64,
    g_first: bool,
    offset: i64,
) -> i64 {
    // The fixed-rate reply budget includes the RX half-window and submit guard.
    // Only a T-first transmission needs a DAC gate ahead of the sync sample.
    let target = if g_first {
        event0
    } else {
        event0 - crate::wave::radio_sync_in_wave() - offset
    };
    target - response_end - us(budget_us)
}

fn compact_terminal_request(opt: &a::pl_t_options, present: u8) -> bool {
    present == 0x11
        && (opt.plain_terminal != 0
            || (opt.secure_terminal != 0
                && (opt.live_phy != 0 || opt.fixed_16m != 0 || opt.dual_peer != 0)))
}
fn deferred(result: i32) -> bool {
    [-(pl::ENOBUFS as i32), -(pl::ETIME as i32)].contains(&result)
}
unsafe fn reject(p: *mut a::pl_t_app, rsp_sync: i64, admission: i32, retry: bool) -> i32 {
    unsafe {
        let reason = e::sle_reply_admission_reason(admission);
        (*p).access_diag.stage = c"reject_pending".as_ptr();
        (*p).access_diag.admission = admission;
        (*p).access_diag.reject_reason = reason;
        trace!(
            p,
            c"access_request_reject",
            c",\"reason\":\"admission_rejected\",\"detail\":\"%s\",\"air_reason\":%d",
            e::sle_reply_admission_name(admission),
            reason
        );
        if reason <= 0 {
            (*p).reason = c"access_reject_unmapped".as_ptr();
            trace!(
                p,
                c"access_reject_response_failed",
                c",\"reason\":\"%s\"",
                (*p).reason
            );
            return -1;
        }
        let sent = 'response: {
            let mut data = [0; 64];
            let rsp = sle_controller::access_policy::connection_response(
                (*p).peer,
                (*p).txi.first_bw,
                (*p).txi.first_frame_type,
                (*p).txi.first_pilot,
                reason as u8,
            );
            let n = sle_controller::access::response_build(
                &(&raw const a::pl_t_options_value.local).read(),
                &rsp,
                &mut data,
            );
            (*p).rx_min = rsp_sync - us(50);
            if n == 0 {
                (*p).reason = c"access_reject_build".as_ptr();
                break 'response false;
            }
            if pl_t_send_a1(
                p,
                rsp_sync,
                22,
                1,
                e::SLE_PTYPE_ACCESS_RSP,
                data.as_ptr(),
                n,
                ptr::null_mut(),
            ) != 0
                || pl_t_traced_settle(p, a::JT_POST_SETTLE) != 0
            {
                break 'response false;
            }
            if (*(*p).r).tx_state != pl::SLE_PL_IO_TX_DONE as i32
                || (*(*p).r).tx_actual != (*(*p).r).tx_first
            {
                (*p).reason = c"access_reject_dac_mismatch".as_ptr();
                break 'response false;
            }
            true
        };
        if sent {
            (*p).access_diag.stage = c"reject_tx_done".as_ptr();
            trace!(
                p,
                c"access_reject_response_sent",
                c",\"air_reason\":%d,\"rx_sync\":%lld,\"gate\":%lld",
                reason,
                rsp_sync,
                (*(*p).r).tx_first
            );
            if retry {
                return 0;
            }
            (*p).reason = e::sle_reply_admission_name(admission);
        } else {
            if (*p).reason.is_null() {
                (*p).reason = c"access_reject_response".as_ptr();
            }
            trace!(
                p,
                c"access_reject_response_failed",
                c",\"air_reason\":%d,\"rx_sync\":%lld,\"reason\":\"%s\"",
                reason,
                rsp_sync,
                (*p).reason
            );
        }
        -1
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_advertise(p: *mut a::pl_t_app) -> i32 {
    unsafe {
        (*p).link = ptr::null_mut();
        let (mut primary, mut auxiliary, mut data) = ([0; 256], [0; 256], [0; 64]);
        let (mut np, mut na) = (0, 0);
        let opt = (&raw const a::pl_t_options_value).read();
        let radio = (*p).r.cast();
        let cal = (&raw mut (*p).cal).cast();
        let mut previous_sync = -1;
        // Rebuild each resource pointer relative to its own primary sync.
        let mut repeat = 0;
        let mut group_sync = 0;
        const STEP_SLOTS: i64 = 32;
        while pl_t_live(p) != 0 {
            a::pl_t_tx_trace_begin(p, c"primary".as_ptr(), (*p).adverts + 1);
            if pl_t_ensure(p, 2424, 77, 0, 0, 0) != 0 {
                return -1;
            }
            a::pl_t_tx_phase_edge((*p).tx_active, a::JT_SCHEDULE_HEAD, 0);
            let schedule_ns = sle_iio_now_ns();
            let schedule_now = pl_t_now(p);
            if repeat == 0 {
                group_sync = schedule_now + us(i64::from(opt.tx_lead_us + 3000));
            }
            let sync = group_sync + us(repeat * STEP_SLOTS * 125);
            if build_adv(
                primary.as_mut_ptr(),
                &mut np,
                auxiliary.as_mut_ptr(),
                &mut na,
                (160 + (2 - repeat) * STEP_SLOTS) as u16,
                opt.access_response_us as u16,
            ) != 0
            {
                (*p).reason = c"advertisement_build".as_ptr();
                return -1;
            }
            let mut gate = 0;
            a::pl_t_tx_phase_edge((*p).tx_active, a::JT_SCHEDULE_HEAD, 1);
            (*(*p).tx_active).schedule_head = sync - us(i64::from(opt.tx_lead_us + 3000));
            (*p).rx_min = sync - us(50);
            let sent = pl_t_send_a1(p, sync, 77, 1, 0, primary.as_ptr(), np, &mut gate);
            if deferred(sent) {
                repeat = 0;
                continue;
            }
            if sent != 0 {
                return -1;
            }
            if previous_sync >= 0 {
                os::printf(
                    c"retained_advertisement_repeat samples=%lld us=%.3f basis=scheduled_sync\n"
                        .as_ptr(),
                    sync - previous_sync,
                    (sync - previous_sync) as f64 / 4.0,
                );
            }
            previous_sync = sync;
            (*p).adverts += 1;
            let mut witness = false;
            let limit = sync + us(1500);
            let mut wake_ns = sample_deadline_ns(schedule_ns, schedule_now, limit);
            while pl_t_live(p) != 0 {
                let mut f = a::sle_found_frame_t::default();
                let got = pl_t_read_frame(p, &mut f);
                if got < 0 {
                    return -1;
                }
                if got == 0 {
                    match pl_t_wait_rx(p, limit, &mut wake_ns) {
                        Err(()) => return -1,
                        Ok(false) => break,
                        Ok(true) => {}
                    }
                    continue;
                }
                let v = &f.frame;
                if v.kind != e::sle_frame_kind_t_SLE_FRAME_BROADCAST
                    || v.packet_type != 0
                    || v.broadcast_type != 1
                    || (f.sample_index as i64 - sync).abs() >= 40
                    || v.payload_len as usize != np
                    || v.payload[..np] != primary[..np]
                {
                    if sle_radio_pl_io_retained_self(radio, cal, f.sample_index as i64) != 0 {
                        (*(*p).r).retained.unexpected_self += 1;
                    } else {
                        (*(*p).r).retained.filtered += 1;
                    }
                    continue;
                }
                if sle_radio_pl_io_retained_self(radio, cal, f.sample_index as i64) == 0 {
                    (*(*p).r).retained.unexpected_self += 1;
                    continue;
                }
                if radio_cal_observe(
                    cal.cast(),
                    gate + crate::wave::radio_sync_in_wave(),
                    f.sample_index as i64,
                ) != 0
                {
                    (*p).reason = c"advertisement_offset_jump".as_ptr();
                    return -1;
                }
                witness = true;
            }
            if repeat < 2 {
                repeat += 1;
                continue;
            }
            repeat = 0;
            (*p).adv_miss_run = if witness { 0 } else { (*p).adv_miss_run + 1 };
            a::pl_t_tx_trace_begin(p, c"aux".as_ptr(), (*p).adverts);
            let t = a::pl_t_adv_trace_begin(p, sync, i32::from(witness));
            (*t).ns[a::AT_RECORD_BEGIN as usize] = sle_iio_now_ns();
            a::pl_t_tx_phase_edge((*p).tx_active, a::JT_RECORD, 0);
            trace!(
                p,
                c"advertisement",
                c",\"n\":%u,\"sync\":%lld,\"witness\":%d,\"miss_run\":%u",
                (*p).adverts,
                sync,
                i32::from(witness),
                (*p).adv_miss_run
            );
            a::pl_t_tx_phase_edge((*p).tx_active, a::JT_RECORD, 1);
            (*t).ns[a::AT_RECORD_END as usize] = sle_iio_now_ns();
            if (*p).adv_miss_run >= a::ADV_MISS_LIMIT {
                a::pl_t_adv_trace_end(p);
                (*p).reason = c"advertisement_witness_missing".as_ptr();
                return -1;
            }
            if !witness {
                a::pl_t_adv_trace_end(p);
                if pl_t_wait_sample(p, sync + us(90000)) != 0 {
                    return -1;
                }
                continue;
            }
            let aux_sync = sync + us(20000);
            (*t).ns[a::AT_SETTLE_BEGIN as usize] = sle_iio_now_ns();
            let settled = pl_t_traced_settle(p, a::JT_PRE_SETTLE);
            (*t).ns[a::AT_SETTLE_END as usize] = sle_iio_now_ns();
            if settled != 0 || pl_t_ensure(p, 2426, 22, 0, 0, 0) != 0 {
                a::pl_t_adv_trace_end(p);
                return -1;
            }
            (*p).rx_min = aux_sync - us(50);
            let sent = pl_t_send_a1(
                p,
                aux_sync,
                22,
                1,
                1,
                auxiliary.as_ptr(),
                na,
                ptr::null_mut(),
            );
            if deferred(sent) {
                continue;
            }
            if sent != 0 {
                return -1;
            }
            let limit = aux_sync + us(request_end_us(&opt));
            let mut wake_ns = sample_deadline_ns(schedule_ns, schedule_now, limit);
            while pl_t_live(p) != 0 {
                let mut f = a::sle_found_frame_t::default();
                let got = pl_t_read_frame(p, &mut f);
                if got < 0 {
                    return -1;
                }
                if got == 0 {
                    match pl_t_wait_rx(p, limit, &mut wake_ns) {
                        Err(()) => return -1,
                        Ok(false) => break,
                        Ok(true) => {}
                    }
                    continue;
                }
                let v = &f.frame;
                if v.kind != e::sle_frame_kind_t_SLE_FRAME_BROADCAST {
                    continue;
                }
                if sle_radio_pl_io_retained_self(radio, cal, f.sample_index as i64) != 0 {
                    if v.packet_type != 1
                        || v.broadcast_type != 1
                        || v.payload_len as usize != na
                        || v.payload[..na] != auxiliary[..na]
                    {
                        (*(*p).r).retained.unexpected_self += 1;
                    } else if radio_cal_observe(
                        cal.cast(),
                        (*(*p).r).tx_actual + crate::wave::radio_sync_in_wave(),
                        f.sample_index as i64,
                    ) != 0
                    {
                        (*p).reason = c"auxiliary_offset_jump".as_ptr();
                        return -1;
                    }
                    continue;
                }
                if u32::from(v.packet_type) != e::SLE_PTYPE_ACCESS_REQ {
                    (*(*p).r).retained.filtered += 1;
                    continue;
                }
                let seen = (*p).access_diag.seen + 1;
                (*p).access_diag = a::pl_t_access_diag {
                    seen,
                    stage: c"request_time".as_ptr(),
                    ..Default::default()
                };
                if !(aux_sync + us(i64::from(a::T_REQ_US) - i64::from(e::SLE_ACCESS_TOL_US))
                    ..aux_sync + us(request_close_us(&opt)))
                    .contains(&(f.sample_index as i64))
                {
                    trace!(
                        p,
                        c"access_request_reject",
                        c",\"reason\":\"request_time\",\"error_us\":%.3f",
                        (f.sample_index as i64 - aux_sync) as f64 / 4.0 - f64::from(a::T_REQ_US)
                    );
                    continue;
                }
                let mut req = e::sle_bcast_pdu_t::default();
                let invalid =
                    e::radio_request_validate(opt.local.as_ptr(), (&raw const f).cast(), &mut req);
                if !invalid.is_null() {
                    (*p).access_diag.stage = c"request_invalid".as_ptr();
                    trace!(p, c"access_request_reject", c",\"reason\":\"%s\"", invalid);
                    continue;
                }
                let mut len = 0;
                let indication =
                    e::sle_bcast_pdu_find_tlv(&req, e::SLE_TLV_TX_INDICATION as u8, &mut len);
                let mut profile = sle_controller::profile::TxIndication::default();
                if indication.is_null()
                    || profile.parse(core::slice::from_raw_parts(indication, len)) != 0
                {
                    (*p).reason = c"request_parse".as_ptr();
                    return -1;
                }
                (*p).peer = req.local_id;
                (*p).request_sample = f.sample_index as i64;
                (*p).requests += 1;
                (*p).access_diag.offset_us = profile.start_offset_us;
                (*p).access_diag.stage = c"request_valid".as_ptr();
                let compact = compact_terminal_request(&opt, req.present);
                let native_profile = compact
                    .then(|| sle_controller::access_policy::compact_terminal_profile(&profile))
                    .flatten();
                if let Some(bounded) = native_profile {
                    (*p).access_diag.offered_tx_offset = profile.second_max_time_offset;
                    profile = bounded;
                }
                crate::access::write_tx_indication((&raw mut (*p).txi).cast(), profile);
                let mut peer = [0; 13];
                crate::g_engine::hex(&mut peer, (*p).peer.as_ptr(), 6);
                trace!(p,c"access_request",c",\"peer\":\"%s\",\"request_sample\":%lld,\"offset_us\":%u,\"base_slot\":%u,\"period_slots\":%u,\"gap_us\":%u,\"lid\":%u,\"crc\":%u,\"pdu_max\":[%u,%u]",peer.as_ptr(),(*p).request_sample,(*p).txi.start_offset_us,(*p).txi.base_slot,u32::from((*p).txi.group_period_slots),u32::from((*p).txi.intra_event_gap_us),(*p).txi.first_lid,(*p).txi.first_crc_init,u32::from((*p).txi.first_pdu_max),u32::from((*p).txi.second_pdu_max));
                if direct_ft2(&opt) {
                    trace!(
                        p,
                        c"direct_ft2_offer",
                        c",\"period_slots\":%u,\"format\":[%u,%u],\"bw\":[%u,%u],\"order\":%u",
                        u32::from(profile.group_period_slots),
                        u32::from(profile.first_frame_type),
                        u32::from(profile.second_frame_type),
                        u32::from(profile.first_bw),
                        u32::from(profile.second_bw),
                        u32::from(profile.first_second)
                    );
                }
                let rsp_sync = aux_sync + us(i64::from(opt.access_response_us));
                if (*p).txi.first_frame_type != opt.connection_format as u8
                    || (*p).txi.second_frame_type != opt.connection_format as u8
                    || (*p).txi.first_bw != opt.connection_bw as u8
                    || (*p).txi.second_bw != opt.connection_bw as u8
                {
                    return reject(
                        p,
                        rsp_sync,
                        e::sle_reply_admission_result_SLE_REPLY_ADMIT_PHY as i32,
                        false,
                    );
                }
                let link = match crate::pl_terminal_connection::prepare_link(
                    p,
                    native_profile.is_some(),
                ) {
                    Ok(link) => link,
                    Err(admission) => return reject(p, rsp_sync, admission, false),
                };
                if direct_ft2(&opt)
                    && (profile.first_second != 1
                        || !crate::pl_terminal_fastlock::direct_ft2_fits(
                            &*link.cast::<sle_controller::link::Link>(),
                        ))
                {
                    return reject(p, rsp_sync, sle_controller::admission::BUDGET, false);
                }
                let rsp = sle_controller::access_policy::connection_response(
                    (*p).peer,
                    (*p).txi.first_bw,
                    (*p).txi.first_frame_type,
                    (*p).txi.first_pilot,
                    0,
                );
                let n = sle_controller::access::response_build(
                    &(&raw const a::pl_t_options_value.local).read(),
                    &rsp,
                    &mut data,
                );
                let event0 = (*p).request_sample + us(i64::from((*p).txi.start_offset_us));
                let rsp_gate = rsp_sync - crate::wave::radio_sync_in_wave() - (*p).cal.offset;
                let response_end = rsp_gate + sle_radio_pl_io_tx_samples(n);
                let g_first = profile.first_second == 1;
                let first_budget = first_a2_budget_us(&opt, native_profile.is_some() && g_first);
                let now = pl_t_now(p);
                let diag = &mut (*p).access_diag;
                diag.budget_us = first_budget as i32;
                diag.response_slack = rsp_gate - now - us(i64::from(opt.tx_lead_us));
                diag.event_slack =
                    first_a2_slack(event0, response_end, first_budget, g_first, (*p).cal.offset);
                trace!(
                    p,
                    c"access_budget",
                    c",\"response_slack_us\":%.2f,\"event_slack_us\":%.2f,\"first_budget_us\":%lld",
                    diag.response_slack as f64 / 4.0,
                    diag.event_slack as f64 / 4.0,
                    first_budget
                );
                if diag.event_slack < 0 || diag.response_slack < 0 {
                    let rejected = reject(
                        p,
                        rsp_sync,
                        e::sle_reply_admission_result_SLE_REPLY_ADMIT_BUDGET as i32,
                        compact,
                    );
                    if rejected != 0 {
                        return rejected;
                    }
                    break;
                }
                (*p).rx_min = rsp_sync - us(50);
                let response = if n != 0 {
                    let btype =
                        if native_profile.is_some() || (direct_ft2(&opt) && req.present == 0x11) {
                            e::SLE_BTYPE_CONN_QUERY
                        } else {
                            e::SLE_BTYPE_CONN_NOQUERY
                        };
                    pl_t_send_a1(p, rsp_sync, 22, btype, 5, data.as_ptr(), n, ptr::null_mut())
                } else {
                    -(pl::EINVAL as i32)
                };
                if deferred(response) {
                    (*p).access_diag.stage = c"response_deferred".as_ptr();
                    break;
                }
                if response != 0 || pl_t_traced_settle(p, a::JT_POST_SETTLE) != 0 {
                    if (*p).reason.is_null() {
                        (*p).reason = c"access_response".as_ptr();
                    }
                    return -1;
                }
                if (*(*p).r).tx_state != pl::SLE_PL_IO_TX_DONE as i32
                    || (*(*p).r).tx_actual != (*(*p).r).tx_first
                {
                    (*p).reason = c"access_response_dac_mismatch".as_ptr();
                    return -1;
                }
                // The bootstrap TX_FIRST_RX can retain the response itself.
                // Consume the matching self observation before END_SESSION.
                while (*(*p).r).retained.queued != 0 {
                    let mut frame = a::sle_found_frame_t::default();
                    let got = pl_t_read_frame(p, &mut frame);
                    if got < 0 {
                        return -1;
                    }
                    if got == 0 {
                        break;
                    }
                    let stamp = frame.sample_index as i64;
                    if u32::from(frame.frame.packet_type) == e::SLE_PTYPE_ACCESS_RSP
                        && frame.frame.payload_len as usize == n
                        && frame.frame.payload[..n] == data[..n]
                        && sle_radio_pl_io_retained_self(radio, cal, stamp) != 0
                    {
                        trace!(p, c"access_response_self", c",\"sample\":%lld", stamp);
                        if radio_cal_observe(
                            cal.cast(),
                            rsp_gate + crate::wave::radio_sync_in_wave(),
                            stamp,
                        ) != 0
                        {
                            (*p).reason = c"response_offset_jump".as_ptr();
                            return -1;
                        }
                    } else {
                        (*(*p).r).retained.filtered += 1;
                    }
                }
                (*p).access_diag.stage = c"accept_tx_done".as_ptr();
                (*p).accepted_ns = sle_iio_now_ns();
                if opt.events != 0 {
                    (*p).recall_start_ns = (*p).accepted_ns;
                    (*p).recall_end_ns = (*p).accepted_ns;
                }
                if opt.event0_19b != 0 || opt.events != 0 {
                    a::pl_t_counter_poll(
                        p,
                        1,
                        (*(*p).r).tx_actual + sle_radio_pl_io_tx_samples(n) - 1,
                    );
                }
                trace!(
                    p,
                    c"access_response_sent",
                    c",\"rx_sync\":%lld,\"gate\":%lld",
                    rsp_sync,
                    (*(*p).r).tx_first
                );
                (*p).link = link;
                return 0;
            }
            if pl_t_wait_sample(p, sync + us(70000)) != 0 {
                return -1;
            }
        }
        -1
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_reply_admits_exactly_through_submit_by() {
        let opt = a::pl_t_options {
            fixed_16m: 1,
            prepare_us: 1000,
            fire_us: 400,
            guard_us: 100,
            ..Default::default()
        };
        let budget = first_a2_budget_us(&opt, true);
        let end = 16_013 + sle_radio_pl_io_tx_samples(24);
        let sync = end + us(5200 + 1600);
        assert_eq!(first_a2_slack(sync, end, budget, true, 20), 0);
        assert_eq!(first_a2_slack(sync - 1, end, budget, true, 20), -1);
        assert_eq!(
            first_a2_slack(sync, end, budget, false, 20),
            -crate::wave::radio_sync_in_wave() - 20
        );
    }

    #[test]
    fn fixed_16m_compact_first_hop_uses_its_own_admission_budget() {
        let opt = a::pl_t_options {
            fixed_16m: 1,
            recover_us: 6_000,
            prepare_us: 1_000,
            fire_us: 400,
            guard_us: 100,
            ..Default::default()
        };
        let response_gate = 16_013; // Observed A1 response delay in scheduler ticks.
        let response_end = response_gate + sle_radio_pl_io_tx_samples(24);
        let compact_ready = response_end + us(first_a2_budget_us(&opt, true));
        let ordinary_ready = response_end + us(first_a2_budget_us(&opt, false));
        assert!(compact_ready < us(11_506));
        assert!(us(11_506) < ordinary_ready);
        assert!(us(10_439) < compact_ready);
        assert_eq!(
            first_a2_budget_us(
                &a::pl_t_options {
                    fixed_16m: 0,
                    ..opt
                },
                true
            ),
            first_a2_budget_us(&opt, false)
        );
    }

    #[test]
    fn compact_terminal_access_does_not_require_a_phy_change_on_fixed_16m() {
        let mut opt = a::pl_t_options {
            secure_terminal: 1,
            ..Default::default()
        };
        assert!(!compact_terminal_request(&opt, 0x11));
        opt.fixed_16m = 1;
        assert!(compact_terminal_request(&opt, 0x11));
        assert!(!compact_terminal_request(&opt, 0x15));
        opt.fixed_16m = 0;
        opt.live_phy = 1;
        assert!(compact_terminal_request(&opt, 0x11));
        opt.secure_terminal = 0;
        opt.live_phy = 0;
        opt.plain_terminal = 1;
        assert!(compact_terminal_request(&opt, 0x11));
    }
}
