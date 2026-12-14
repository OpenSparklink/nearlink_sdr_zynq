// SPDX-License-Identifier: AGPL-3.0-only

//! G upper services, parameter generations and finite business acceptance.
use crate::{
    iio::sle_iio_now_ns as mono, pl_gateway_calibration::*, pl_gateway_event::pl_g_svc_pl_event,
    pl_gateway_radio::*,
};
use core::{
    ffi::{CStr, c_char, c_void},
    ptr, slice,
};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_gateway_abi as a, runtime_abi as os};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_g_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
#[unsafe(no_mangle)]
pub static mut pl_g_options_value: a::pl_g_options = unsafe { core::mem::zeroed() };
#[unsafe(no_mangle)]
pub static mut pl_g_probe: a::sle_g_aux_probe = unsafe { core::mem::zeroed() };
#[unsafe(no_mangle)]
pub static mut pl_g_interrupted: i32 = 0;
fn writes(o: &a::pl_g_options) -> bool {
    o.events != 0 && o.order == 1
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_request_snapshot(p: *mut a::pl_g_app, l: *const e::sle_link_t) {
    unsafe {
        let mut proc = e::sle_link_procedures::default();
        e::sle_link_get_procedures(l, &mut proc);
        if (*p).requests_issued != 0 {
            (*p).requests[(*p).requests_issued as usize - 1] = (&raw const proc.request)
                .cast::<a::sle_ll_request_record>()
                .read();
        }
        (*p).requests_answered = proc.n_answered;
        (*p).requests_rejected = proc.n_rejected;
        (*p).requests_unknown = proc.n_req_unknown;
        (*p).requests_timeout = proc.n_timeout;
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_param_snapshot(p: *mut a::pl_g_app, l: *const e::sle_link_t) {
    unsafe {
        let mut proc = e::sle_link_procedures::default();
        let mut pending = e::sle_link_pend_param_t::default();
        e::sle_link_get_procedures(l, &mut proc);
        e::sle_link_get_pending_param(l, &mut pending);
        let r = &mut (*p).param;
        if r.requested == 0 || r.applied != 0 {
            return;
        }
        if r.queued == 0
            && pending.active != 0
            && (a::pl_g_options_value.param_negotiated == 0
                || (u32::from(proc.request.opcode) == e::SLE_CTRL_PARAM_REQ
                    && proc.request.outcome == e::sle_ll_request_outcome_SLE_LL_REQ_ANSWERED))
        {
            r.queued = 1;
            r.k_ref = pending.k_ref;
            r.selected = (&raw const pending.p)
                .cast::<a::sle_param_update_t>()
                .read();
            r.new_period = u32::from(r.selected.period_slots);
        }
        r.accepted = i32::from(
            r.queued != 0 && pending.active != 0 && pending.k_ref == r.k_ref && pending.acked != 0,
        );
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_hopmap_snapshot(p: *mut a::pl_g_app, l: *const e::sle_link_t) {
    unsafe {
        let mut pending = e::sle_link_pend_map_t::default();
        e::sle_link_get_pending_map(l, &mut pending);
        let m = &mut (*p).hopmap;
        if m.queued == 0 || m.applied != 0 || pending.instant != m.instant || pending.map != m.map {
            return;
        }
        m.k_sent = pending.k_sent;
        m.k_acked = pending.k_acked;
        m.accepted = i32::from(pending.acked != 0 && pending.active != 0);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_hopmap_select(
    l: *const e::sle_link_t,
    map: *mut u8,
    instant: *mut u32,
) -> i32 {
    unsafe {
        if e::sle_link_hopmap_choose(
            l,
            2,
            i64::from(a::pl_g_options_value.hopmap_k),
            map,
            instant,
        ) != 0
        {
            return -1;
        }
        if !a::pl_g_options_value.hopmap_spec.is_null() {
            ptr::copy_nonoverlapping(
                (&raw const a::pl_g_options_value.hopmap).cast::<u8>(),
                map,
                10,
            );
        }
        let mut used = [0; 76];
        if e::sle_hop_map_used(map, 10, used.as_mut_ptr()) >= 2 {
            0
        } else {
            -1
        }
    }
}
unsafe fn schedule_cache(p: *mut a::pl_g_app, l: *const e::sle_link_t) {
    unsafe {
        let mut s = e::sle_conn_sched_t::default();
        e::sle_link_get_schedule(l, &mut s);
        (*p).period_ns = i64::from(s.period_slots) * s.slot_ns;
        let half = i64::from(a::PL_WINDOW_US) * 4;
        (*p).peer_bound =
            (crate::clock::sle_ns_to_samples((*p).period_ns, e::RADIO_FS) / 2 - half).max(half);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_param_generation(
    p: *mut a::pl_g_app,
    l: *const e::sle_link_t,
    tx: *const e::sle_link_tx_t,
) -> i32 {
    unsafe {
        let tx = &*tx;
        let mut cfg = e::sle_link_configuration::default();
        e::sle_link_get_configuration(l, &mut cfg);
        if cfg.order != e::sle_link_order_t_SLE_LINK_FIRST {
            return -1;
        }
        if cfg.generation == (*p).connection_generation {
            return 0;
        }
        let m = &mut (*p).hopmap;
        if m.queued != 0 && m.applied == 0 && tx.n_apply == 1 && tx.apply[0].what == 2 {
            let mut used = [0; 76];
            let n = e::sle_hop_map_used(m.map.as_ptr(), 10, used.as_mut_ptr());
            if m.accepted == 0
                || m.k_sent != m.k_requested
                || m.k_acked < m.k_sent
                || m.k_acked >= tx.k
                || tx.ev.slot != m.instant
                || tx.apply[0].k != tx.k
                || m.generation_before != (*p).connection_generation
                || cfg.generation != m.generation_before + 1
                || cfg.schedule.n_used != n
                || cfg.schedule.used[..n as usize] != used[..n as usize]
                || cfg.profile.hop_map[..10] != m.map
            {
                return -1;
            }
            m.applied = 1;
            m.k_apply = tx.k;
            m.generation_after = cfg.generation;
            (*p).connection_generation = cfg.generation;
            return 0;
        }
        let r = &mut (*p).param;
        if r.queued == 0
            || r.accepted == 0
            || r.applied != 0
            || tx.k != r.k_ref + 1
            || tx.n_apply != 1
            || tx.apply[0].what != 1
            || tx.apply[0].k != r.k_ref + 1
            || r.generation_before != (*p).connection_generation
            || cfg.generation != r.generation_before + 1
            || cfg.schedule.period_slots != r.new_period
            || cfg.profile.latency_groups != r.selected.latency_groups
            || cfg.profile.timeout_10ms != r.selected.timeout_10ms
        {
            return -1;
        }
        r.applied = 1;
        r.generation_after = cfg.generation;
        (*p).connection_generation = cfg.generation;
        schedule_cache(p, l);
        0
    }
}
unsafe fn bounded_complete(p: *mut a::pl_g_app) {
    unsafe {
        let n = (*p).active;
        let l = (*p).n_link.cast();
        if n.is_null() || (*n).complete != 0 || (*p).n_link.is_null() {
            return;
        }
        let mut m = e::sle_link_metrics::default();
        let mut proc = e::sle_link_procedures::default();
        e::sle_link_get_metrics(l, &mut m);
        e::sle_link_get_procedures(l, &mut proc);
        (*n).acked = m.n_ack.wrapping_sub((*n).ack_before);
        (*n).duplicates = m.n_dup.wrapping_sub((*n).dup_before);
        (*n).delta_tx = m.n_tx.wrapping_sub((*n).tx_before);
        (*n).delta_retx = m.n_retx.wrapping_sub((*n).retx_before);
        (*n).delta_miss = m.n_miss.wrapping_sub((*n).miss_before);
        (*n).delta_deliver = m.n_deliver.wrapping_sub((*n).deliver_before);
        (*n).delta_badbody = m.n_badbody.wrapping_sub((*n).badbody_before);
        (*n).link_down = e::sle_link_is_down(l) as u32;
        (*n).ack_proc = proc.n_ack.wrapping_sub((*n).proc_ack_before);
        if proc.n_rx != (*n).proc_rx_before {
            (*n).ctrl = (&raw const proc.last)
                .cast::<a::sle_ll_proc_record>()
                .read();
        }
        (*n).complete = 1;
        (*p).duplicate += (*n).duplicates;
        if (*n).event_class == pl::sle_io_event_class_SLE_IO_EVENT_MISMATCH {
            (*p).mismatch += 1;
        } else if (*n).event_class != pl::sle_io_event_class_SLE_IO_EVENT_PREPARE_LATE
            && (*n).peer == 0
        {
            if (*n).reply_kind == e::sle_rx_kind_t_SLE_RX_BODYFAIL as i32 {
                (*p).bodyfail += 1;
            } else if (*n).played != 0 {
                (*p).other += 1;
            } else {
                (*p).no_reply += 1;
            }
        }
        (*n).done_ns = mono();
        if writes(&(&raw const a::pl_g_options_value).read()) {
            pl_g_request_snapshot(p, l);
            pl_g_param_snapshot(p, l);
            pl_g_hopmap_snapshot(p, l);
            (*n).outcome = if (*n).reply_kind == e::sle_rx_kind_t_SLE_RX_BODYFAIL as i32 {
                c"bodyfail"
            } else if (*n).reply_kind == 0 {
                c"no_reply"
            } else if (*n).acked != 0 {
                c"acked"
            } else if (*n).tx_empty != 0 {
                c"empty_reply"
            } else {
                c"unacked"
            }
            .as_ptr();
        } else {
            (*n).outcome = if (*n).played != 0 && (*n).peer != 0 {
                if (*n).delivered != 0 {
                    c"delivered"
                } else {
                    c"no_delivery"
                }
            } else {
                c"no_reply_or_peer"
            }
            .as_ptr();
        }
    }
}
unsafe fn bounded_ok(p: *const a::pl_g_app) -> bool {
    unsafe {
        let opt = (&raw const a::pl_g_options_value).read();
        let l = (*p).n_link.cast();
        if (*p).err != 0
            || (*p).n_started != opt.events as u32
            || (*p).n_link.is_null()
            || e::sle_link_is_down(l) != 0
        {
            return false;
        }
        if !writes(&opt) {
            let mut delivered = 0;
            for k in 0..opt.events {
                let n = &*a::pl_g_event_at(p, k as u32);
                if n.complete == 0 {
                    return false;
                }
                if n.peer == 0 {
                    if n.delivered != 0 || n.duplicates != 0 {
                        return false;
                    }
                    continue;
                }
                if n.played == 0 {
                    return false;
                }
                if n.delivered != 0 {
                    if n.delivered != 1
                        || n.duplicates != 0
                        || n.payload_valid == 0
                        || n.identity != delivered
                    {
                        return false;
                    }
                    delivered += 1;
                } else if n.duplicates != 1 {
                    return false;
                }
            }
            return delivered == (*p).n_delivered;
        }
        let mut proc = e::sle_link_procedures::default();
        e::sle_link_get_procedures(l, &mut proc);
        if e::sle_g_ssap_done((&raw const (*p).ssap).cast()) == 0
            || (*p).link_ups != 1
            || (*p).requests_issued != opt.ll_count
            || proc.n_requests != opt.ll_count
            || proc.n_answered != opt.ll_count
            || proc.request_pending != 0
            || proc.n_rejected != 0
            || proc.n_req_unknown != 0
            || proc.n_timeout != 0
        {
            return false;
        }
        let r = &(*p).param;
        if !opt.param_update.is_null()
            && (r.applied == 0
                || r.accepted == 0
                || r.k_requested != i64::from(opt.param_k)
                || r.new_period != opt.param_period as u32
                || r.generation_after != r.generation_before + 1)
        {
            return false;
        }
        let m = &(*p).hopmap;
        if !opt.hopmap_update.is_null()
            && (m.applied == 0
                || m.accepted == 0
                || m.k_sent != i64::from(opt.hopmap_k)
                || m.k_acked < m.k_sent
                || m.k_apply != i64::from(opt.hopmap_k) + i64::from(e::SLE_PARAM_INSTANT_GROUPS)
                || m.k_acked >= m.k_apply
                || m.generation_after != m.generation_before + 1)
        {
            return false;
        }
        for i in 0..opt.ll_count as usize {
            let r = &(*p).requests[i];
            if r.opcode != opt.ll_opcodes[i]
                || r.outcome != e::sle_ll_request_outcome_SLE_LL_REQ_ANSWERED
                || r.k_sent < 0
                || r.k_answered < r.k_sent
                || (u32::from(opt.ll_opcodes[i]) != e::SLE_CTRL_PARAM_REQ
                    && r.k_answered >= (*p).ssap.first_k)
                || (i != 0 && r.k_sent <= (*p).requests[i - 1].k_answered)
            {
                return false;
            }
        }
        let (mut fresh, mut tx, mut retx, mut ack, mut dup, mut miss, mut deliver, mut badbody) =
            (0, 0, 0, 0, 0, 0, 0, 0);
        let (mut ctrl_rx, mut ctrl_fresh, mut ctrl_ack, mut ctrl_queued) = (0, 0, 0, 0);
        for k in 0..opt.events {
            let n = &*a::pl_g_event_at(p, k as u32);
            if n.event_class == pl::sle_io_event_class_SLE_IO_EVENT_PREPARE_LATE {
                if n.complete == 0
                    || n.played != 0
                    || n.link_down != 0
                    || n.reply_kind != 0
                    || n.delta_tx != 0
                    || n.delta_retx != 0
                    || n.acked != 0
                    || n.duplicates != 0
                    || n.delta_deliver != 0
                    || n.delta_badbody != 0
                    || n.delta_miss != 1
                {
                    return false;
                }
                miss += n.delta_miss;
                continue;
            }
            if n.complete == 0
                || n.played == 0
                || n.link_down != 0
                || n.delta_tx != 1
                || n.delta_retx != n.retx
                || n.acked > 1
                || n.duplicates > 1
                || n.delta_miss != u32::from(n.reply_kind == 0)
            {
                return false;
            }
            if n.ack_proc > n.acked
                || (n.tx_proc != 0 && (n.tx_empty != 0 || n.write_seq != -1))
                || (n.ctrl.present != 0 && (n.ctrl.k != n.k || n.ctrl.queue_error != 0))
            {
                return false;
            }
            ctrl_rx += n.ctrl.present as u32;
            ctrl_queued += u32::from(
                n.ctrl.present != 0
                    && (n.ctrl.action == e::sle_ll_proc_rx_SLE_LL_PROC_REPLY_QUEUED
                        || n.ctrl.action == e::sle_ll_proc_rx_SLE_LL_PROC_UNKNOWN_QUEUED),
            );
            ctrl_fresh += u32::from(n.tx_empty == 0 && n.retx == 0 && n.tx_proc != 0);
            ctrl_ack += n.ack_proc;
            fresh += u32::from(n.tx_empty == 0 && n.retx == 0);
            tx += n.delta_tx;
            retx += n.delta_retx;
            ack += n.acked;
            dup += n.duplicates;
            miss += n.delta_miss;
            deliver += n.delta_deliver;
            badbody += n.delta_badbody;
        }
        let mut metrics = e::sle_link_metrics::default();
        e::sle_link_get_metrics(l, &mut metrics);
        let tail = u32::from(metrics.has_current != 0 && metrics.current_sent != 0);
        let local = (*p).requests_issued
            + u32::from(r.queued != 0 && opt.param_negotiated == 0)
            + m.queued as u32;
        fresh == ack + tail
            && tx == metrics.n_tx
            && retx == metrics.n_retx
            && ack == metrics.n_ack
            && dup == metrics.n_dup
            && miss == metrics.n_miss
            && deliver == metrics.n_deliver
            && badbody == metrics.n_badbody
            && metrics.data_queued == 0
            && metrics.control_queued == 0
            && proc.n_queue_failed == 0
            && ctrl_rx == proc.n_rx
            && ctrl_queued + local == proc.n_queued
            && ctrl_fresh == proc.n_fresh
            && ctrl_ack == proc.n_ack
            && ctrl_fresh == ctrl_ack + u32::from(tail != 0 && metrics.current_control != 0)
            && ctrl_queued + local == ctrl_fresh
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_before_trace(p: *mut a::pl_g_app, kind: *const c_char) {
    unsafe {
        let kind = CStr::from_ptr(kind);
        if a::pl_g_options_value.events != 0 && kind == c"access_accepted" {
            (*p).accepted_ns = mono();
        }
        if kind == c"pl_event" && (*p).peer_pending != 0 {
            if e::sle_link_follow_peer_anchor(
                (*p).peer_link.cast(),
                (&raw mut (*p).peer_clock).cast(),
                e::RADIO_FS,
                a::pl_g_options_value.anchor_transfer,
            ) != 0
            {
                pl_g_fail(p, c"peer_anchor_transfer".as_ptr(), -(pl::ERANGE as i32));
            }
            if !(*p).active.is_null() {
                (*(*p).active).peer_offset_next = (*p).peer_clock.offset;
            }
            (*p).peer_pending = 0;
        }
        if a::pl_g_options_value.events != 0 && kind == c"pl_event" {
            bounded_complete(p);
        }
    }
}
#[allow(clippy::unnecessary_cast)] // Target libc time fields differ in width.
unsafe extern "C" fn begin(ctx: *mut c_void, l: *mut e::sle_link_t) {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let opt = (&raw const a::pl_g_options_value).read();
        let mut cfg = e::sle_link_configuration::default();
        e::sle_link_get_configuration(l, &mut cfg);
        (*p).peer_clock = Default::default();
        (*p).peer_tracking = 1;
        (*p).peer_link = l.cast();
        (*p).peer_pending = 0;
        schedule_cache(p, l);
        if opt.fixed_16m != 0 || cfg.profile.first_bw != 0 || cfg.profile.first_frame_type == 1 {
            let mut ev = e::sle_conn_event_t::default();
            e::sle_conn_event(&cfg.schedule, 0, &mut ev);
            if crate::pl_gateway_radio::pl_g_ensure_rx(
                p,
                ev.mhz,
                ev.white_seed.into(),
                1,
                cfg.profile.first_lid,
                cfg.profile.first_crc_init,
            ) != 0
            {
                return;
            }
        }
        if opt.events != 0 {
            (*p).n_link = l.cast();
            (*p).connection_ns = mono();
            (*p).quiet = 1;
            (*p).connection_generation = cfg.generation;
            if writes(&opt) {
                let mut t = os::timespec::default();
                os::clock_gettime(os::CLOCK_REALTIME as i32, &mut t);
                (*p).clock_real_ns = t.tv_sec as i64 * 1_000_000_000 + t.tv_nsec as i64;
                (*p).clock_mono_ns = mono();
            }
            if (*p).recall_start_ns == 0 {
                (*p).recall_start_ns = (*p).accepted_ns;
                (*p).recall_end_ns = (*p).accepted_ns;
            }
        }
        if opt.ssap_mtu != 0 {
            e::sle_g_ssap_begin((&raw mut (*p).ssap).cast());
        }
        trace!(p, c"connection_begin", c"");
    }
}
unsafe extern "C" fn pre_event(ctx: *mut c_void, l: *mut e::sle_link_t, valid: u32) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let opt = (&raw const a::pl_g_options_value).read();
        let mut cfg = e::sle_link_configuration::default();
        let mut proc = e::sle_link_procedures::default();
        let mut param = e::sle_link_pend_param_t::default();
        let mut map = e::sle_link_pend_map_t::default();
        e::sle_link_get_configuration(l, &mut cfg);
        e::sle_link_get_procedures(l, &mut proc);
        e::sle_link_get_pending_param(l, &mut param);
        e::sle_link_get_pending_map(l, &mut map);
        if opt.events != 0 && (*p).n_started >= opt.events as u32 {
            (*p).g.reason = if writes(&opt) && (*p).ssap.failed != 0 {
                if (*p).ssap.failure.is_null() {
                    c"ssap_failed".as_ptr()
                } else {
                    (*p).ssap.failure
                }
            } else {
                c"events_incomplete".as_ptr()
            };
            return -1;
        }
        if opt.events != 0 && opt.order == 0 && e::sle_link_idle(l) != 0 {
            (*p).reverse_payload = (*p).reverse_offered as u8 ^ 0xa5;
            if e::sle_link_push(
                l,
                e::SLE_PTYPE_DATA as u8,
                &raw const (*p).reverse_payload,
                1,
            ) != 0
            {
                (*p).g.reason = c"lmac_reverse_queue".as_ptr();
                return -1;
            }
            (*p).reverse_offered += 1;
        }
        if !opt.hopmap_update.is_null()
            && (*p).hopmap.queued == 0
            && e::sle_link_last_event(l) + 1 >= i64::from(opt.hopmap_k)
        {
            let mut bits = [0; 10];
            let mut instant = 0;
            if e::sle_link_last_event(l) + 1 != i64::from(opt.hopmap_k)
                || (*p).link_ups == 0
                || e::sle_link_idle(l) == 0
                || proc.request_pending != 0
                || proc.crypto_window != 0
                || pl_g_hopmap_select(l, bits.as_mut_ptr(), &mut instant) != 0
                || e::sle_link_hopmap_update(l, bits.as_ptr(), instant) != 0
            {
                (*p).g.reason = c"hopmap_update_queue".as_ptr();
                return -1;
            }
            (*p).hopmap = a::pl_g_hopmap_record {
                queued: 1,
                k_requested: i64::from(opt.hopmap_k),
                k_sent: -1,
                k_acked: -1,
                k_apply: -1,
                instant,
                generation_before: cfg.generation,
                map: bits,
                ..Default::default()
            };
        }
        if !opt.param_update.is_null()
            && (*p).param.requested == 0
            && e::sle_link_last_event(l) + 1 >= i64::from(opt.param_k)
        {
            let r = e::sle_param_req_t {
                period_min: opt.param_period as u16,
                period_max: opt.param_period as u16,
                latency_groups: if opt.param_latency < 0 {
                    cfg.profile.latency_groups
                } else {
                    opt.param_latency as u16
                },
                timeout_10ms: if opt.param_timeout < 0 {
                    cfg.profile.timeout_10ms
                } else {
                    opt.param_timeout as u16
                },
                ref_slot: cfg.schedule.base_slot,
                offsets: [u16::MAX; 6],
                ..Default::default()
            };
            let mut chosen = e::sle_param_update_t::default();
            if e::sle_link_last_event(l) + 1 != i64::from(opt.param_k)
                || (*p).link_ups == 0
                || proc.request_pending != 0
                || param.active != 0
                || map.active != 0
                || proc.crypto_window != 0
                || (opt.param_negotiated != 0
                    && ((*p).requests_issued >= opt.ll_count
                        || u32::from(opt.ll_opcodes[(*p).requests_issued as usize])
                            != e::SLE_CTRL_PARAM_REQ))
                || e::sle_link_param_choose(l, &r, i64::from(opt.param_k), &mut chosen) != 0
                || if opt.param_negotiated != 0 {
                    e::sle_link_param_request(l, &r) != 0
                } else {
                    e::sle_link_param_update(l, &chosen) != 0
                }
            {
                (*p).g.reason = c"param_update_queue".as_ptr();
                return -1;
            }
            (*p).param = a::pl_g_param_record {
                requested: 1,
                k_requested: i64::from(opt.param_k),
                k_ref: -1,
                old_period: cfg.schedule.period_slots,
                generation_before: cfg.generation,
                ..Default::default()
            };
            if opt.param_negotiated != 0 {
                (*p).requests_issued += 1;
                pl_g_request_snapshot(p, l);
            }
            pl_g_param_snapshot(p, l);
        }
        if opt.ll_count != 0 {
            pl_g_request_snapshot(p, l);
            if (*p).requests_issued < opt.ll_count
                && u32::from(opt.ll_opcodes[(*p).requests_issued as usize]) != e::SLE_CTRL_PARAM_REQ
            {
                if (*p).link_ups != 0 && e::sle_link_idle(l) != 0 && proc.crypto_window == 0 {
                    if e::sle_link_ll_request(l, opt.ll_opcodes[(*p).requests_issued as usize]) != 0
                    {
                        (*p).g.reason = c"ll_request_queue".as_ptr();
                        return -1;
                    }
                    (*p).requests_issued += 1;
                    pl_g_request_snapshot(p, l);
                }
                return 0;
            }
            if proc.request_pending != 0 && u32::from(proc.request.opcode) != e::SLE_CTRL_PARAM_REQ
            {
                return 0;
            }
        }
        if opt.ssap_mtu != 0 {
            e::sle_g_ssap_pre_event(
                (&raw mut (*p).ssap).cast(),
                l,
                valid,
                mono(),
                &raw mut (*p).g.reason,
            )
        } else {
            0
        }
    }
}
unsafe extern "C" fn link_up(ctx: *mut c_void, l: *mut e::sle_link_t, peer: i64, k: i64) {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        if writes(&(&raw const a::pl_g_options_value).read()) {
            (*p).link_ups += 1;
            (*p).link_up_k = k;
        }
        trace!(p, c"link_up", c",\"peer_ns\":%lld,\"k\":%lld", peer, k);
        if a::pl_g_options_value.ssap_mtu != 0 {
            e::sle_g_ssap_link_up((&raw mut (*p).ssap).cast(), l);
        }
    }
}
unsafe extern "C" fn deliver(
    ctx: *mut c_void,
    l: *mut e::sle_link_t,
    ptype: u8,
    data: *const u8,
    n: usize,
) {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let opt = (&raw const a::pl_g_options_value).read();
        if opt.events != 0 && !writes(&opt) {
            let event = (*p).active;
            if event.is_null() {
                (*p).err = 1;
                (*p).g.reason = c"events_delivery_without_event".as_ptr();
                return;
            }
            (*event).delivered += 1;
            (*event).len = n as u32;
            if u32::from(ptype) == e::SLE_PTYPE_DATA && n == 19 {
                ptr::copy_nonoverlapping(data, (&raw mut (*event).payload).cast(), 19);
                let d = slice::from_raw_parts(data, 19);
                (*event).identity = u32::from_le_bytes(d[6..10].try_into().unwrap());
                let mut expected = [0; 19];
                crate::pl_terminal_event::pl_t_event_payload(
                    expected.as_mut_ptr(),
                    (*event).identity,
                );
                (*event).payload_valid = i32::from(expected == d);
            }
            if (*event).delivered != 1
                || (*event).payload_valid == 0
                || (*event).identity != (*p).n_delivered
            {
                (*p).err = 1;
                (*p).g.reason = c"events_delivery_identity_or_order".as_ptr();
            }
            (*p).n_delivered += 1;
            return;
        }
        trace!(
            p,
            c"deliver",
            c",\"ptype\":%u,\"len\":%zu",
            u32::from(ptype),
            n
        );
        if writes(&opt) {
            let event = (*p).active;
            if event.is_null() {
                (*p).err = 1;
                (*p).g.reason = c"events_delivery_without_event".as_ptr();
                return;
            }
            (*event).delivered += 1;
            if u32::from(ptype) == e::SLE_PTYPE_DATA {
                if n > (*event).payload.len() || (*event).delivered_len != 0 {
                    (*p).err = 1;
                    (*p).g.reason = c"events_sdu_capture".as_ptr();
                    return;
                }
                ptr::copy_nonoverlapping(data, (&raw mut (*event).payload).cast(), n);
                (*event).delivered_len = n as u32;
            }
            e::sle_g_ssap_arrival((&raw mut (*p).ssap).cast(), (*event).k, mono());
        }
        if opt.ssap_mtu != 0 && u32::from(ptype) == e::SLE_PTYPE_DATA {
            e::sle_g_ssap_deliver((&raw mut (*p).ssap).cast(), l, data, n);
        }
    }
}
unsafe extern "C" fn accepted(
    ctx: *mut c_void,
    first: i64,
    last: i64,
    now: i64,
    supervision: i64,
    _valid: u32,
) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let opt = (&raw const a::pl_g_options_value).read();
        if (opt.connection_bw != 0 || opt.connection_format == 1) && (*p).r.rate_cal_pending != 0 {
            return 0;
        }
        if opt.events != 0 {
            if (*p).n_started != opt.events as u32 || !bounded_ok(p) {
                return 0;
            }
            (*p).g.reason = c"events_sustained_complete".as_ptr();
            return 1;
        }
        if (opt.ssap_mtu != 0 && e::sle_g_ssap_done((&raw const (*p).ssap).cast()) == 0)
            || e::radio_maintained(
                first,
                last,
                now,
                i64::from(opt.hold_seconds) * 1_000_000_000,
                supervision,
                100_000_000,
            ) == 0
        {
            return 0;
        }
        (*p).g.reason = if !opt.ssap_write.is_null() {
            c"ssap_write_verified"
        } else if opt.ssap_mtu != 0 {
            c"ssap_mtu_verified"
        } else {
            c"connection_maintained"
        }
        .as_ptr();
        1
    }
}
unsafe extern "C" fn terminal(ctx: *mut c_void, l: *mut e::sle_link_t, result: i32) {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let opt = (&raw const a::pl_g_options_value).read();
        let mut m = e::sle_link_metrics::default();
        let mut proc = e::sle_link_procedures::default();
        e::sle_link_get_metrics(l, &mut m);
        e::sle_link_get_procedures(l, &mut proc);
        if opt.events != 0 {
            if writes(&opt) {
                pl_g_request_snapshot(p, l);
                (*p).sustained_ok = i32::from(bounded_ok(p));
                (*p).connection_end_ns = mono();
                (*p).ll_tx = m.n_tx;
                (*p).ll_retx = m.n_retx;
                (*p).ll_ack = m.n_ack;
                (*p).ll_dup = m.n_dup;
                (*p).ll_miss = m.n_miss;
                (*p).ll_deliver = m.n_deliver;
                (*p).ll_badbody = m.n_badbody;
                (*p).ll_tail = u32::from(m.has_current != 0 && m.current_sent != 0);
                (*p).ll_queued = m.data_queued + m.control_queued;
                (*p).ll_ctrl_rx = proc.n_rx;
                (*p).ll_ctrl_queued = proc.n_queued;
                (*p).ll_ctrl_fresh = proc.n_fresh;
                (*p).ll_ctrl_ack = proc.n_ack;
                (*p).ll_ctrl_failed = proc.n_queue_failed;
                (*p).ll_ctrl_tail = u32::from((*p).ll_tail != 0 && m.current_control != 0);
            }
            if result == 0 && bounded_ok(p) {
                (*p).g.reason = c"events_sustained_complete".as_ptr();
            } else {
                (*p).err = 1;
                if (*p).g.reason.is_null() {
                    (*p).g.reason = c"events_incomplete".as_ptr();
                }
            }
            (*p).n_link = ptr::null_mut();
        }
        trace!(p, c"connection_terminal", c",\"result\":%d", result);
    }
}
unsafe extern "C" fn slack(
    ctx: *mut c_void,
    plan: *const e::sle_access_plan_t,
    stage: *const c_char,
    now: i64,
    tx: i64,
    rx: i64,
) {
    unsafe {
        pl_g_svc_access_slack(ctx, plan.cast(), stage, now, tx, rx);
    }
}
const PORT: e::sle_radio_port_ops = e::sle_radio_port_ops {
    now: Some(pl_g_port_now),
    rx_head: Some(pl_g_port_now),
    tx_head: Some(pl_g_port_tx_head),
    mute: Some(pl_g_port_mute),
    set_mute: Some(pl_g_port_set_mute),
    depth: Some(pl_g_port_depth),
    caps: Some(pl_g_port_caps),
    ..unsafe { core::mem::zeroed() }
};
const SERVICES: e::sle_ll_g_services = e::sle_ll_g_services {
    live: Some(pl_g_svc_live),
    interrupted: Some(pl_g_svc_interrupted),
    pause: Some(pl_g_svc_pause),
    mono_ns: Some(pl_g_svc_mono),
    issue: Some(pl_g_svc_issue),
    tune: Some(pl_g_svc_tune),
    read_frame: Some(pl_g_svc_read),
    frame_record: Some(pl_g_svc_frame_record),
    calibrate: Some(pl_g_svc_calibrate),
    cal_fresh: Some(pl_g_svc_cal_fresh),
    access_lead: Some(pl_g_svc_access_lead),
    access_response_lead: Some(pl_g_svc_response_lead),
    tx_index: Some(pl_g_svc_tx_index),
    observe_cal: Some(pl_g_svc_observe_cal),
    access_slack: Some(slack),
    access_trace_flush: Some(pl_g_svc_access_flush),
    stop_radio: Some(pl_g_svc_stop),
    pl_event: Some(pl_g_svc_pl_event),
};
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_bind_services(
    p: *mut a::pl_g_app,
    upper: *const e::sle_ll_upper_ops,
) {
    unsafe {
        let g = (&raw mut (*p).g).cast::<e::sle_ll_g>();
        (*g).port = e::sle_radio_port {
            ops: &PORT,
            ctx: p.cast(),
        };
        (*g).service_ctx = p.cast();
        (*g).services = &SERVICES;
        (*g).upper = e::sle_ll_upper_ops {
            ctx: p.cast(),
            begin: Some(begin),
            pre_event: Some(pre_event),
            on_link_up: Some(link_up),
            on_deliver: Some(deliver),
            on_peer_frame: None,
            accepted: Some(accepted),
            terminal: Some(terminal),
            trace: (*upper).trace,
        };
    }
}
