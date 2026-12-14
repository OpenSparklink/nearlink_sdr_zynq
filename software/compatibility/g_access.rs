// SPDX-License-Identifier: AGPL-3.0-only

//! G discovery and access sequencing through synchronous service callbacks.
use super::g_engine::{Context, a, port, service, trace};
use crate::pl_wait::sample_deadline_ns;
use core::{ptr::addr_of, slice};

// The access and connection loops own the LL monotonic deadline in turn.
// Keep the service context opaque and let the radio wait for its EVENT.
unsafe fn wait_access(cx: &Context, deadline_ns: i64) {
    unsafe {
        (*cx.g).deadline = deadline_ns;
        service!(cx, pause);
    }
}

unsafe fn not_sent(cx: &Context) -> i32 {
    unsafe {
        trace!(
            cx,
            c"access_not_sent",
            c",\"reason\":\"%s\",\"request_submitted\":false",
            (*cx.g).reason
        );
        -1
    }
}
unsafe fn submitted_failed(cx: &Context) -> i32 {
    unsafe {
        let stopped = service!(cx, stop_radio);
        if stopped != 0 {
            (*cx.g).cleanup_failed = 1;
        }
        trace!(cx,c"access_failed_after_submit",c",\"reason\":\"%s\",\"request_submitted\":true,\"tx_may_have_run\":true,\"stop_result\":%d",(*cx.g).reason,stopped);
        -1
    }
}
unsafe fn access_run(cx: &Context, p: *const a::sle_access_plan_t) -> i32 {
    unsafe {
        let g = cx.g;
        let mut cmd = a::sle_ll_g_command {
            mhz: (*p).aux_mhz,
            seed: (*p).aux_channel.into(),
            ..Default::default()
        };
        let req = a::sle_ns_to_samples((*p).req_sync_ns, 4_000_000);
        let rsp = a::sle_ns_to_samples((*p).rsp_sync_ns, 4_000_000);
        if !cx.live() {
            return -1;
        }
        if (*p).aux_channel >= 76 {
            (*g).reason = c"aux_channel_range".as_ptr();
            return -1;
        }
        let active = (*g).aux_probe;
        if !active.is_null() {
            (*active).request = req;
            (*active).response = rsp;
        }
        cmd.rx_start = req - 800;
        cmd.rx_end = rsp + 2400;
        if a::sle_access_first_ready(
            addr_of!((*g).peer.txi),
            (*g).cfg.backend,
            ((*p).rsp_sync_ns - (*p).req_sync_ns + 999) / 1000,
            1,
        ) == 0
        {
            (*g).reason = c"first_event_response_budget".as_ptr();
            return -1;
        }
        {
            let mut current = [0; 84];
            if a::sle_access_request_build(
                addr_of!((*g).peer.local).cast(),
                addr_of!((*g).peer.server).cast(),
                addr_of!((*g).peer.txi),
                addr_of!((*g).peer.req),
                current.as_mut_ptr(),
                current.len(),
            ) != 84
                || current != (*g).request
            {
                (*g).reason = c"request_identity".as_ptr();
                return -1;
            }
        }
        cmd.frame = addr_of!((*g).request).cast();
        cmd.frame_len = 84;
        cmd.frame_btype = 1;
        cmd.frame_ptype = 4;
        let mut now = cx.now();
        let mut ts = req - 40 - now - service!(cx, access_lead);
        let mut rs = rsp - now - cx.block();
        service!(cx, access_slack, p, c"admission".as_ptr(), now, ts, rs);
        if ts < 0 || rs < 0 || port!(cx, depth) != cx.calls.access_depth as i32 {
            (*g).reason = if ts < 0 {
                c"access_tx_budget".as_ptr()
            } else if rs < 0 {
                c"access_rx_budget".as_ptr()
            } else {
                c"access_dma_depth".as_ptr()
            };
            return not_sent(cx);
        }
        if service!(cx, cal_fresh, now, 1_000_000) == 0
            || service!(cx, cal_fresh, req, 1_000_000) == 0
        {
            (*g).reason = c"calibration_expired".as_ptr();
            return not_sent(cx);
        }
        if !active.is_null() {
            (*active).tx_begin = cx.now();
        }
        if service!(cx, tune, 1, (*p).aux_mhz) != 0 {
            return not_sent(cx);
        }
        now = cx.now();
        if !active.is_null() {
            (*active).tx_ready = now;
        }
        let mut e = service!(
            cx,
            tx_index,
            req,
            port!(cx, tx_head) + cx.guard(),
            &mut cmd.tx_start
        );
        ts = cmd.tx_start - port!(cx, tx_head) - cx.guard();
        rs = rsp - now - cx.block();
        service!(
            cx,
            access_slack,
            p,
            c"after_tx_retune".as_ptr(),
            now,
            ts,
            rs
        );
        if !active.is_null() && e == 0 && (ts < 0 || cmd.tx_start - now < 400) {
            (*g).reason = c"access_tx_budget".as_ptr();
            return not_sent(cx);
        }
        if e != 0 || rs < 0 {
            (*g).reason = if e != 0 {
                a::radio_result_name(e)
            } else {
                c"access_rx_budget".as_ptr()
            };
            return not_sent(cx);
        }
        if service!(cx, cal_fresh, now, 1_000_000) == 0
            || service!(cx, cal_fresh, req, 1_000_000) == 0
        {
            (*g).reason = c"calibration_expired".as_ptr();
            return not_sent(cx);
        }
        if !cx.live() {
            return not_sent(cx);
        }
        let issued = service!(cx, issue, &mut cmd, 512_000);
        (*g).request_submitted = (*g).command_submitted;
        if issued != 0 {
            return -1;
        }
        trace!(cx,c"request_submitted",c",\"predicted_sync_sample\":%lld,\"tx_start\":%lld,\"timing_verified\":false,\"tx_may_have_run\":true",req,cmd.tx_start);
        service!(cx, access_trace_flush);
        let mut leak = false;
        let mut response = false;
        while cx.live() {
            let mut found = a::sle_radio_rx::default();
            let got = service!(cx, read_frame, cmd.seq, &mut found, 1);
            if got < 0 {
                return submitted_failed(cx);
            }
            if got != 0 {
                let v = &found.f.frame;
                if v.kind == 0
                    && v.packet_type == 4
                    && v.broadcast_type == 1
                    && found.f.channel_mhz == (*p).aux_mhz
                    && v.seed == (*p).aux_channel
                    && v.crc12_ok != 0
                    && v.has_crc24 != 0
                    && v.crc24_ok != 0
                    && v.length == 84
                    && v.payload_len == 84
                    && v.payload[..84] == (*g).request
                {
                    if !active.is_null() {
                        (*active).leak_sync = found.f.sample_index as i64;
                    }
                    e = service!(
                        cx,
                        observe_cal,
                        cmd.tx_start + a::radio_sync_in_wave(),
                        found.f.sample_index as i64
                    );
                    trace!(
                        cx,
                        c"request_leakage",
                        c",\"error_samples\":%lld,\"result\":\"%s\"",
                        found.f.sample_index as i64 - req,
                        a::radio_result_name(e)
                    );
                    if e != 0 {
                        (*g).access_timing_verified = 0;
                        (*g).reason = c"access_offset_jump".as_ptr();
                        return submitted_failed(cx);
                    }
                    (*g).access_timing_verified = 1;
                    leak = true;
                } else {
                    e = a::radio_response_standard(addr_of!((*g).peer), p, &found.f);
                    if !active.is_null() && e != 0 {
                        let mut hex = [0; 65];
                        crate::g_engine::hex(
                            &mut hex,
                            v.payload.as_ptr(),
                            usize::from(v.payload_len).min(32),
                        );
                        trace!(
                            cx,
                            c"access_response_candidate",
                            c",\"sample\":%llu,\"kind_id\":%u,\"mhz\":%d,\"seed\":%u,\"btype\":%u,\"ptype\":%u,\"reserved\":%u,\"length\":%u,\"crc12\":%d,\"crc24\":%d,\"has_crc24\":%d,\"payload32\":\"%s\"",
                            found.f.sample_index,
                            v.kind,
                            found.f.channel_mhz,
                            u32::from(v.seed),
                            u32::from(v.broadcast_type),
                            u32::from(v.packet_type),
                            u32::from(v.reserved),
                            u32::from(v.payload_len),
                            v.crc12_ok,
                            v.crc24_ok,
                            v.has_crc24,
                            hex.as_ptr()
                        );
                    }
                    trace!(
                        cx,
                        c"response_check",
                        c",\"result\":\"%s\",\"error_samples\":%lld",
                        a::radio_result_name(e),
                        found.f.sample_index as i64 - rsp
                    );
                    if e == 0 {
                        response = true;
                        if !active.is_null() {
                            (*active).rsp_sync = found.f.sample_index as i64;
                        }
                    } else if e == 4 {
                        (*g).reason = c"server_rejected_access".as_ptr();
                        return submitted_failed(cx);
                    }
                }
            } else {
                if response {
                    if !cx.live() {
                        return submitted_failed(cx);
                    }
                    let budget_now = cx.now();
                    let elapsed = (a::sle_samples_to_ns(budget_now, 4_000_000) - (*p).req_sync_ns
                        + 999)
                        / 1000;
                    let remaining = i64::from((*g).peer.txi.start_offset_us) - elapsed;
                    let required = a::sle_access_first_budget_us((*g).cfg.backend, 0);
                    if a::sle_access_first_ready(
                        addr_of!((*g).peer.txi),
                        (*g).cfg.backend,
                        elapsed,
                        0,
                    ) == 0
                    {
                        (*g).reason = c"first_event_remaining_budget".as_ptr();
                        trace!(cx,c"first_event_budget",c",\"now_sample\":%lld,\"elapsed_us\":%lld,\"remaining_us\":%lld,\"required_us\":%u,\"accepted\":false",budget_now,elapsed,remaining,required);
                        return submitted_failed(cx);
                    }
                    trace!(cx,c"access_accepted",c",\"peer_response_validated\":true,\"timing_verified\":%s,\"calibration_refreshed\":%s,\"budget_valid\":true,\"budget_now_sample\":%lld,\"remaining_us\":%lld,\"required_us\":%u",if leak{c"true".as_ptr()}else{c"false".as_ptr()},if leak{c"true".as_ptr()}else{c"false".as_ptr()},budget_now,remaining,required);
                    return 0;
                }
                let start_ns = cx.mono();
                let now = port!(cx, rx_head);
                let limit = cmd.rx_end + cx.block();
                if now > limit {
                    (*g).reason = c"access_response_timeout".as_ptr();
                    return submitted_failed(cx);
                }
                wait_access(cx, sample_deadline_ns(start_ns, now, limit + 1));
            }
        }
        submitted_failed(cx)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_g_access_peer_with_calls(
    g: *mut a::sle_ll_g,
    p: *const a::sle_access_plan_t,
    calls: *const a::sle_ll_g_calls,
) -> i32 {
    unsafe {
        let cx = Context::new(g, calls);
        let result = access_run(&cx, p);
        if (*g).n_slack != 0 || (*g).primary_pending != 0 {
            service!(cx, access_trace_flush);
        }
        result
    }
}
unsafe fn receive_auxiliary(cx: &Context, plan: *mut a::sle_access_plan_t) -> i32 {
    unsafe {
        let g = cx.g;
        let expected = a::sle_ns_to_samples((*plan).aux_sync_ns, 4_000_000);
        let t0 = cx.now();
        let probe = (*g).aux_probe;
        let deadline = expected - 540;
        if !probe.is_null() {
            (*probe).channel = (*plan).aux_channel.into();
            (*probe).tune_start = t0;
            (*probe).deadline = deadline;
            (*probe).recalled = -1;
            (*probe).armed = -1;
            (*probe).sync = -1;
        }
        port!(cx, set_mute, 1);
        let arm_first = !probe.is_null() && (*probe).arm_aux_first != 0;
        let mut recalled = -1;
        if !arm_first {
            if service!(cx, tune, 0, (*plan).aux_mhz) != 0 {
                return -1;
            }
            recalled = cx.now();
        }
        let mut cmd = a::sle_ll_g_command {
            mhz: (*plan).aux_mhz,
            seed: (*plan).aux_channel.into(),
            rx_start: deadline,
            rx_end: expected + 10000,
            ..Default::default()
        };
        let mut issued = if arm_first { cx.issue(&mut cmd) } else { 0 };
        if arm_first && issued == 0 {
            recalled = (*probe).recalled;
        }
        let ready = recalled + 400 + cx.block();
        if issued == 0 {
            if !probe.is_null() {
                (*probe).recalled = recalled;
            }
            if ready >= deadline {
                if !probe.is_null() {
                    (*probe).tune_late += 1;
                }
                trace!(cx,c"access_event_skip",c",\"reason\":\"aux_retune_late\",\"aux_mhz\":%d,\"detect_us\":%.2f,\"tune_us\":%.2f,\"primary_to_aux_us\":%.2f,\"margin_us\":%.2f,\"primary_sample\":%lld,\"tune_start\":%lld,\"recall_done\":%lld,\"ready_sample\":%lld,\"deadline_sample\":%lld",(*plan).aux_mhz,(t0-(*g).primary_sample) as f64/4.0,(ready-t0) as f64/4.0-100.0-cx.block() as f64/4.0,(expected-(*g).primary_sample) as f64/4.0,(deadline-ready) as f64/4.0,(*g).primary_sample,t0,recalled,ready,deadline);
                return 1;
            }

            if !arm_first {
                issued = cx.issue(&mut cmd);
            }
        }
        if issued == 1 {
            if !probe.is_null() {
                (*probe).rx_not_admitted += 1;
            }
            trace!(
                cx,
                c"access_event_skip",
                c",\"reason\":\"aux_rx_not_admitted\",\"aux_mhz\":%d,\"seed\":%d",
                (*plan).aux_mhz,
                cmd.seed
            );
            return 1;
        }
        if issued != 0 {
            return -1;
        }
        if !probe.is_null() {
            if (*probe).armed < 0 {
                (*probe).armed = cx.now();
            }
            if !cx.live() {
                return -1;
            }
            if (*probe).armed >= deadline {
                (*probe).arm_late += 1;
                trace!(cx,c"access_event_skip",c",\"reason\":\"aux_epoch_late\",\"aux_mhz\":%d,\"primary_sample\":%lld,\"tune_start\":%lld,\"recall_done\":%lld,\"epoch_ready\":%lld,\"ready_sample\":%lld,\"deadline_sample\":%lld",(*plan).aux_mhz,(*g).primary_sample,t0,recalled,(*probe).armed,ready,deadline);
                return 1;
            }
        }
        loop {
            let start_ns = cx.mono();
            let now = port!(cx, rx_head);
            if !cx.live() {
                return -1;
            }
            if now >= ready {
                break;
            }
            wait_access(cx, sample_deadline_ns(start_ns, now, ready));
        }
        port!(cx, set_mute, 0);
        while cx.live() {
            let mut found = a::sle_radio_rx::default();
            let got = service!(cx, read_frame, cmd.seq, &mut found, 0);
            if got < 0 {
                return -1;
            }
            if got != 0 {
                let mut actual = a::sle_access_plan_t::default();
                let observed = cx.now();
                let why = a::radio_auxiliary(
                    addr_of!((*g).peer),
                    plan,
                    &found.f,
                    observed,
                    service!(cx, access_lead),
                    &mut actual,
                );
                if !why.is_null() {
                    if !probe.is_null() {
                        (*probe).rejected += 1;
                    }
                    trace!(cx, c"access_event_skip", c",\"reason\":\"%s\"", why);
                    return 1;
                }
                if !probe.is_null() {
                    (*probe).sync = found.f.sample_index as i64;
                    plan.write(actual);
                    return 0;
                }
                plan.write(actual);
                trace!(cx,c"auxiliary_received",c",\"sample\":%llu,\"detect_delay_us\":%.3f,\"request_ns\":%lld,\"response_ns\":%lld",found.f.sample_index,(cx.now()-found.f.sample_index as i64) as f64/4.0,(*plan).req_sync_ns,(*plan).rsp_sync_ns);
                return 0;
            }
            let start_ns = cx.mono();
            let observed = cx.now();
            let limit = cmd.rx_end + cx.block();
            if observed > limit {
                if !probe.is_null() {
                    (*probe).timeouts += 1;
                }
                trace!(cx,c"access_event_skip",c",\"reason\":\"aux_timeout\",\"aux_mhz\":%d,\"seed\":%d,\"primary_sample\":%lld,\"tune_start\":%lld,\"recall_done\":%lld,\"epoch_ready\":%lld,\"ready_sample\":%lld,\"deadline_sample\":%lld,\"expected_sample\":%lld,\"observed_sample\":%lld",(*plan).aux_mhz,cmd.seed,(*g).primary_sample,t0,recalled,if probe.is_null(){-1}else{(*probe).armed},ready,deadline,expected,observed);
                return 1;
            }
            wait_access(cx, sample_deadline_ns(start_ns, observed, limit + 1));
        }
        -1
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_ll_g_scan_with_calls(
    g: *mut a::sle_ll_g,
    plan: *mut a::sle_access_plan_t,
    calls: *const a::sle_ll_g_calls,
) -> i32 {
    unsafe {
        let cx = Context::new(g, calls);
        let probe = (*g).aux_probe;
        if !probe.is_null() && ((*probe).count == 0 || (*probe).count > 7) {
            return -1;
        }
        let dynamic = !probe.is_null() && (*probe).dynamic_aux != 0;
        let mut last_primary = None;
        loop {
            let mut cmd = a::sle_ll_g_command {
                mhz: 2424,
                seed: 77,
                rx_start: port!(cx, rx_head),
                rx_end: i64::MAX,
                ..Default::default()
            };
            if cx.issue(&mut cmd) != 0 {
                return -1;
            }
            while cx.live() {
                let observed = cx.now();
                if (!dynamic || last_primary.is_some_and(|t| observed - t < 4_000_000))
                    && service!(cx, cal_fresh, observed, 1_000_000) == 0
                {
                    break;
                }
                let mut found = a::sle_radio_rx::default();
                let got = service!(cx, read_frame, cmd.seq, &mut found, 0);
                if got < 0 {
                    return -1;
                }
                if got == 0 {
                    wait_access(&cx, i64::MAX);
                    continue;
                }
                let e = a::radio_primary_standard(addr_of!((*g).peer), &found.f, plan);
                if e != 0 && e != 5 {
                    service!(cx, frame_record, cmd.seq, &found, cx.mono());
                    continue;
                }
                if dynamic {
                    let now = cx.now();
                    last_primary = Some(found.f.sample_index as i64);
                    if service!(cx, cal_fresh, now, 1_000_000) == 0 {
                        trace!(cx,c"access_event_skip",c",\"reason\":\"aux_refresh_calibration\",\"aux_channel\":%d,\"aux_mhz\":%d,\"primary_sample\":%llu",i32::from((*plan).aux_channel),(*plan).aux_mhz,found.f.sample_index);
                        break;
                    }
                }
                if !probe.is_null() {
                    if (*probe).dynamic_aux == 0
                        && !slice::from_raw_parts(
                            addr_of!((*probe).channels).cast::<u8>(),
                            (*probe).count as usize,
                        )
                        .contains(&(*plan).aux_channel)
                    {
                        (*probe).channel = (*plan).aux_channel.into();
                        (*probe).miss_by_channel[usize::from((*plan).aux_channel)] += 1;
                        (*probe).misses += 1;
                        continue;
                    }
                    (*probe).hits += 1;
                }
                (*g).primary_sample = found.f.sample_index as i64;
                let aux = receive_auxiliary(&cx, plan);
                if aux < 0 {
                    return -1;
                }
                if aux != 0 {
                    if service!(cx, tune, 0, 2424) != 0 {
                        return -1;
                    }
                    port!(cx, set_mute, 0);
                    cmd = a::sle_ll_g_command {
                        mhz: 2424,
                        seed: 77,
                        rx_start: port!(cx, rx_head),
                        rx_end: i64::MAX,
                        ..Default::default()
                    };
                    if cx.issue(&mut cmd) != 0 {
                        return -1;
                    }
                    continue;
                }
                let now = cx.now();
                let ts = a::sle_ns_to_samples((*plan).req_tx_start_ns, 4_000_000)
                    - now
                    - service!(cx, access_lead);
                let rs = a::sle_ns_to_samples((*plan).rsp_sync_ns, 4_000_000)
                    - now
                    - service!(cx, access_response_lead, 1);
                if e != 0 {
                    service!(cx, frame_record, cmd.seq, &found, cx.mono());
                    trace!(cx,c"primary",c",\"result\":\"%s\",\"sample\":%llu,\"primary_age_us\":%.3f,\"request_slack_us\":%.3f,\"response_slack_us\":%.3f",a::radio_result_name(e),found.f.sample_index,(now-(*g).primary_sample) as f64/4.0,ts as f64/4.0,rs as f64/4.0);
                    continue;
                }
                (*g).selected_primary = found;
                (*g).primary_pending = 1;
                (*g).primary_now = now;
                (*g).primary_mono = cx.mono();
                service!(cx, access_slack, plan, c"primary".as_ptr(), now, ts, rs);
                return 0;
            }
            if !cx.live() || service!(cx, calibrate) != 0 {
                return -1;
            }
        }
    }
}
