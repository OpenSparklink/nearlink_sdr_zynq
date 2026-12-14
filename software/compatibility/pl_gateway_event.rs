// SPDX-License-Identifier: AGPL-3.0-only

//! G PL FIRST/SECOND events, including exact terminal and RX-record identity.
use crate::{
    clock::{sle_ns_to_samples as ns, sle_samples_to_ns as samples},
    iio::sle_iio_now_ns as mono,
    pl_event::sle_radio_pl_io_event_submit,
    pl_gateway_calibration::{pl_g_cal_refresh, pl_g_peer_observe, pl_g_svc_cal_fresh},
    pl_gateway_radio::*,
    pl_retained::{retained_collect_at_deadline, sle_radio_pl_io_retained_self},
    pl_transport_event::sle_io_event_classify,
    pl_tx::sle_radio_pl_io_reply_status,
    pl_wait::sample_deadline_ns,
};
use core::{ffi::CStr, ptr, slice};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_gateway_abi as a};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_g_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
const FS: u32 = e::RADIO_FS;
const HALF: i64 = a::PL_WINDOW_US as i64 * 4;
const PRE: i64 = e::SLE_PREAMBLE_NS as i64 * FS as i64 / 1_000_000_000;
struct Observation {
    n: *mut a::pl_g_event,
    st: pl::sle_radio_pl_io_reply_st,
    count: usize,
    have_peer: i32,
    status_valid: i32,
    status_error: i32,
    now_valid: i32,
    now: i64,
    end: i64,
    exit: &'static CStr,
}
impl Default for Observation {
    fn default() -> Self {
        Self {
            n: ptr::null_mut(),
            st: Default::default(),
            count: 0,
            have_peer: 0,
            status_valid: 0,
            status_error: 0,
            now_valid: 0,
            now: 0,
            end: 0,
            exit: c"not_entered",
        }
    }
}
fn wire(tx: &e::sle_link_tx_t) -> u32 {
    if tx.empty != 0 {
        0
    } else {
        u32::from(tx.len) + u32::from(tx.mic_bytes)
    }
}
fn info(tx: &e::sle_link_tx_t) -> u32 {
    u32::from(tx.ptype & 3)
        | if tx.empty != 0 { 4 } else { 0 }
        | if tx.sn != 0 { 8 } else { 0 }
        | if tx.nesn != 0 { 16 } else { 0 }
        | if tx.flow != 0 { 32 } else { 0 }
}
fn frame_ok(v: &e::sle_frame_t, seed: u8) -> bool {
    v.kind == e::sle_frame_kind_t_SLE_FRAME_CONNECT && v.seed == seed && v.crc12_ok != 0
}
unsafe fn self_ok(v: &e::sle_frame_t, tx: &e::sle_link_tx_t, flipped: i32) -> bool {
    unsafe {
        frame_ok(v, tx.ev.white_seed)
            && v.conn_empty == tx.empty
            && v.conn_sn == tx.sn
            && i32::from(v.conn_nesn) == (i32::from(tx.nesn) ^ flipped)
            && v.conn_flow == tx.flow
            && v.conn_pkt_type == tx.ptype
            && v.payload_len == tx.len
            && (tx.len == 0
                || (v.has_crc24 != 0
                    && v.crc24_ok != 0
                    && v.payload[..tx.len as usize]
                        == *slice::from_raw_parts(tx.data, tx.len as usize)))
    }
}
unsafe fn fail(p: *mut a::pl_g_app, reason: &CStr) -> Result<bool, ()> {
    unsafe {
        (*p).g.reason = reason.as_ptr();
    }
    Err(())
}
unsafe fn late(p: *mut a::pl_g_app, n: *mut a::pl_g_event, out: &mut e::sle_ll_g_event_result) {
    unsafe {
        (*p).prepare_late += 1;
        if !n.is_null() {
            (*n).event_class = pl::sle_io_event_class_SLE_IO_EVENT_PREPARE_LATE;
        }
        out.kind = e::sle_rx_kind_t_SLE_RX_NONE;
        out.prepare_late = 1;
    }
}
fn copy_peer(out: &mut e::sle_ll_g_event_result, f: &e::sle_found_frame_t) {
    out.peer = f.frame;
    out.lmac_valid = f.lmac_valid;
    out.lmac_bits = f.lmac_bits;
    out.lmac_acked = f.lmac_acked;
    out.security_valid = f.security_valid;
    out.mic_pass = f.mic_pass;
    out.tx_counter = f.tx_counter;
    out.rx_counter = f.rx_counter;
}
unsafe fn execute(
    p: *mut a::pl_g_app,
    l: *const e::sle_link_t,
    tx: &e::sle_link_tx_t,
    out: &mut e::sle_ll_g_event_result,
    o: &mut Observation,
) -> Result<bool, ()> {
    unsafe {
        let opt = (&raw const a::pl_g_options_value).read();
        let ctx = p.cast();
        let radio = (&raw mut (*p).r).cast();
        let cal = (&raw const (*p).cal).cast();
        let mut cfg = e::sle_link_configuration::default();
        e::sle_link_get_configuration(l, &mut cfg);
        let writes = opt.events != 0 && opt.order == 1;
        if opt.events != 0 {
            o.n = a::pl_g_event_begin(p, (tx as *const e::sle_link_tx_t).cast());
            let n = o.n;
            if n.is_null() {
                return fail(p, c"events_nonconsecutive");
            }
            (*n).tx_sn = u32::from(tx.sn);
            (*n).tx_nesn = u32::from(tx.nesn);
            (*n).tx_empty = u32::from(tx.empty);
            (*n).retx = tx.retx as u32;
            if opt.order == 0 && tx.empty == 0 {
                (*n).reverse_valid = 1;
                (*n).reverse_id = (*p).reverse_offered - 1;
                (*n).reverse_byte = u32::from(tx.data.read());
            }
            let mut m = e::sle_link_metrics::default();
            let mut proc = e::sle_link_procedures::default();
            e::sle_link_get_metrics(l, &mut m);
            e::sle_link_get_procedures(l, &mut proc);
            (*n).ack_before = m.n_ack;
            (*n).dup_before = m.n_dup;
            (*n).proc_rx_before = proc.n_rx;
            (*n).proc_ack_before = proc.n_ack;
            (*n).tx_proc = u32::from(tx.empty == 0 && m.current_control != 0);
            (*n).tx_before = m.n_tx;
            (*n).retx_before = m.n_retx;
            (*n).miss_before = m.n_miss;
            (*n).deliver_before = m.n_deliver;
            (*n).badbody_before = m.n_badbody;
            if writes {
                (*n).len = u32::from(tx.len);
                (*n).write_seq = e::sle_g_ssap_tx_sequence((&raw const (*p).ssap).cast(), tx.data);
            }
            if writes
                && a::pl_g_param_generation(p, l.cast(), (tx as *const e::sle_link_tx_t).cast())
                    != 0
            {
                return fail(p, c"events_profile_changed");
            }
            if !writes && cfg.order != e::sle_link_order_t_SLE_LINK_SECOND {
                return fail(p, c"events_require_g_second");
            }
        }
        let n = o.n;
        let first = cfg.order == e::sle_link_order_t_SLE_LINK_FIRST;
        let sync = ns(tx.ev.t_ns, FS);
        let peer_offset = (*p).peer_clock.offset;
        if pl_g_wait_sample(ctx, sync - 36000) != 0 {
            return Err(());
        }
        let cal_now = pl_g_port_now(ctx);
        if (*p).err != 0 {
            return Err(());
        }
        if pl_g_svc_cal_fresh(ctx, cal_now, i64::from(FS / 4)) == 0 {
            return fail(p, c"calibration_expired");
        }
        if pl_g_tx_settle(p) != 0 {
            return Err(());
        }
        let (mut rd, mut td) = (
            e::sle_link_direction_t::default(),
            e::sle_link_direction_t::default(),
        );
        e::sle_link_direction(l, 0, &mut rd);
        e::sle_link_direction(l, 1, &mut td);
        if !n.is_null() {
            (*n).prepare_ns = mono();
        }
        if pl_g_svc_tune(ctx, 1, tx.ev.mhz) != 0
            || pl_g_ensure_rx(
                p,
                tx.ev.mhz,
                i32::from(tx.ev.white_seed),
                1,
                rd.lid,
                rd.crc_init,
            ) != 0
        {
            return Err(());
        }
        let comp = PRE
            - crate::pl_connection_rate::wave_sync((*p).r.connection_bw, (*p).r.connection_format)
            - (*p).cal.offset;
        let ifs = ns(cfg.schedule.intra_gap_ns, FS);
        let slot = ns(cfg.schedule.slot_ns, FS);
        let (mut offset, mut tail) = (0, 0);
        if e::sle_reply_frame_budget_backend(
            &cfg.profile,
            cfg.backend,
            if first {
                wire(tx)
            } else {
                u32::from(rd.pdu_max)
            },
            if first { i32::from(tx.empty) } else { 0 },
            if first {
                u32::from(rd.pdu_max)
            } else {
                wire(tx)
            },
            if first { 0 } else { i32::from(tx.empty) },
            &mut offset,
            &mut tail,
        ) != 0
        {
            return Err(());
        }
        let grant = (i64::from(td.max_time_offset) + i64::from(rd.max_time_offset) + 2) * 500;
        let (mut lo, mut hi) = (sync + peer_offset - HALF, sync + peer_offset + HALF);
        let gate = sync
            - crate::pl_connection_rate::wave_sync((*p).r.connection_bw, (*p).r.connection_format)
            - (*p).cal.offset;
        // WS63 can place its sync at the next scheduling-slot boundary. This
        // changes only the center of the G receiver window; its width and
        // negotiated end, our TX gate, and the PL reply IFS stay unchanged.
        let peer_sync = if first {
            let nominal = ns(offset, FS);
            let delay = if opt.peer_slot_reply != 0 {
                ((nominal + slot - 1) / slot) * slot
            } else {
                nominal
            };
            sync + delay
        } else {
            sync
        };
        let expected = peer_sync + peer_offset;
        if !n.is_null() {
            (*n).peer_sync = peer_sync;
        }
        let peer_tail = ns(
            sle_controller::admission::connection_air_ns(
                u32::from(rd.pdu_max),
                false,
                (*p).r.connection_bw,
                (*p).r.connection_format,
                (*p).r.ft2_pilot4 != 0,
            ) - e::SLE_PREAMBLE_NS as i64
                + 2000,
            FS,
        );
        if first {
            lo = expected - HALF;
            hi = (expected + HALF).min(sync - PRE + grant - peer_tail);
        } else {
            hi = hi.min(sync + grant - ns(tail, FS));
        }
        if hi <= lo || i32::try_from(comp).is_err() {
            return Err(());
        }
        let deadline = if first { gate } else { lo };
        let prepare_ns = mono();
        let prepare_now = pl_g_port_now(ctx);
        if !n.is_null() {
            (*n).gate = if first { gate } else { -1 };
        }
        if (*p).err != 0 {
            return Err(());
        }
        if prepare_now + i64::from(pl::SLE_PL_IO_EVENT_GUARD) > deadline {
            late(p, n, out);
            if !n.is_null() {
                (*n).outcome = c"prepare_late".as_ptr();
                (*n).done_ns = mono();
            }
            return Ok(false);
        }
        let mut er;
        {
            let end = sync - PRE + grant;
            let origin = gate.min(lo - PRE);
            if a::pl_g_retained_cal_guard(p, prepare_now, origin, end) == 0 {
                return fail(p, c"calibration_interval_expired");
            }
            let ev = pl::slio_event {
                slot_origin_sample: (origin as u64).to_le(),
                tx_target_sample: (if first { gate } else { origin } as u64).to_le(),
                rx_open_sample: (lo as u64).to_le(),
                // RTL converts this inclusive last sample to an exclusive bound.
                rx_close_sample: (hi as u64).to_le(),
                event_end_sample: (end as u64).to_le(),
                submit_by_sample: ((deadline - i64::from(pl::SLE_PL_IO_EVENT_GUARD)) as u64)
                    .to_le(),
                radio_ready_by_sample: ((deadline - i64::from(pl::SLE_PL_IO_EVENT_GUARD)) as u64)
                    .to_le(),
                expected_rx_sample: (expected as u64).to_le(),
                frequency_hz: (tx.ev.mhz as u64 * 1_000_000).to_le(),
                rx_seed: u16::from(tx.ev.white_seed).to_le(),
                tx_seed: u16::from(tx.ev.white_seed).to_le(),
                time_valid: 11u32.to_le(),
                schedule_gen: tx.config_generation.to_le(),
                action: (if first {
                    pl::SLIO_TX_FIRST_RX
                } else {
                    pl::SLIO_RX_THEN_REPLY
                } as u16)
                    .to_le(),
                rx_limit: 1u16.to_le(),
                radio_mode: 1u16.to_le(),
                guard_samples: pl::SLE_PL_IO_EVENT_GUARD.to_le(),
                ..Default::default()
            };
            let m = pl::slio_event_metadata {
                info: info(tx) | (u32::from(tx.len) << 9),
                pre: if first { 0 } else { PRE as u32 },
                comp: if first { 0 } else { comp as i32 },
                flags: pl::SLIO_PS_RADIO_READY | pl::SLIO_PS_CAL_VALID | pl::SLIO_PS_RX_ARMED,
                calibration_gen: 1,
                epoch_base: (*p).r.base,
                calibration_start: (*p).cal.last_sample as u64,
                calibration_end: ((*p).cal.last_sample + i64::from(FS / 4)) as u64,
                ..Default::default()
            };
            (*p).r.io_backend.ifs_samples = ifs as u32;
            (*p).r.io_backend.slot_samples = slot as u32;
            er = sle_radio_pl_io_event_submit(
                radio,
                &ev,
                &m,
                td.lid,
                td.crc_init & 0xffffff,
                u32::from(tx.ev.white_seed),
                m.info,
                tx.data,
                tx.len as usize,
            );
            if !n.is_null() {
                (*n).submit_slack = (*p).r.submit_slack;
            }
            if er == -(pl::ENOBUFS as i32) {
                out.kind = e::sle_rx_kind_t_SLE_RX_NONE;
                return Ok(false);
            }
            if er == -(pl::ETIME as i32) {
                late(p, n, out);
                return Ok(false);
            }
        }
        if er != 0 {
            pl_g_fail(p, c"pl_event_load_arm".as_ptr(), er);
            return Err(());
        }
        (*p).rx_min = if first { sync - HALF } else { lo };
        let mut seen = [e::sle_found_frame_t::default(); 4];
        {
            if (*p).r.io_backend.event_pending == 0 || (*p).r.io_backend.event_id == 0 {
                pl_g_fail(p, c"pl_event_not_owned".as_ptr(), -(pl::EPROTO as i32));
                return Err(());
            }
            o.end = (*p).r.event_end as i64 + 1200;
        }
        if opt.compact_records != 0 && pl_g_wait_sample(ctx, lo - 4000) != 0 {
            o.exit = c"not_live";
            return Err(());
        }
        let mut wake_ns = sample_deadline_ns(prepare_ns, prepare_now, o.end + 1);
        loop {
            if pl_g_svc_live(ctx) == 0 {
                o.exit = c"not_live";
                return Err(());
            }
            let mut f = e::sle_radio_rx::default();
            let got = pl_g_svc_read(ctx, 0, &mut f, 0);
            if got < 0 {
                o.exit = c"read_error";
                return Err(());
            }
            if got != 0 {
                if o.count == 4 {
                    o.exit = c"count_limit";
                    return fail(p, c"pl_event_rx_overflow");
                }
                seen[o.count] = f.f;
                o.count += 1;
            }
            if !first {
                er = sle_radio_pl_io_reply_status(radio, &mut o.st);
                o.status_valid = i32::from(er == 0);
                o.status_error = er;
                if er != 0 {
                    o.exit = c"status_error";
                    pl_g_fail(p, c"pl_reply_status".as_ptr(), er);
                    return Err(());
                }
                if o.st.terminal != 0
                    && got == 0
                    && (*p).r.io_backend.event_pending == 0
                    && (*p).r.retained.queued == 0
                {
                    o.exit = c"terminal_empty";
                    break;
                }
            }
            if got == 0 {
                let start_ns = mono();
                if start_ns >= wake_ns {
                    o.now = pl_g_port_now(ctx);
                    o.now_valid = 1;
                    if (*p).err != 0 {
                        o.exit = c"now_error";
                        return Err(());
                    }
                    if o.now > o.end {
                        if (*p).r.io_backend.event_pending != 0 {
                            // FETCH synchronously checks the CQ even if the IRQ
                            // worker has not published POLLIN at the deadline.
                            let rc = retained_collect_at_deadline(radio);
                            if rc != 0 {
                                o.exit = c"deadline_collect_error";
                                pl_g_fail(p, c"pl_event_deadline_collect".as_ptr(), rc);
                                return Err(());
                            }
                            if (*p).r.io_backend.event_pending != 0 {
                                o.exit = c"not_terminal";
                                return fail(p, c"pl_event_not_terminal");
                            }
                            // Re-read the terminal and any frames just queued.
                            continue;
                        }
                        if (*p).r.retained.queued != 0 {
                            continue;
                        }
                        o.exit = c"deadline";
                        break;
                    }
                    wake_ns = sample_deadline_ns(start_ns, o.now, o.end + 1);
                }
                if pl_g_wait_poll(p, wake_ns, 1) < 0 {
                    o.exit = c"poll_error";
                    return Err(());
                }
            }
        }
        let st = &o.st;
        if first {
            if pl_g_poll_tx(p) != 0
                || (*p).r.tx_state != pl::SLE_PL_IO_TX_DONE as i32
                || (*p).r.tx_actual != gate
            {
                return fail(p, c"pl_first_terminal");
            }
            out.played = 1;
            if !n.is_null() {
                (*n).played = 1;
                (*n).first_dac = (*p).r.tx_actual;
            }
            for f in &seen[..o.count] {
                let v = &f.frame;
                let stamp = f.sample_index as i64;
                if f.lmac_valid == 0 && sle_radio_pl_io_retained_self(radio, cal, stamp) != 0 {
                    if !self_ok(v, tx, 0) {
                        (*p).r.retained.unexpected_self += 1;
                        continue;
                    }
                    if pl_g_cal_refresh(
                        p,
                        gate + crate::pl_connection_rate::wave_sync(
                            (*p).r.connection_bw,
                            (*p).r.connection_format,
                        ),
                        stamp,
                    ) != 0
                    {
                        return Err(());
                    }
                    continue;
                }
                if stamp < lo || stamp > hi || !frame_ok(v, tx.ev.white_seed) {
                    (*p).r.retained.filtered += 1;
                    continue;
                }
                if out.kind != 0 || v.payload_len > rd.pdu_max {
                    return fail(p, c"pl_peer_multiple_or_length");
                }
                copy_peer(out, f);
                out.anchor_ns = samples(stamp, FS);
                out.kind = if v.conn_empty != 0 || (v.has_crc24 != 0 && v.crc24_ok != 0) {
                    e::sle_rx_kind_t_SLE_RX_OK
                } else {
                    e::sle_rx_kind_t_SLE_RX_BODYFAIL
                };
            }
            if out.kind != 0 {
                let stamp = ns(out.anchor_ns, FS);
                pl_g_peer_observe(p, peer_sync, stamp);
                if !n.is_null() {
                    (*n).peer_rx_tag = stamp;
                    (*n).anchor = stamp;
                    (*n).reply_offset = stamp - expected;
                }
            }
            o.have_peer = i32::from(out.kind != e::sle_rx_kind_t_SLE_RX_NONE);
            return Ok(true);
        }
        let mismatch = st.result == pl::SLE_PL_IO_REPLY_SILENT + 3;
        let class = sle_io_event_classify((&raw const (*p).r.io_backend.terminal).cast());
        if !n.is_null() {
            (*n).event_class = class;
        }
        if class == pl::sle_io_event_class_SLE_IO_EVENT_PREPARE_LATE {
            (*p).prepare_late += 1;
            out.prepare_late = 1;
        }
        let expired = st.result == pl::SLE_PL_IO_REPLY_SILENT + 4;
        out.played = i32::from(st.result == pl::SLE_PL_IO_REPLY_PLAYED);
        out.flipped = st.flipped;
        if st.terminal == 0 || (out.played == 0 && !mismatch && !expired) {
            return fail(p, c"pl_reply_unknown_or_late");
        }
        trace!(p,c"pl_reply_terminal",c",\"k\":%lld,\"result\":%u,\"job\":%llu,\"epoch\":%llu,\"anchor\":%lld,\"first_dac\":%lld,\"flipped\":%d,\"peer_info\":%u,\"body_anchor\":%lld",tx.k,st.result,(*p).r.rp_job,(*p).r.epoch,st.anchor,st.first,st.flipped,st.peer_info,st.body_anchor);
        if !n.is_null() {
            (*n).anchor = st.anchor;
            (*n).first_dac = st.first;
            (*n).played = out.played as u32;
            (*n).tx_nesn = (i32::from(tx.nesn) ^ st.flipped) as u32;
        }
        if mismatch || expired {
            (*p).r.retained.filtered += o.count as u64;
            if !n.is_null() {
                if mismatch {
                    (*n).event_class = pl::sle_io_event_class_SLE_IO_EVENT_MISMATCH;
                } else {
                    (*n).outcome = c"no_peer".as_ptr();
                }
            }
            return Ok(false);
        }
        for f in &seen[..o.count] {
            if f.lmac_valid == 0 {
                continue;
            }
            let stamp = f.sample_index as i64;
            let previous = o.have_peer;
            o.have_peer += 1;
            if previous != 0 || stamp < lo || stamp > hi || f.frame.payload_len > rd.pdu_max {
                return fail(p, c"lmac_peer_identity");
            }
            copy_peer(out, f);
            out.lmac_valid = 1;
            out.kind = if f.frame.conn_empty != 0 || f.frame.crc24_ok != 0 {
                e::sle_rx_kind_t_SLE_RX_OK
            } else {
                e::sle_rx_kind_t_SLE_RX_BODYFAIL
            };
            out.anchor_ns = samples(stamp, FS);
            out.start_ns = samples(st.first, FS);
            pl_g_peer_observe(p, peer_sync, stamp);
            if !n.is_null() {
                (*n).peer_rx_tag = stamp;
                (*n).anchor = stamp;
            }
        }
        if o.have_peer == 0 {
            return fail(p, c"lmac_reply_without_commit");
        }
        let mut actual = *tx;
        actual.nesn = (out.lmac_bits >> 1) & 1;
        actual.flow = 0;
        if out.lmac_acked != 0 {
            if !n.is_null() {
                (*n).reverse_valid = 0;
            }
            actual.empty = 1;
            actual.len = 0;
            actual.mic_bytes = 0;
            actual.data = ptr::null();
            actual.sn = 0;
            actual.ptype = e::SLE_PTYPE_DATA as u8;
        }
        for f in &seen[..o.count] {
            if f.lmac_valid != 0 {
                continue;
            }
            if sle_radio_pl_io_retained_self(radio, cal, f.sample_index as i64) != 0
                && self_ok(&f.frame, &actual, 0)
            {
                if pl_g_cal_refresh(
                    p,
                    st.first
                        + crate::pl_connection_rate::wave_sync(
                            (*p).r.connection_bw,
                            (*p).r.connection_format,
                        ),
                    f.sample_index as i64,
                ) != 0
                {
                    return Err(());
                }
            } else {
                (*p).r.retained.unexpected_self += 1;
            }
        }
        if !n.is_null() {
            (*n).tx_empty = u32::from(actual.empty);
            (*n).retx = if actual.empty != 0 { 0 } else { tx.retx as u32 };
            (*n).tx_sn = u32::from(actual.sn);
            (*n).tx_nesn = u32::from(actual.nesn);
        }
        Ok(true)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_g_svc_pl_event(
    ctx: *mut core::ffi::c_void,
    l: *const e::sle_link_t,
    tx: *const e::sle_link_tx_t,
    out: *mut e::sle_ll_g_event_result,
) -> i32 {
    unsafe {
        let p = ctx.cast::<a::pl_g_app>();
        let mut o = Observation::default();
        let outcome = execute(p, l, &*tx, &mut *out, &mut o);
        let n = o.n;
        if outcome == Ok(true) && !n.is_null() {
            (*n).reply_kind = (*out).kind as i32;
            (*n).peer = u32::from((*out).kind == e::sle_rx_kind_t_SLE_RX_OK);
            (*n).rx_sn = u32::from((*out).peer.conn_sn);
            (*n).rx_nesn = u32::from((*out).peer.conn_nesn);
            (*n).rx_empty = u32::from((*out).peer.conn_empty);
        }
        if outcome.is_err() {
            if !n.is_null() {
                (*n).outcome = if (*p).g.reason.is_null() {
                    c"failed".as_ptr()
                } else {
                    (*p).g.reason
                };
                (*n).done_ns = mono();
            }
            if (*p).g.reason.is_null() {
                (*p).g.reason = c"pl_event_failed".as_ptr();
            }
        }
        if !n.is_null() {
            let t = &mut (*n).rx;
            t.status.terminal = o.st.terminal;
            t.status.flipped = o.st.flipped;
            t.status.phase = o.st.phase;
            t.status.result = o.st.result;
            t.status.exec = o.st.exec;
            t.status.peer_info = o.st.peer_info;
            t.status.anchor = o.st.anchor;
            t.status.body_anchor = o.st.body_anchor;
            t.status_valid = o.status_valid;
            t.status_error = o.status_error;
            t.epoch = (*p).r.epoch;
            t.base = (*p).r.base;
            t.job = (*p).r.rp_job;
            t.count = o.count as i32;
            t.have_peer = o.have_peer;
            t.kind = (*out).kind as i32;
            t.now = o.now;
            t.now_valid = o.now_valid;
            t.end = o.end;
            t.exit = o.exit.as_ptr();
        }
        if outcome.is_ok() { 0 } else { -1 }
    }
}
