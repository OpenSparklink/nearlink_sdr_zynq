// SPDX-License-Identifier: AGPL-3.0-only

//! Post-STOP PL G reports.
#![allow(clippy::unnecessary_cast)] // Match printf widths explicitly across host and ARM ABIs.
use crate::{g_engine::hex as write_hex, pl_gateway_diagnostics::*};
use core::ffi::{c_char, c_void};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_gateway_abi as a, runtime_abi as os};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_g_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
fn boolean(v: bool) -> *const c_char {
    if v { c"true" } else { c"false" }.as_ptr()
}
unsafe fn event_rx_records(p: *mut a::pl_g_app, event: &a::pl_g_event) {
    unsafe {
        let t = &event.rx;
        let s = &t.status;
        trace!(p,c"bounded_events_rx_terminal",c",\"k\":%lld,\"valid\":%d,\"error\":%d,\"epoch\":%llu,\"base\":%llu,\"job\":%llu,\"terminal\":%d,\"phase\":%u,\"result\":%u,\"flipped\":%d,\"anchor\":%lld,\"body_anchor\":%lld,\"peer_info\":%u,\"exec\":%u,\"ok_lanes\":%u,\"done_lanes\":%u",(event.k) as i64,(t.status_valid) as i32,(t.status_error) as i32,(t.epoch) as u64,(t.base) as u64,(t.job) as u64,(s.terminal) as i32,(s.phase) as u32,(s.result) as u32,(s.flipped) as i32,(s.anchor) as i64,(s.body_anchor) as i64,(s.peer_info) as u32,(s.exec) as u32,((s.exec >> 8) & 15) as u32,((s.exec >> 12) & 15) as u32);
        trace!(p,c"bounded_events_rx_exit",c",\"k\":%lld,\"count\":%d,\"have_peer\":%d,\"rx_kind\":%d,\"exit\":\"%s\",\"now_valid\":%d,\"now\":%lld,\"end\":%lld",(event.k) as i64,(t.count) as i32,(t.have_peer) as i32,(t.kind) as i32,if t.exit.is_null() {c"not_entered".as_ptr()} else {t.exit},(t.now_valid) as i32,(t.now) as i64,(t.end) as i64);
    }
}
unsafe extern "C" fn bounded_sdu_record(
    ctx: *mut c_void,
    data: *const u8,
    len: usize,
    fragments: u32,
) {
    unsafe {
        let p = ctx.cast();
        let mut hex = [0; 2 * e::SLE_SDU_MAX as usize + 1];
        write_hex(&mut hex, data, len);
        trace!(
            p,
            c"sdu_deliver",
            c",\"len\":%zu,\"fragments\":%u,\"payload\":\"%s\",\"deferred_log\":true",
            (len) as usize,
            (fragments) as u32,
            hex.as_ptr()
        );
    }
}
unsafe fn power_fields(buf: &mut [c_char], pwr: &a::sle_ll_power) {
    unsafe {
        os::snprintf(buf.as_mut_ptr(),buf.len() as _,c",\"peer_power\":{\"opcode\":%u,\"phy\":%u,\"min_level\":%u,\"max_level\":%u,\"delta\":%d,\"tx_power\":%d,\"reduction\":%u}".as_ptr(),u32::from(pwr.opcode),u32::from(pwr.phy),u32::from(pwr.level&1),u32::from((pwr.level>>1)&1),i32::from(pwr.delta),i32::from(pwr.tx_power),u32::from(pwr.reduction));
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_bounded_records(
    p: *mut a::pl_g_app,
    stopped: i32,
    reason: *const c_char,
) {
    unsafe {
        let opt = (&raw const a::pl_g_options_value).read();
        (*p).quiet = 0;
        let mut delivered = e::sle_sdu_rx::default();
        e::sle_sdu_rx_init(&mut delivered, opt.ssap_mtu as usize + 4);
        let first = &*pl_g_event_at(p, 0);
        if !(*p).deferred_error.is_null() {
            trace!(p,c"pl_io_error",c",\"reason\":\"%s\",\"errno\":%d,\"reject_reason\":%u,\"error_offset\":%u,\"parsed_mask\":%u,\"reject_session\":%llu,\"reject_command\":%llu,\"event_id\":%llu,\"event_command\":%llu",(*p).deferred_error,(-(*p).deferred_errno) as i32,(u32::from_le((*p).deferred_reject.reason)) as u32,(u32::from_le((*p).deferred_reject.error_offset)) as u32,(u32::from_le((*p).deferred_reject.parsed_mask)) as u32,(u64::from_le((*p).deferred_reject.session_id)) as u64,(u64::from_le((*p).deferred_reject.command_id)) as u64,((*p).deferred_event) as u64,((*p).deferred_command) as u64);
        }
        trace!(p,c"bounded_events_timing",c",\"clock\":\"CLOCK_MONOTONIC\",\"accepted_ns\":%lld,\"recall_applied\":%d,\"recall_start_ns\":%lld,\"recall_end_ns\":%lld,\"first_event_prepare_ns\":%lld,\"tune_start_ns\":%lld,\"tune_end_ns\":%lld,\"rx_start_ns\":%lld,\"rx_end_ns\":%lld,\"connection_begin_ns\":%lld,\"period_ns\":%lld,\"requested_events\":%d,\"diag_events\":%d,\"stop\":%d,\"reason\":\"%s\"",((*p).accepted_ns) as i64,((*p).recall_applied) as i32,((*p).recall_start_ns) as i64,((*p).recall_end_ns) as i64,(first.prepare_ns) as i64,(first.tune_start_ns) as i64,(first.tune_end_ns) as i64,(first.rx_start_ns) as i64,(first.rx_end_ns) as i64,((*p).connection_ns) as i64,((*p).period_ns) as i64,(opt.events) as i32,(opt.diag_events) as i32,(stopped) as i32,if reason.is_null() {c"".as_ptr()} else {reason});
        trace!(p,c"a4lo_segments",c",\"clock\":\"CLOCK_MONOTONIC\",\"count\":%u,\"stamps_ns\":[%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu]",((*p).r.recall_count) as u32,((*p).r.recall_ns[0]) as u64,((*p).r.recall_ns[1]) as u64,((*p).r.recall_ns[2]) as u64,((*p).r.recall_ns[3]) as u64,((*p).r.recall_ns[4]) as u64,((*p).r.recall_ns[5]) as u64,((*p).r.recall_ns[6]) as u64,((*p).r.recall_ns[7]) as u64,((*p).r.recall_ns[8]) as u64,((*p).r.recall_ns[9]) as u64,((*p).r.recall_ns[10]) as u64);
        for k in 0..opt.events {
            let event = &*pl_g_event_at(p, k as u32);
            if event.present == 0 {
                trace!(p, c"bounded_events_event_missing", c",\"k\":%d", (k) as i32);
                continue;
            }
            if event.delivered_len != 0 {
                let error = e::sle_sdu_rx_feed(
                    &mut delivered,
                    event.payload.as_ptr(),
                    event.delivered_len as usize,
                    Some(bounded_sdu_record),
                    p.cast(),
                );
                if error != 0 {
                    trace!(
                        p,
                        c"sdu_capture_error",
                        c",\"k\":%d,\"error\":%d",
                        (k) as i32,
                        (error) as i32
                    );
                    (*p).err = -(pl::EPROTO as i32);
                }
            }
            if event.reverse_valid != 0 {
                trace!(
                    p,
                    c"lmac_reverse",
                    c",\"k\":%lld,\"id\":%u,\"byte\":%u,\"played\":%u",
                    (event.k) as i64,
                    (event.reverse_id) as u32,
                    (event.reverse_byte) as u32,
                    (event.played) as u32
                );
            }
            for word in &event.retained_words[..event.retained_count as usize] {
                pl_g_retained_record(p, pl_g_retained_result_name(u32::from(word.kind)), word);
            }
            if event.cal_rejected != 0 {
                pl_g_retained_cal_record(p, event);
            }
            let mut payload = [0; 39];
            write_hex(&mut payload, event.payload.as_ptr(), 19);
            let mut slack = [0; 192];
            os::snprintf(slack.as_mut_ptr(),slack.len() as _,c",\"event_backend\":\"v1\",\"submit_slack\":%lld,\"submit_slack_basis\":\"software\",\"submit_slack_valid\":%d".as_ptr(),event.submit_slack,i32::from(event.submit_slack!=i64::MIN));
            trace!(p,c"bounded_events_event",c",\"k\":%lld,\"phys\":%u,\"mhz\":%u,\"seed\":%u,\"sync\":%lld,\"gate\":%lld,\"anchor\":%lld,\"first_dac\":%lld,\"peer_rx_tag\":%lld,\"peer_tracking\":%d,\"peer_sync\":%lld,\"peer_offset\":%lld,\"peer_offset_next\":%lld,\"peer_error\":%lld,\"peer_error_valid\":%d,\"peer_slew_limited\":%d,\"tx_sn\":%u,\"tx_nesn\":%u,\"rx_sn\":%u,\"rx_nesn\":%u,\"tx_empty\":%u,\"rx_empty\":%u,\"length\":%u,\"retx\":%u,\"played\":%u,\"peer\":%u,\"acked\":%u,\"delivered\":%u,\"duplicates\":%u,\"identity\":%u,\"payload_valid\":%d,\"payload\":\"%s\",\"complete\":%d,\"outcome\":\"%s\",\"selected_ns\":%lld,\"prepare_ns\":%lld,\"tune_start_ns\":%lld,\"tune_end_ns\":%lld,\"rx_start_ns\":%lld,\"rx_end_ns\":%lld,\"rx_restarted\":%u,\"done_ns\":%lld%s,\"tx_tune_ns\":%lld,\"reply_kind\":\"%s\",\"reply_offset_samples\":%lld,\"delta_tx\":%u,\"delta_ack\":%u,\"delta_retx\":%u,\"delta_dup\":%u,\"delta_miss\":%u,\"delta_deliver\":%u,\"delta_badbody\":%u,\"link_down\":%u,\"ssap_write_seq\":%d",(event.k) as i64,(event.phys) as u32,(event.mhz) as u32,(event.seed) as u32,(event.sync) as i64,(event.gate) as i64,(event.anchor) as i64,(event.first_dac) as i64,(event.peer_rx_tag) as i64,(event.peer_tracking) as i32,(event.peer_sync) as i64,(event.peer_offset) as i64,(event.peer_offset_next) as i64,(event.peer_error) as i64,(event.peer_error_valid) as i32,(event.peer_slew_limited) as i32,(event.tx_sn) as u32,(event.tx_nesn) as u32,(event.rx_sn) as u32,(event.rx_nesn) as u32,(event.tx_empty) as u32,(event.rx_empty) as u32,(event.len) as u32,(event.retx) as u32,(event.played) as u32,(event.peer) as u32,(event.acked) as u32,(event.delivered) as u32,(event.duplicates) as u32,(event.identity) as u32,(event.payload_valid) as i32,payload.as_ptr(),(event.complete) as i32,event.outcome,(event.selected_ns) as i64,(event.prepare_ns) as i64,(event.tune_start_ns) as i64,(event.tune_end_ns) as i64,(event.rx_start_ns) as i64,(event.rx_end_ns) as i64,(event.rx_restarted) as u32,(event.done_ns) as i64,slack.as_ptr(),(event.tx_tune_ns) as i64,(if event.reply_kind == e::sle_rx_kind_t_SLE_RX_OK as i32 {c"ok"} else if event.reply_kind == e::sle_rx_kind_t_SLE_RX_BODYFAIL as i32 {c"bodyfail"} else {c"none"}).as_ptr(),(event.reply_offset) as i64,(event.delta_tx) as u32,(event.acked) as u32,(event.delta_retx) as u32,(event.duplicates) as u32,(event.delta_miss) as u32,(event.delta_deliver) as u32,(event.delta_badbody) as u32,(event.link_down) as u32,(event.write_seq) as i32);
            if event.ctrl.present != 0 {
                let mut rejection = [0; 96];
                let mut power = [0; 192];
                if (0x13..=0x1b).contains(&event.ctrl.rejected_opcode) {
                    os::snprintf(
                        rejection.as_mut_ptr(),
                        rejection.len() as _,
                        c",\"rejected_opcode\":%u,\"reject_reason\":%u".as_ptr(),
                        u32::from(event.ctrl.rejected_opcode),
                        u32::from(event.ctrl.reject_reason),
                    );
                }
                if (0x19..=0x1b).contains(&event.ctrl.opcode)
                    && event.ctrl.peer.power.opcode == event.ctrl.opcode
                {
                    power_fields(&mut power, &event.ctrl.peer.power);
                }
                trace!(p,c"ll_ctrl",c",\"k\":%lld,\"opcode\":%u,\"len\":%u,\"declared_len\":%u,\"action\":\"%s\",\"queue_error\":%d%s%s",(event.ctrl.k) as i64,(event.ctrl.opcode) as u32,(event.ctrl.len) as u32,(event.ctrl.declared_len) as u32,e::sle_ll_proc_action_name(event.ctrl.action),(event.ctrl.queue_error) as i32,rejection.as_ptr(),power.as_ptr());
            }
            event_rx_records(p, event);
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_sustained_records(p: *mut a::pl_g_app, stopped: i32) {
    unsafe {
        let opt = (&raw const a::pl_g_options_value).read();
        if opt.events == 0 || opt.order != 1 {
            return;
        }
        let (mut complete, mut fresh, mut ctrl_fresh) = (0u32, 0u32, 0u32);
        for k in 0..(*p).n_started {
            let event = &*pl_g_event_at(p, k);
            complete += event.complete as u32;
            fresh += u32::from(event.played != 0 && event.tx_empty == 0 && event.retx == 0);
            ctrl_fresh += u32::from(
                event.played != 0 && event.tx_empty == 0 && event.retx == 0 && event.tx_proc != 0,
            );
        }
        let mut stage_c = [0; 512];
        let mut power = [0; 192];
        let (mut power_requested, mut power_issued, mut power_answered) = (0u32, 0u32, 0u32);
        for i in 0..opt.ll_count as usize {
            power_requested += u32::from(opt.ll_opcodes[i] == 0x19);
        }
        for i in 0..(*p).requests_issued as usize {
            let r = &(*p).requests[i];
            if r.opcode == 0x19 {
                power_issued += 1;
                power_answered +=
                    u32::from(r.outcome == e::sle_ll_request_outcome_SLE_LL_REQ_ANSWERED);
                power_fields(&mut power, &r.peer.power);
            }
        }
        if !opt.hopmap_update.is_null() || power_requested != 0 {
            os::snprintf(stage_c.as_mut_ptr(),stage_c.len() as _,c",\"hopmap_queued\":%d,\"hopmap_sent\":%d,\"hopmap_acked\":%d,\"hopmap_applied\":%d,\"ll_power_requested\":%u,\"ll_power_issued\":%u,\"ll_power_answered\":%u%s".as_ptr(),(*p).hopmap.queued,i32::from((*p).hopmap.queued!=0 && (*p).hopmap.k_sent>=0),(*p).hopmap.accepted,(*p).hopmap.applied,power_requested,power_issued,power_answered,power.as_ptr());
        }
        trace!(p,c"bounded_events_sustained",c",\"order\":1,\"requested\":%d,\"started\":%u,\"complete\":%u,\"pass\":%s,\"stop\":%d,\"reason\":\"%s\",\"link_ups\":%u,\"link_up_k\":%lld,\"begin_ns\":%lld,\"end_ns\":%lld,\"clock_mono_ns\":%lld,\"clock_real_ns\":%lld,\"fresh_pdus\":%u,\"unacked_tail\":%u,\"queued_tail\":%u,\"n_tx\":%u,\"n_retx\":%u,\"n_ack\":%u,\"n_deliver\":%u,\"n_dup\":%u,\"n_badbody\":%u,\"n_miss\":%u,\"ll_ctrl_rx\":%u,\"ll_ctrl_queued\":%u,\"ll_ctrl_fresh\":%u,\"ll_ctrl_ack\":%u,\"ll_ctrl_tail\":%u,\"ll_ctrl_queue_failed\":%u,\"event_ctrl_fresh\":%u,\"ll_req_issued\":%u,\"ll_req_answered\":%u,\"ll_req_rejected\":%u,\"ll_req_unknown\":%u,\"ll_req_timeout\":%u,\"param_update\":{\"requested\":%d,\"accepted\":%d,\"applied\":%d,\"k_requested\":%lld,\"k_ref\":%lld,\"old_period\":%u,\"new_period\":%u,\"generation_before\":%llu,\"generation_after\":%llu}%s",(opt.events) as i32,((*p).n_started) as u32,(complete) as u32,boolean((*p).sustained_ok != 0 && stopped == 0 && (*p).err == 0),(stopped) as i32,if (*p).g.reason.is_null() {c"".as_ptr()} else {(*p).g.reason},((*p).link_ups) as u32,((*p).link_up_k) as i64,((*p).connection_ns) as i64,((*p).connection_end_ns) as i64,((*p).clock_mono_ns) as i64,((*p).clock_real_ns) as i64,(fresh) as u32,((*p).ll_tail) as u32,((*p).ll_queued) as u32,((*p).ll_tx) as u32,((*p).ll_retx) as u32,((*p).ll_ack) as u32,((*p).ll_deliver) as u32,((*p).ll_dup) as u32,((*p).ll_badbody) as u32,((*p).ll_miss) as u32,((*p).ll_ctrl_rx) as u32,((*p).ll_ctrl_queued) as u32,((*p).ll_ctrl_fresh) as u32,((*p).ll_ctrl_ack) as u32,((*p).ll_ctrl_tail) as u32,((*p).ll_ctrl_failed) as u32,(ctrl_fresh) as u32,((*p).requests_issued) as u32,((*p).requests_answered) as u32,((*p).requests_rejected) as u32,((*p).requests_unknown) as u32,((*p).requests_timeout) as u32,((*p).param.requested) as i32,((*p).param.accepted) as i32,((*p).param.applied) as i32,((*p).param.k_requested) as i64,((*p).param.k_ref) as i64,((*p).param.old_period) as u32,((*p).param.new_period) as u32,((*p).param.generation_before) as u64,((*p).param.generation_after) as u64,stage_c.as_ptr());
        if !opt.hopmap_update.is_null() {
            let m = &(*p).hopmap;
            let mut map = [0; 21];
            write_hex(&mut map, m.map.as_ptr(), 10);
            trace!(p,c"hopmap_update",c",\"k_requested\":%lld,\"k_sent\":%lld,\"instant\":%u,\"map\":\"%s\",\"k_acked\":%lld,\"k_apply\":%lld,\"generation_before\":%llu,\"generation_after\":%llu,\"queued\":%d,\"accepted\":%d,\"applied\":%d",(m.k_requested) as i64,(m.k_sent) as i64,(m.instant) as u32,map.as_ptr(),(m.k_acked) as i64,(m.k_apply) as i64,(m.generation_before) as u64,(m.generation_after) as u64,(m.queued) as i32,(m.accepted) as i32,(m.applied) as i32);
        }
        if !opt.param_update.is_null() {
            trace!(p,c"param_update",c",\"k_requested\":%lld,\"k_ref\":%lld,\"old_period\":%u,\"new_period\":%u,\"generation_before\":%llu,\"generation_after\":%llu,\"queued\":%d,\"accepted\":%d,\"applied\":%d,\"negotiated\":%d",((*p).param.k_requested) as i64,((*p).param.k_ref) as i64,((*p).param.old_period) as u32,((*p).param.new_period) as u32,((*p).param.generation_before) as u64,((*p).param.generation_after) as u64,((*p).param.queued) as i32,((*p).param.accepted) as i32,((*p).param.applied) as i32,(opt.param_negotiated) as i32);
        }
        for i in 0..(*p).requests_issued as usize {
            let r = &(*p).requests[i];
            power[0] = 0;
            if r.opcode == 0x19 {
                power_fields(&mut power, &r.peer.power);
            }
            let mut features = [0; 21];
            write_hex(&mut features, r.peer.features.as_ptr(), 10);
            trace!(p,c"ll_req",c",\"index\":%u,\"opcode\":%u,\"k_sent\":%lld,\"k_answered\":%lld,\"k_closed\":%lld,\"outcome\":\"%s\",\"reject_reason\":%u,\"peer_features\":\"%s\",\"peer_version\":%u,\"peer_company\":%u,\"peer_subversion\":%u,\"peer_rx_bytes\":%u,\"peer_rx_time_us\":%u,\"peer_tx_bytes\":%u,\"peer_tx_time_us\":%u,\"peer_param\":{\"min\":%u,\"max\":%u,\"latency\":%u,\"timeout_10ms\":%u,\"preferred_unit\":%u,\"ref_slot\":%u,\"offsets\":[%u,%u,%u,%u,%u,%u],\"slice_length\":%u,\"slice_count\":%u}%s",(i) as u32,(r.opcode) as u32,(r.k_sent) as i64,(r.k_answered) as i64,(r.k_closed) as i64,e::sle_ll_request_outcome_name(r.outcome),(r.reject_reason) as u32,features.as_ptr(),(r.peer.spec_version) as u32,(r.peer.company_id) as u32,(r.peer.sub_version) as u32,(r.peer.length.rx_bytes) as u32,(r.peer.length.rx_time_us) as u32,(r.peer.length.tx_bytes) as u32,(r.peer.length.tx_time_us) as u32,(r.peer.param.period_min) as u32,(r.peer.param.period_max) as u32,(r.peer.param.latency_groups) as u32,(r.peer.param.timeout_10ms) as u32,(r.peer.param.preferred_unit) as u32,(r.peer.param.ref_slot) as u32,(r.peer.param.offsets[0]) as u32,(r.peer.param.offsets[1]) as u32,(r.peer.param.offsets[2]) as u32,(r.peer.param.offsets[3]) as u32,(r.peer.param.offsets[4]) as u32,(r.peer.param.offsets[5]) as u32,(r.peer.param.slice_length) as u32,(r.peer.param.slice_count) as u32,power.as_ptr());
        }
        let s = &(*p).ssap;
        for i in 0..s.writes_queued as usize {
            let w = &*(*p).writes.add(i);
            trace!(p,c"ssap_write",c",\"seq\":%u,\"value\":\"%s\",\"queued_k\":%lld,\"response_k\":%lld,\"queued_ns\":%lld,\"response_ns\":%lld,\"verified\":%d,\"echo\":%d",(i) as u32,w.value.as_ptr(),(w.queued_k) as i64,(w.response_k) as i64,(w.queued_ns) as i64,(w.response_ns) as i64,(w.verified) as i32,(w.echo) as i32);
        }
        trace!(p,c"ssap_summary",c",\"writes_queued\":%u,\"rsp_verified\":%u,\"rsp_mismatch\":%u,\"timeouts\":%u,\"last_verified_seq\":%d,\"first_k\":%lld,\"every\":%d,\"value_len\":%d,\"timeout_ns\":%lld,\"cmtc_rsp\":%d,\"cmtc_replied\":%d,\"mtu\":%u,\"handle\":%u,\"failed\":%d,\"state\":%d",(s.writes_queued) as u32,(s.rsp_verified) as u32,(s.rsp_mismatch) as u32,(s.timeouts) as u32,(s.rsp_verified as i32 - 1) as i32,(s.first_k) as i64,(opt.write_every) as i32,(opt.write_len) as i32,(e::SLE_G_SSAP_WRITE_TIMEOUT_NS) as i64,(s.cmtc_rsp) as i32,(s.cmtc_replied) as i32,(s.peer_mtu) as u32,(s.prop_handle) as u32,(s.failed) as i32,(s.state) as i32);
    }
}
