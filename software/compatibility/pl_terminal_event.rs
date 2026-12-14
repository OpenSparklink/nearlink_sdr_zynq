// SPDX-License-Identifier: AGPL-3.0-only

//! PL T first-sender event authorization, terminal receipts and peer evidence.
use crate::{
    clock::{sle_ns_to_samples as ns, sle_samples_to_ns as samples},
    iio::sle_iio_now_ns,
    pl_event::{sle_radio_pl_io_event_submit, sle_radio_pl_io_stop},
    pl_retained::sle_radio_pl_io_retained_self,
    pl_terminal_radio::*,
    pl_transport_event::sle_io_event_classify,
    pl_tx::a2_wave_ticks,
    pl_wait::sample_deadline_ns,
};
use core::slice;
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_terminal_abi as a};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_t_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
const FS: u32 = e::RADIO_FS;
const HALF: i64 = a::PEER_WINDOW_US as i64 * 4;
const DRAIN: i64 = a::RX_DRAIN_US as i64 * 4;
const PREPARE: u32 = pl::sle_io_event_class_SLE_IO_EVENT_PREPARE_LATE;
const NO_REPLY: u32 = pl::sle_io_event_class_SLE_IO_EVENT_NO_REPLY;
const MISMATCH: u32 = pl::sle_io_event_class_SLE_IO_EVENT_MISMATCH;
fn us(n: i64) -> i64 {
    n * 4
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_peer_observe(p: *mut a::pl_t_app, nominal: i64, anchor: i64) {
    unsafe {
        let c = &raw mut (*p).peer_clock;
        let applied = (*c).offset;
        let limited = (*c).slew_limited;
        if e::sle_peer_clock_observe(
            c.cast(),
            nominal,
            anchor,
            HALF,
            (*p).peer_bound,
            8,
            (*p).peer_tracking,
        ) != 0
        {
            return;
        }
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
pub unsafe extern "C" fn pl_t_peer_summary(p: *mut a::pl_t_app) {
    unsafe {
        let c = &(*p).peer_clock;
        trace!(p,c"peer_tracking_summary",c",\"enabled\":%d,\"received\":%llu,\"final_offset\":%lld,\"error_min\":%lld,\"error_max\":%lld,\"fit_valid\":%d,\"drift_ppm\":%.9f,\"slew_limited\":%llu,\"half_window\":%lld,\"offset_bound\":%lld,\"slew\":8",
        (*p).peer_tracking,c.received,c.offset,if c.received!=0{c.error_min}else{i64::MIN},if c.received!=0{c.error_max}else{i64::MIN},i32::from(c.sxx>0.0),e::sle_peer_clock_ppm((c as *const a::sle_peer_clock_t).cast()),c.slew_limited,HALF,(*p).peer_bound);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_cal_refresh(p: *mut a::pl_t_app, tx: i64, rx: i64) -> i32 {
    unsafe {
        let error = rx - tx - (*p).cal.offset;
        if (*p).cal_refreshes == 0 && (*p).cal_drifts == 0 {
            (*p).cal_self_min = error;
            (*p).cal_self_max = error;
        }
        (*p).cal_self_min = (*p).cal_self_min.min(error);
        (*p).cal_self_max = (*p).cal_self_max.max(error);
        if crate::pl_connection_rate::calibrate(
            &mut *(*p).r.cast(),
            &mut *(&raw mut (*p).cal).cast(),
            tx,
            rx,
        ) != e::radio_result_RADIO_OK as i32
        {
            (*p).cal_drifts += 1;
            (*p).reason = c"calibration_drift".as_ptr();
            return -1;
        }
        (*p).cal_refreshes += 1;
        (*p).cal_refresh_last = rx;
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_a2_info(tx: *const e::sle_link_tx_t) -> u32 {
    unsafe {
        u32::from((*tx).ptype & 3)
            | if (*tx).empty != 0 { 4 } else { 0 }
            | if (*tx).sn != 0 { 8 } else { 0 }
            | if (*tx).nesn != 0 { 16 } else { 0 }
            | if (*tx).flow != 0 { 32 } else { 0 }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_event_payload(out: *mut u8, identity: u32) {
    unsafe {
        let p = &mut *out.cast::<[u8; 19]>();
        p[..6].copy_from_slice(&[0x88, 0, b'A', b'4', b'N', 1]);
        p[6..10].copy_from_slice(&identity.to_le_bytes());
        for (i, b) in p.iter_mut().enumerate().skip(10) {
            *b = identity.wrapping_add(i as u32) as u8;
        }
    }
}
unsafe fn skip(
    p: *mut a::pl_t_app,
    l: *mut e::sle_link_t,
    tx: *const e::sle_link_tx_t,
    out: *mut e::sle_link_rx_out_t,
    class: u32,
    loaded: bool,
) -> i32 {
    unsafe {
        if loaded {
            let err = sle_radio_pl_io_stop((*p).r.cast());
            if err != 0 {
                pl_t_fail(p, c"first_cancel_stop".as_ptr(), err);
                return -1;
            }
        }
        (*p).events += 1;
        (*p).skipped += 1;
        match class {
            PREPARE => (*p).prepare_late += 1,
            MISMATCH => (*p).mismatch += 1,
            _ => (*p).no_reply += 1,
        }
        let n = (*p).active;
        if !n.is_null() {
            (*n).event_class = class;
            (*n).complete = 1;
            (*n).outcome = match class {
                MISMATCH => c"mismatch",
                NO_REPLY => c"no_reply",
                _ => c"prepare_late",
            }
            .as_ptr();
            (*n).done_ns = sle_iio_now_ns();
        }
        e::sle_link_event_cancel(l);
        let none = e::sle_link_rx_t {
            kind: e::sle_rx_kind_t_SLE_RX_NONE,
            ..Default::default()
        };
        e::sle_link_on_rx(l, &none, out);
        trace!(p, c"first_deadline_skip", c",\"k\":%lld", (*tx).k);
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_first_event(
    p: *mut a::pl_t_app,
    l: *mut e::sle_link_t,
    tx: *mut e::sle_link_tx_t,
    peer: *mut e::sle_frame_t,
    out: *mut e::sle_link_rx_out_t,
) -> i32 {
    unsafe {
        let opt = (&raw const a::pl_t_options_value).read();
        let n = (*p).active;
        let sync = ns((*tx).ev.t_ns, FS);
        let radio = (*p).r.cast();
        let wave_sync = crate::pl_connection_rate::wave_sync(
            (*(*p).r).connection_bw,
            (*(*p).r).connection_format,
        );
        if opt.event0_19b != 0 || opt.events != 0 {
            a::pl_t_counter_poll(
                p,
                if opt.events != 0 {
                    2 + 2 * (*tx).k as u32
                } else {
                    2
                },
                sync - wave_sync - (*p).cal.offset,
            );
        }
        let (mut td, mut rd) = (
            e::sle_link_direction_t::default(),
            e::sle_link_direction_t::default(),
        );
        e::sle_link_direction(l, 1, &mut td);
        e::sle_link_direction(l, 0, &mut rd);
        if e::sle_link_first_tx_prepare(l, tx) != 0 {
            (*p).reason = c"first_prepare_state".as_ptr();
            return -1;
        }
        if !n.is_null() {
            (*n).tx_sn = u32::from((*tx).sn);
            (*n).tx_nesn = u32::from((*tx).nesn);
            (*n).tx_empty = u32::from((*tx).empty);
            (*n).len = u32::from((*tx).len);
            (*n).retx = (*tx).retx as u32;
            let mut before = e::sle_link_metrics::default();
            e::sle_link_get_metrics(l, &mut before);
            (*n).dup_before = before.n_dup;
            if (*tx).len == 19 && (*tx).empty == 0 {
                let payload = slice::from_raw_parts((*tx).data, 19);
                (*n).payload.copy_from_slice(payload);
                (*n).identity =
                    u32::from_le_bytes([payload[6], payload[7], payload[8], payload[9]]);
                let mut wanted = [0; 19];
                pl_t_event_payload(wanted.as_mut_ptr(), (*n).identity);
                (*n).payload_valid = i32::from(wanted == payload);
            }
            if (*n).payload_valid == 0 {
                (*p).reason = c"events_payload_invalid".as_ptr();
                return -1;
            }
        }
        let secure = opt.secure_terminal != 0
            && (opt.dual_peer != 0 || opt.connection_format == 1 || opt.fixed_16m != 0);
        if secure && e::terminal_runtime_tx((&raw mut (*p).pairing).cast(), tx) != 0 {
            (*p).reason = c"pair_tx".as_ptr();
            return -1;
        }
        let (mut offset, mut tail) = (0, 0);
        let mut cfg = e::sle_link_configuration::default();
        e::sle_link_get_configuration(l, &mut cfg);
        let er = e::sle_reply_frame_budget_backend(
            &cfg.profile,
            cfg.backend,
            u32::from((*tx).len) + u32::from((*tx).mic_bytes),
            i32::from((*tx).empty),
            u32::from(rd.pdu_max),
            0,
            &mut offset,
            &mut tail,
        );
        if er != 0 {
            (*p).reason = e::sle_reply_admission_name(er);
            return -1;
        }
        let gate = sync - wave_sync - (*p).cal.offset;
        if !n.is_null() {
            (*n).gate = gate;
        }
        let rx_sync = sync + ns(offset, FS);
        if !n.is_null() {
            (*n).peer_sync = rx_sync;
        }
        let grant_end = sync - ns(e::SLE_PREAMBLE_NS as i64, FS)
            + us((i64::from(td.max_time_offset) + i64::from(rd.max_time_offset) + 2) * 125);
        let peer_tail = ns(
            sle_controller::admission::connection_air_ns(
                u32::from(rd.pdu_max),
                false,
                (*(*p).r).connection_bw,
                (*(*p).r).connection_format,
                (*(*p).r).ft2_pilot4 != 0,
            ) - e::SLE_PREAMBLE_NS as i64
                + 2000,
            FS,
        );
        let hi = (rx_sync + HALF).min(grant_end - peer_tail);
        out.write(e::sle_link_rx_out_t::default());
        if pl_t_live(p) == 0 {
            return -1;
        }
        let prepare_ns = sle_iio_now_ns();
        let prepare_now = pl_t_now(p);
        if pl_t_live(p) == 0 {
            return -1;
        }
        let guard = i64::from(pl::SLE_PL_IO_EVENT_GUARD);
        if prepare_now + guard > gate {
            return skip(p, l, tx, out, PREPARE, false);
        }
        {
            if e::sle_link_tx_authorize(
                l,
                tx,
                samples(prepare_now, FS),
                (*tx).ev.t_ns - e::SLE_PREAMBLE_NS as i64,
                (*tx).ev.t_ns - e::SLE_PREAMBLE_NS as i64 + tail,
            ) != 0
            {
                (*p).reason = c"first_authorization".as_ptr();
                return -1;
            }
            if a::pl_t_retained_cal_guard(p, prepare_now, gate, grant_end) == 0 {
                (*p).reason = c"calibration_interval_expired".as_ptr();
                return -1;
            }
            let event = pl::slio_event {
                slot_origin_sample: (gate as u64).to_le(),
                tx_target_sample: (gate as u64).to_le(),
                rx_open_sample: ((rx_sync - HALF) as u64).to_le(),
                rx_close_sample: ((hi + 1) as u64).to_le(),
                event_end_sample: (grant_end as u64).to_le(),
                submit_by_sample: ((gate - i64::from(pl::SLE_PL_IO_EVENT_GUARD)) as u64).to_le(),
                radio_ready_by_sample: ((gate - i64::from(pl::SLE_PL_IO_EVENT_GUARD)) as u64)
                    .to_le(),
                expected_rx_sample: (rx_sync as u64).to_le(),
                frequency_hz: ((*tx).ev.mhz as u64 * 1_000_000).to_le(),
                rx_seed: u16::from((*tx).ev.white_seed).to_le(),
                tx_seed: u16::from((*tx).ev.white_seed).to_le(),
                time_valid: 11u32.to_le(),
                schedule_gen: (*tx).config_generation.to_le(),
                action: (pl::SLIO_TX_FIRST_RX as u16).to_le(),
                rx_limit: 1u16.to_le(),
                radio_mode: 1u16.to_le(),
                guard_samples: pl::SLE_PL_IO_EVENT_GUARD.to_le(),
                ..Default::default()
            };
            let meta = pl::slio_event_metadata {
                info: pl_t_a2_info(tx) | (u32::from((*tx).len) << 9),
                flags: pl::SLIO_PS_RADIO_READY | pl::SLIO_PS_CAL_VALID | pl::SLIO_PS_RX_ARMED,
                calibration_gen: 1,
                epoch_base: (*(*p).r).base,
                calibration_start: (*p).cal.last_sample as u64,
                calibration_end: ((*p).cal.last_sample + i64::from(a::CAL_TTL)) as u64,
                ..Default::default()
            };
            let er = sle_radio_pl_io_event_submit(
                radio,
                &event,
                &meta,
                td.lid,
                td.crc_init & 0xffffff,
                u32::from((*tx).ev.white_seed),
                meta.info,
                (*tx).data,
                (*tx).len as usize,
            );
            if !n.is_null() {
                (*n).submit_slack = (*(*p).r).submit_slack;
                (*n).tx.job = if er == 0 || (*(*p).r).io_backend.event_pending != 0 {
                    (*(*p).r).io_backend.event_id
                } else {
                    0
                };
                (*n).tx.first = gate;
                (*n).tx.submit_result = er;
                (*n).tx.terminal = if er != 0 { c"submit_error" } else { c"pending" }.as_ptr();
            }
            if er == -(pl::ENOBUFS as i32) {
                return skip(p, l, tx, out, NO_REPLY, false);
            }
            if er == -(pl::ETIME as i32) {
                return skip(p, l, tx, out, PREPARE, false);
            }
            if er != 0 {
                pl_t_fail(p, c"first_event_submit".as_ptr(), er);
                return -1;
            }
        }
        (*p).rx_min = sync - HALF;
        let (mut got_peer, mut got_self) = (false, false);
        let mut evidence = e::sle_found_frame_t::default();
        let mut peer_rx_tag = -1;
        if opt.compact_records != 0 && pl_t_wait_sample(p, sync - us(1000)) != 0 {
            return -1;
        }
        let limit = grant_end + DRAIN + 1;
        let mut wake_ns = sample_deadline_ns(prepare_ns, prepare_now, limit);
        while pl_t_live(p) != 0 {
            let mut f = e::sle_found_frame_t::default();
            let got = pl_t_read_frame(p, (&raw mut f).cast());
            if got < 0 {
                return -1;
            }
            if got != 0 {
                let stamp = f.sample_index as i64;
                let is_self = f.lmac_valid == 0
                    && sle_radio_pl_io_retained_self(radio, (&raw const (*p).cal).cast(), stamp)
                        != 0;
                if is_self {
                    if f.frame.payload_len != (*tx).len
                        || f.frame.conn_pkt_type != (*tx).ptype
                        || f.frame.conn_sn != (*tx).sn
                        || f.frame.conn_nesn != (*tx).nesn
                        || ((*tx).len != 0
                            && f.frame.payload[..(*tx).len as usize]
                                != *slice::from_raw_parts((*tx).data, (*tx).len as usize))
                    {
                        (*(*p).r).retained.unexpected_self += 1;
                        continue;
                    }
                    if pl_t_cal_refresh(p, gate + wave_sync, stamp) != 0 {
                        return -1;
                    }
                    got_self = true;
                } else if !got_peer && stamp >= rx_sync - HALF && stamp <= hi {
                    if f.frame.payload_len > rd.pdu_max {
                        (*p).reason = c"peer_pdu_limit".as_ptr();
                        return -1;
                    }
                    peer.write(f.frame);
                    evidence = f;
                    got_peer = true;
                    peer_rx_tag = stamp;
                    if (*p).valid == 0 {
                        (*p).first_peer_ns = samples(stamp, FS);
                    }
                    (*p).valid += 1;
                    (*p).last_peer_ns = samples(stamp, FS);
                } else {
                    (*(*p).r).retained.filtered += 1;
                }
            } else {
                match pl_t_wait_rx(p, limit, &mut wake_ns) {
                    Err(()) => return -1,
                    Ok(false) => break,
                    Ok(true) => {}
                }
            }
        }
        if pl_t_live(p) == 0 || pl_t_poll_tx(p) != 0 {
            return -1;
        }
        if !n.is_null() {
            (*n).tx.actual = (*(*p).r).tx_actual;
            (*n).tx.code = (*(*p).r).tx_code as i32;
            (*n).tx.terminal = if (*(*p).r).tx_state == pl::SLE_PL_IO_TX_DONE as i32 {
                c"done"
            } else if (*(*p).r).tx_state == pl::SLE_PL_IO_TX_LATE as i32 {
                c"late"
            } else {
                c"pending"
            }
            .as_ptr();
        }
        if (*(*p).r).io_backend.event_pending == 0 {
            let result = &raw const (*(*p).r).io_backend.terminal;
            let class = sle_io_event_classify(result.cast());
            if (*result).status == pl::SLIO_FAILED && (*result).reason == pl::SLIO_REASON_NO_CREDIT
            {
                return skip(p, l, tx, out, NO_REPLY, false);
            }
            if matches!(class, NO_REPLY | MISMATCH | PREPARE) {
                return skip(p, l, tx, out, class, false);
            }
        }
        if (*(*p).r).tx_state != pl::SLE_PL_IO_TX_DONE as i32 || (*(*p).r).tx_actual != gate {
            (*p).reason = c"first_unknown_or_mismatched_terminal".as_ptr();
            return -1;
        }
        if opt.event0_19b != 0 || opt.events != 0 {
            a::pl_t_counter_poll(
                p,
                if opt.events != 0 {
                    3 + 2 * (*tx).k as u32
                } else {
                    3
                },
                grant_end + DRAIN,
            );
        }
        if secure && e::terminal_runtime_submitted((&raw mut (*p).pairing).cast(), tx) != 0 {
            (*p).reason = c"pair_submitted".as_ptr();
            return -1;
        }
        if e::sle_link_tx_complete(l, tx) != 0 {
            (*p).reason = c"first_completion_identity".as_ptr();
            return -1;
        }
        if got_peer {
            pl_t_peer_observe(p, rx_sync, peer_rx_tag);
        }
        (*p).events += 1;
        (*p).played += 1;
        if got_self {
            (*p).self_witness += 1;
        } else {
            (*p).self_missing += 1;
        }
        let mut rx = e::sle_link_rx_t {
            kind: e::sle_rx_kind_t_SLE_RX_NONE,
            ..Default::default()
        };
        if got_peer {
            rx = e::sle_link_rx_t {
                kind: if (*peer).conn_empty != 0 || (*peer).crc24_ok != 0 {
                    e::sle_rx_kind_t_SLE_RX_OK
                } else {
                    e::sle_rx_kind_t_SLE_RX_BODYFAIL
                },
                lmac_valid: evidence.lmac_valid,
                lmac_bits: evidence.lmac_bits,
                lmac_acked: evidence.lmac_acked,
                empty: (*peer).conn_empty,
                sn: (*peer).conn_sn,
                nesn: (*peer).conn_nesn,
                flow: (*peer).conn_flow,
                ptype: (*peer).conn_pkt_type,
                data: (&raw const (*peer).payload).cast(),
                len: (*peer).payload_len,
            };
        }
        if secure && got_peer {
            if crate::pl_terminal_connection::receive_peer(p, l, (*tx).k, &rx, &evidence, &mut *out)
                != 0
            {
                return -1;
            }
        } else {
            e::sle_link_on_rx(l, &rx, out);
        }
        if opt.events != 0 && (*out).deliver != 0 {
            if (*out).ptype != e::SLE_PTYPE_DATA as u8
                || (*out).len != 1
                || (*out).data.read() != ((*p).n_delivered as u8 ^ 0xa5)
            {
                (*p).reason = c"lmac_reverse_identity_or_bytes".as_ptr();
                return -1;
            }
            if !n.is_null() {
                (*n).delivered = 1;
                (*n).reverse_valid = 1;
                (*n).reverse_id = (*p).n_delivered;
                (*n).reverse_byte = u32::from((*out).data.read());
            }
            (*p).n_delivered += 1;
        }
        if got_peer {
            e::sle_link_note_peer_time(l, (*p).last_peer_ns);
        }
        let mut metrics = e::sle_link_metrics::default();
        e::sle_link_get_metrics(l, &mut metrics);
        if !n.is_null() {
            (*p).duplicate += metrics.n_dup - (*n).dup_before;
        }
        if !got_peer {
            (*p).no_reply += 1;
        }
        if !n.is_null() {
            (*n).first_dac = (*(*p).r).tx_actual;
            (*n).peer_rx_tag = peer_rx_tag;
            (*n).played = 1;
            (*n).peer = u32::from(got_peer);
            (*n).rx_sn = u32::from(rx.sn);
            (*n).rx_nesn = u32::from(rx.nesn);
            (*n).rx_empty = u32::from(rx.empty);
            (*n).acked = u32::from((*out).acked);
            (*n).duplicates = metrics.n_dup - (*n).dup_before;
            (*n).complete = 1;
            (*n).done_ns = sle_iio_now_ns();
            (*n).outcome = if (*out).acked != 0 {
                c"acked"
            } else if got_peer {
                c"unacked"
            } else {
                c"no_peer"
            }
            .as_ptr();
        }
        trace!(p,c"first_result",c",\"k\":%lld,\"gate\":%lld,\"peer_sync_expected\":%lld,\"peer\":%d,\"empty\":%u,\"sn\":%u,\"nesn\":%u",(*tx).k,gate,rx_sync,i32::from(got_peer),u32::from((*tx).empty),u32::from((*tx).sn),u32::from((*tx).nesn));
        if opt.event0_19b != 0 && got_peer {
            let count = a2_wave_ticks(
                usize::from((*tx).len) + usize::from((*tx).mic_bytes),
                (*(*p).r).connection_format,
                (*(*p).r).connection_bw,
                (*(*p).r).ft2_pilot4 != 0,
            );
            trace!(p,c"event0_timing",c",\"k\":%lld,\"epoch\":%llu,\"peer_rx_tag\":%lld,\"first_dac\":%lld,\"tx_samples\":%lld,\"last_dac_derived\":%lld,\"last_dac_basis\":\"first_dac+tx_samples-1; not directly observed\"",(*tx).k,(*(*p).r).epoch,peer_rx_tag,(*(*p).r).tx_actual,count,(*(*p).r).tx_actual+count-1);
        }
        0
    }
}
