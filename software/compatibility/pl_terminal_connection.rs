// SPDX-License-Identifier: AGPL-3.0-only

//! PL T connection lifetime and second-sender events. RX storage lives through SDU delivery.
use crate::{
    clock::{sle_ns_to_samples as ns, sle_samples_to_ns as samples},
    iio::sle_iio_now_ns as mono,
    pair_runtime::terminal_runtime_rx_pl_pair,
    pl_event::{event_submit, sle_radio_pl_io_stop},
    pl_retained::{retained_collect_at_deadline, sle_radio_pl_io_retained_self},
    pl_terminal_cli::direct_ft2,
    pl_terminal_event::{
        pl_t_a2_info, pl_t_cal_refresh, pl_t_event_payload, pl_t_first_event, pl_t_peer_observe,
    },
    pl_terminal_fastlock::{RollingFastlock, apply_receipt},
    pl_terminal_main::pair_security,
    pl_terminal_radio::*,
    pl_terminal_service::{
        pl_t_on_sdu, pl_t_queue_pdu, pl_t_queue_sdu_fragment, pl_t_secure_pre_event,
        pl_t_terminal_poll,
    },
    pl_tx::sle_radio_pl_io_reply_status,
    pl_wait::sample_deadline_ns,
};
use core::{ffi::CStr, mem::MaybeUninit, ptr, slice};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_terminal_abi as a, runtime_abi as os};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_t_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}
const FS: u32 = e::RADIO_FS;
const HALF: i64 = a::PEER_WINDOW_US as i64 * 4;
const PRE: i64 = e::SLE_PREAMBLE_NS as i64 * FS as i64 / 1_000_000_000;
static mut LINK: MaybeUninit<e::sle_link_t> = MaybeUninit::zeroed();
fn us(x: i64) -> i64 {
    x * 4
}

fn allow_data_lookahead(cal_sample: i64, event_sample: i64, sealed: bool) -> bool {
    // With SEC active, the self RX lane retains empty A2s but drops protected
    // data. Start offering an empty ACK branch halfway through the calibration
    // lifetime to leave time for retries before the actual expiry.
    // A sealed alternate already owns its identity and CCM counter.
    sealed
        || event_sample
            .checked_sub(cal_sample)
            .is_some_and(|age| (0..i64::from(a::CAL_TTL) / 2).contains(&age))
}

// Short, full-length FT2 events can reserve refresh attempts in event units.
// Leave at least 16 whole periods plus a full grant before the same
// hard calibration expiry. Revert to the ordinary policy on a loss burst
// or while a schedule change is pending. Never discard a sealed offer.
fn allow_ft2_offer(
    link: &sle_controller::link::Link,
    stats: &a::pl_t_ft2_stats,
    cal_sample: i64,
    sync: i64,
    sealed: bool,
    period_refresh: bool,
) -> bool {
    if allow_data_lookahead(cal_sample, sync, sealed) {
        return true;
    }
    let profile = &link.reply_profile;
    if !period_refresh
        || profile.second_pdu_max != 1524
        || profile.first_pdu_max != 31
        || link.s.slot_ns != sle_controller::clock::BASE_SLOT_NS
        || !(40..=42).contains(&link.s.period_slots)
        || link.pend_map.active != 0
        || link.pend_param.active != 0
        || link.phy_pending != 0
        || stats.max_no_rx_run >= 8
    {
        return false;
    }
    let reserve = ns(
        16 * i64::from(link.s.period_slots) * link.s.slot_ns + link.event_grant_ns(link.last_k),
        FS,
    );
    sync.checked_sub(cal_sample)
        .is_some_and(|age| (0..i64::from(a::CAL_TTL) - reserve).contains(&age))
}

fn stable_data_head(link: &sle_controller::link::Link) -> bool {
    link.tx_state == 0
        && link.down == 0
        && link.cq_len == 0
        && link.proc.request_pending == 0
        && link.proc.crypto_window == 0
        && link.phy_pending == 0
        && link.pend_param.active == 0
        // A pending map changes the hop, not the sealed DATA. Only an
        // alternate on a known old-map event may be staged before the instant.
        && (link.pend_map.active == 0
            || (link.have_event != 0
                && link.arq.has_cur != 0
                && link.reply_profile.second_pdu_max > 255
                && !link.pending_map_applies(link.event(link.last_k).slot)))
        && if link.arq.has_cur == 0 {
            link.reply_profile.second_pdu_max > 255
        } else {
            link.cur_sent != 0
                && link.cur.ptype == e::SLE_PTYPE_DATA as u8
                && !link.cur.data.is_null()
        }
}

// The caller owns the link and backing buffers until second_event. A sealed
// primary must retain queue priority even if recall misses this event.
unsafe fn preload_data(
    p: *mut a::pl_t_app,
    l: *mut e::sle_link_t,
    plan: &e::sle_link_tx_t,
    peer_max: u32,
    ready_at: i64,
) -> Result<(), i32> {
    unsafe {
        let link = l.cast::<sle_controller::link::Link>();
        let radio = (*p).r.cast::<pl::sle_radio_pl_io>();
        let primary = (*link).arq.has_cur == 0;
        if (*radio).io_backend.lmac_next != 0
            || !stable_data_head(&*link)
            || ((*link).pend_map.active != 0 && (*radio).io_backend.cached_reply_capable == 0)
            || (primary
                && ((*p).pairing.tx_cached != 0
                    || (*p).pairing.pair.external_cipher == 0
                    || (*radio).io_backend.lmac_current != 0))
            || plan.n_apply != 0
            || (*p).cal.valid == 0
            || !allow_ft2_offer(
                &*link,
                &(*p).ft2,
                (*p).cal.last_sample,
                ns(plan.ev.t_ns, FS),
                false,
                a::pl_t_options_value.ft2_period_refresh != 0,
            )
        {
            return Ok(());
        }
        if (*link).q_len == 0 {
            if crate::terminal::terminal_sdu_queue_count((&raw const (*p).terminal_tx).cast()) == 0
            {
                // A new batch may arrive during the wait for this hop. On
                // E310 a 1518-byte alternate took up to 1.40 ms to seal.
                // Sample nonblocking input once with time for that work.
                // The ordinary late read and actual READY check still follow.
                if (*link).reply_profile.second_pdu_max <= 255
                    || pl_t_wait_sample(p, ready_at - us(1_625)) != 0
                {
                    return Ok(());
                }
            }
            if !pl_t_queue_sdu_fragment(p, true) {
                // The input path already set the terminal stop reason.
                return Ok(());
            }
        }
        let l = &*link;
        let next = l.q[l.q_head as usize];
        if l.q_len == 0
            || next.data.is_null()
            || next.ptype != e::SLE_PTYPE_DATA as u8
            || l.reply_budget(
                peer_max,
                0,
                u32::from(next.len) + crate::pair_runtime::MIC_BYTES as u32,
                0,
            ) != 0
        {
            return Ok(());
        }
        let current = (!primary).then(|| slice::from_raw_parts(l.cur.data, usize::from(l.cur.len)));
        let queued = slice::from_raw_parts(next.data, usize::from(next.len));
        if !crate::pl_objects::prepare_lmac_bank(&mut *radio, current, queued)? {
            return Ok(());
        }
        // The shared CCM must be idle on the Fastlock APPLY edge. The
        // early long-reply drain can return the slot before that edge.
        // Do queue work early, then seal during RF settling. READY is
        // still checked against the actual receipt before EVENT.
        if (*radio).io_backend.cached_reply_capable != 0
            && pl_t_wait_sample(p, crate::pl_terminal_fastlock::seal_after_recall(ready_at)) != 0
        {
            return Ok(());
        }
        let start = mono();
        let frame = crate::pl_objects::preload_lmac_data(&mut *radio, primary, queued)?;
        if primary && !(*link).promote_lmac_data(next) {
            return Err(-(pl::ESTALE as i32));
        }
        if a::pl_t_options_value.observe_event >= 0 {
            trace!(
                p,
                c"data_preloaded",
                c",\"k\":%lld,\"ref\":%llu,\"primary\":%u,\"bytes\":%u,\"elapsed_ns\":%lld",
                plan.k,
                frame,
                u32::from(primary),
                u32::from(next.len),
                mono() - start
            );
        }
        Ok(())
    }
}

unsafe fn reason(p: *mut a::pl_t_app, why: &CStr) -> Result<bool, ()> {
    unsafe {
        (*p).reason = why.as_ptr();
    }
    Err(())
}
unsafe fn no_rx(l: *mut e::sle_link_t, out: &mut e::sle_link_rx_out_t) {
    unsafe {
        e::sle_link_on_rx(
            l,
            &e::sle_link_rx_t {
                kind: e::sle_rx_kind_t_SLE_RX_NONE,
                ..Default::default()
            },
            out,
        );
    }
}
unsafe fn observed(p: *mut a::pl_t_app, l: *mut e::sle_link_t, sync: i64, anchor: i64) {
    unsafe {
        // Admission pins the target sample; resume clock tracking on the new PHY.
        if (*p).phy_anchor_frozen == 0 {
            e::sle_link_adjust_anchor(l, samples(anchor - sync, FS));
        }
        if (*p).valid == 0 {
            (*p).first_peer_ns = samples(anchor, FS);
        }
        (*p).valid += 1;
        (*p).last_peer_ns = samples(anchor, FS);
    }
}
unsafe fn collect(p: *mut a::pl_t_app, seen: &mut [e::sle_found_frame_t; 4], n: &mut usize) -> i32 {
    unsafe {
        let mut f = e::sle_found_frame_t::default();
        let got = pl_t_read_frame(p, (&raw mut f).cast());
        if got > 0 && *n < seen.len() {
            seen[*n] = f;
            *n += 1;
        }
        got
    }
}
pub(super) unsafe fn receive_peer(
    p: *mut a::pl_t_app,
    l: *mut e::sle_link_t,
    event: i64,
    rx: &e::sle_link_rx_t,
    peer: &e::sle_found_frame_t,
    out: &mut e::sle_link_rx_out_t,
) -> i32 {
    unsafe {
        if a::pl_t_options_value.secure_terminal != 0 {
            let runtime = (&raw mut (*p).pairing).cast();
            let scratch = (&raw mut (*p).pair_rx).cast();
            let state_before = (*p).pairing.pair.state;
            let secure_before = (*p).pairing.pair.rx_secure;
            if a::pl_t_options_value.phy_instant != 0 {
                (*l).phy_indications = i32::from(
                    secure_before != 0
                        && peer.security_valid != 0
                        && peer.mic_pass != 0
                        && !(a::pl_t_options_value.rolling_fastlock != 0
                            && (*(*p).r).connection_format == 1),
                );
            } else if a::pl_t_options_value.live_phy != 0 {
                let before_pairing = state_before
                    == sle_crypto::pairing_abi::terminal_pair_t_state_TERMINAL_T_READY
                    && (*(*p).r).io_backend.sample_scale <= 1
                    && (*(*p).r).io_backend.security.id == 0;
                (*l).phy_indications =
                    i32::from(before_pairing || (secure_before != 0 && peer.mic_pass != 0));
            }
            let pending_before = (*l).phy_pending;
            let pe = if (*p).pairing.pair.external_cipher != 0 {
                if peer.security_valid != 0 {
                    e::terminal_runtime_pl_rx(
                        runtime,
                        l,
                        rx,
                        i32::from(peer.mic_pass),
                        peer.tx_counter,
                        peer.rx_counter,
                        out,
                        scratch,
                        (mono() / 1_000_000) as u64,
                    )
                } else {
                    -(pl::EPROTO as i32)
                }
            } else {
                terminal_runtime_rx_pl_pair(
                    runtime.cast(),
                    l.cast(),
                    (rx as *const e::sle_link_rx_t).cast(),
                    (out as *mut e::sle_link_rx_out_t).cast(),
                    scratch.cast(),
                    (mono() / 1_000_000) as u64,
                    pair_security(p),
                )
            };
            trace!(p,c"pair_rx",c",\"error\":%d,\"state\":%u,\"rx_secure\":%d,\"external\":%d,\"opcode\":%u,\"empty\":%u,\"len\":%u,\"ack\":%u,\"lmac_acked\":%u,\"k\":%lld,\"mic\":%u,\"tx_count\":%llu,\"rx_count\":%llu",pe,(*p).pairing.pair.state,(*p).pairing.pair.rx_secure,(*p).pairing.pair.external_cipher,u32::from((*p).pair_rx.opcode),u32::from(rx.empty),u32::from(rx.len),u32::from(out.acked),u32::from(peer.lmac_acked),event,u32::from(peer.mic_pass),peer.tx_counter,peer.rx_counter);
            // Record only authenticated schedule fields. An SDK command ACK
            // does not distinguish a future reference from a rejected update.
            if pe == 0
                && (*p).pair_rx.mic != 0
                && (*p).pair_rx.duplicate == 0
                && (*p).pair_rx.opcode == 0x3a
                && !rx.data.is_null()
                && let Some((update, valid)) = sle_controller::control::ParamUpdate::parse(
                    slice::from_raw_parts(rx.data, usize::from(rx.len)),
                )
            {
                let link = &*l.cast::<sle_controller::link::Link>();
                if a::pl_t_options_value.discard_log != 0 {
                    // An interval request is infrequent and precedes the long-frame
                    // measurement. Preserve its authenticated fields without JSON.
                    os::fprintf(
                        os::stderr,
                        c"ft2_interval k=%lld ref=%u ref_k=%lld offset=%u period=%u valid=%d pending=%d reject=%u\n".as_ptr(),
                        event, update.ref_slot, link.ref_event(update.ref_slot),
                        u32::from(update.offset_slots), u32::from(update.period_slots),
                        i32::from(valid && link.param_values_valid(&update)),
                        link.pend_param.active, u32::from(out.ctrl.reject_reason),
                    );
                }
                trace!(
                    p,
                    c"interval_update",
                    c",\"k\":%lld,\"ref_slot\":%u,\"ref_k\":%lld,\"offset\":%u,\"period\":%u,\"intra_us\":%u,\"inter_us\":%u,\"valid\":%d,\"pending\":%d,\"reject\":%u",
                    event,
                    update.ref_slot,
                    link.ref_event(update.ref_slot),
                    u32::from(update.offset_slots),
                    u32::from(update.period_slots),
                    u32::from(update.intra_gap_us),
                    u32::from(update.inter_gap_us),
                    i32::from(valid && link.param_values_valid(&update)),
                    link.pend_param.active,
                    u32::from(out.ctrl.reject_reason)
                );
            }
            if pe >= 0 && pending_before == 0 && (*l).phy_pending != 0 {
                let b = &(*(*p).r).io_backend;
                trace!(p,c"phy_update_received",c",\"k\":%lld,\"instant\":%u,\"session_id\":%llu,\"context_id\":%llu,\"security_id\":%llu,\"tx_counter\":%llu,\"rx_counter\":%llu",event,(*l).phy_instant,b.session,b.context,u64::from_le(b.security.id),peer.tx_counter,peer.rx_counter);
            }
            if pe < 0 {
                let r = &*(*p).r;
                let opcode = if secure_before == 0
                    && rx.kind == e::sle_rx_kind_t_SLE_RX_OK
                    && u32::from(rx.ptype) == e::SLE_PTYPE_CTRL
                    && rx.len >= 2
                    && !rx.data.is_null()
                {
                    i32::from(u16::from_le_bytes([*rx.data, *rx.data.add(1)]))
                } else {
                    -1
                };
                trace!(p,c"pair_rx_failure",c",\"slot\":%u,\"k\":%lld,\"error\":%d,\"state_before\":%u,\"ptype\":%u,\"plain_opcode\":%d,\"sn\":%u,\"nesn\":%u,\"lmac_bits\":%u,\"sample\":%llu,\"rx_mhz\":%d,\"tx_mhz\":%d,\"event_seed\":%u,\"phy_seed\":%u",
                    (*p).context_slot,event,pe,state_before,u32::from(rx.ptype),opcode,u32::from(rx.sn),u32::from(rx.nesn),u32::from(rx.lmac_bits),peer.sample_index,r.rx_mhz,r.tx_mhz,r.seed,r.phy_seed);
                (*p).reason = c"pair_rx".as_ptr();
                return -1;
            }
        } else {
            e::sle_link_on_rx(l, rx, out);
        }
        0
    }
}
fn silent_acked_header<'a>(
    backend: &a::sle_io_backend,
    seen: &'a [e::sle_found_frame_t],
    window: core::ops::RangeInclusive<i64>,
) -> Option<&'a e::sle_found_frame_t> {
    if backend.lmac_valid == 0
        || backend.lmac_event != backend.event_id
        || backend.lmac_ack == 0
        || backend.lmac_bits & 4 != 0
    {
        return None;
    }
    seen.iter().find(|frame| {
        frame.lmac_valid != 0
            && frame.lmac_acked != 0
            && frame.lmac_bits == backend.lmac_bits
            && frame.frame.crc12_ok != 0
            && frame.frame.payload_len == 0
            && window.contains(&(frame.sample_index as i64))
    })
}

fn record_no_rx(stats: &mut a::pl_t_ft2_stats, k: i64) {
    stats.no_rx += 1;
    let consecutive = k > 0 && stats.after_no_rx == k;
    stats.consecutive_no_rx += u32::from(consecutive);
    stats.no_rx_run = if consecutive { stats.no_rx_run + 1 } else { 1 };
    stats.max_no_rx_run = stats.max_no_rx_run.max(stats.no_rx_run);
    stats.after_no_rx = k + 1;
}

fn record_late(stats: &mut a::pl_t_ft2_stats, k: i64, guard: u32, current: bool, next: bool) {
    stats.missed_lead += 1;
    stats.missed_after_calibration += u32::from(k > 0 && stats.after_calibration == k);
    stats.missed_full_guard += u32::from(guard == pl::SLE_PL_IO_EVENT_GUARD);
    if next {
        stats.late_alternate += 1;
    } else if current {
        stats.late_primary += 1;
    } else {
        stats.late_unsealed += 1;
    }
}

fn record_access_reply(
    diag: &mut a::pl_t_access_diag,
    index: usize,
    plan: &e::sle_link_tx_t,
    backend: &a::sle_io_backend,
) {
    if let Some(entry) = diag.replies.get_mut(index) {
        *entry = a::pl_t_access_receipt {
            k: plan.k,
            id: backend.event_id,
            mhz: plan.ev.mhz,
            status: backend.terminal.status,
            reason: backend.terminal.reason,
        };
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Keep the event timing, driver receipt and borrowed RX storage explicit"
)]
unsafe fn lmac_result(
    p: *mut a::pl_t_app,
    l: *mut e::sle_link_t,
    plan: &e::sle_link_tx_t,
    ptx: &e::sle_link_tx_t,
    rd: &e::sle_link_direction_t,
    sync: i64,
    win_hi: i64,
    st: &pl::sle_radio_pl_io_reply_st,
    seen: &[e::sle_found_frame_t],
    out: &mut e::sle_link_rx_out_t,
    next: Option<sle_controller::link::Pdu>,
) -> Result<bool, ()> {
    unsafe {
        record_access_reply(
            &mut (*p).access_diag,
            (*p).events as usize,
            plan,
            &(*(*p).r).io_backend,
        );
        (*p).events += 1;
        let extended = (*l.cast::<sle_controller::link::Link>())
            .reply_profile
            .second_pdu_max
            > 255;
        if st.result == pl::SLE_PL_IO_REPLY_SILENT + 4 {
            let backend = &(*(*p).r).io_backend;
            // The compatibility status groups NO_RX, PREPARE_LATE and retained
            // NO_CREDIT together. Keep the terminal receipt's reason in diagnostics.
            match (backend.terminal.status, backend.terminal.reason) {
                (pl::SLIO_FAILED, pl::SLIO_REASON_PREPARE_LATE) => {
                    (*p).prepare_late += 1;
                    (*p).ft2.prepare_late += u32::from(extended);
                }
                (pl::SLIO_FAILED, pl::SLIO_REASON_NO_CREDIT) => {
                    (*p).skipped += 1;
                    (*p).ft2.no_credit += u32::from(extended);
                }
                _ => {
                    (*p).expired += 1;
                    (*p).ft2.silent += u32::from(extended);
                    if extended && backend.terminal.reason == pl::SLIO_REASON_NO_RX {
                        record_no_rx(&mut (*p).ft2, plan.k);
                    }
                }
            }
            if backend.terminal.reason != pl::SLIO_REASON_NO_RX {
                trace!(
                    p,
                    c"lmac_reply_silent",
                    c",\"k\":%lld,\"event_id\":%llu,\"status\":%u,\"reason\":%u",
                    plan.k,
                    backend.event_id,
                    backend.terminal.status,
                    backend.terminal.reason
                );
            }
            // The PL can retire an acknowledged TX object from a CRC-valid
            // header even when the incoming body never yields a FRAME or reply.
            if let Some(header) = silent_acked_header(backend, seen, sync - HALF..=win_hi) {
                e::sle_link_on_rx(
                    l,
                    &e::sle_link_rx_t {
                        kind: e::sle_rx_kind_t_SLE_RX_BODYFAIL,
                        empty: header.frame.conn_empty,
                        lmac_valid: 1,
                        lmac_bits: backend.lmac_bits,
                        lmac_acked: backend.lmac_ack,
                        ..Default::default()
                    },
                    out,
                );
                if out.acked != 0 && a::pl_t_options_value.secure_terminal != 0 {
                    crate::pair_runtime::terminal_account_tx_ack((&raw mut (*p).pairing).cast());
                }
                trace!(
                    p,
                    c"lmac_header_ack",
                    c",\"k\":%lld,\"event_id\":%llu,\"acked\":%u",
                    plan.k,
                    backend.event_id,
                    u32::from(out.acked)
                );
            } else {
                no_rx(l, out);
            }
            if let Some(next) = next
                && (*(*p).r).io_backend.lmac_next == 0
                && ((*(*p).r).io_backend.lmac_current == 0
                    || !(*l.cast::<sle_controller::link::Link>()).promote_lmac_data(next))
            {
                return reason(p, c"lmac_lookahead_promote");
            }
            (*p).last_sent = 0;
            return Ok(true);
        }
        if st.result != pl::SLE_PL_IO_REPLY_PLAYED {
            return reason(p, c"lmac_reply_terminal");
        }
        let mut peer = None;
        for f in seen {
            if f.lmac_valid == 0 {
                continue;
            }
            if peer.is_some()
                || (f.sample_index as i64) < sync - HALF
                || (f.sample_index as i64) > win_hi
                || f.frame.payload_len > rd.pdu_max
            {
                return reason(p, c"lmac_peer_identity");
            }
            peer = Some(f);
        }
        let Some(peer) = peer else {
            return reason(p, c"lmac_reply_without_commit");
        };
        let backend = &(*(*p).r).io_backend;
        let selected = u64::from_le((*(*p).r).retained.event.selected_tx_ref.id);
        let selected_next = if let Some(next) = next {
            if peer.lmac_acked != 0 {
                if backend.lmac_next != 0
                    || backend.lmac_current == 0
                    || selected != backend.lmac_current
                {
                    return reason(p, c"lmac_lookahead_selection");
                }
                Some(next)
            } else {
                if selected != backend.lmac_current || backend.lmac_next == 0 {
                    return reason(p, c"lmac_lookahead_selection");
                }
                None
            }
        } else {
            None
        };
        let mut actual = *ptx;
        actual.nesn = (peer.lmac_bits >> 1) & 1;
        actual.flow = 0;
        if let Some(next) = selected_next {
            actual.data = next.data;
            actual.len = next.len;
            actual.ptype = next.ptype;
            actual.sn = peer.lmac_bits & 1;
            actual.retx = 0;
        } else if peer.lmac_acked != 0 {
            actual.empty = 1;
            actual.len = 0;
            actual.mic_bytes = 0;
            actual.data = ptr::null();
            actual.sn = 0;
            actual.ptype = e::SLE_PTYPE_DATA as u8;
        }
        // Snapshot age before the empty self witness can refresh calibration.
        let calibration_due = !allow_ft2_offer(
            &*l.cast::<sle_controller::link::Link>(),
            &(*p).ft2,
            (*p).cal.last_sample,
            sync,
            false,
            a::pl_t_options_value.ft2_period_refresh != 0,
        );
        let mut got_self = false;
        for f in seen {
            if f.lmac_valid != 0 {
                continue;
            }
            let v = &f.frame;
            if sle_radio_pl_io_retained_self(
                (*p).r.cast(),
                (&raw const (*p).cal).cast(),
                f.sample_index as i64,
            ) != 0
                && v.conn_empty == actual.empty
                && v.payload_len == actual.len
                && v.conn_pkt_type == actual.ptype
                && v.conn_sn == actual.sn
                && v.conn_nesn == actual.nesn
                && (actual.len == 0
                    || v.payload[..actual.len as usize]
                        == *slice::from_raw_parts(actual.data, actual.len as usize))
            {
                if pl_t_cal_refresh(
                    p,
                    st.first
                        + crate::pl_connection_rate::wave_sync(
                            (*(*p).r).connection_bw,
                            (*(*p).r).connection_format,
                        ),
                    f.sample_index as i64,
                ) != 0
                {
                    return Err(());
                }
                got_self = true;
            } else {
                (*(*p).r).retained.unexpected_self += 1;
            }
        }
        let v = &peer.frame;
        let rx = e::sle_link_rx_t {
            kind: if v.conn_empty != 0 || v.crc24_ok != 0 {
                e::sle_rx_kind_t_SLE_RX_OK
            } else {
                e::sle_rx_kind_t_SLE_RX_BODYFAIL
            },
            lmac_valid: peer.lmac_valid,
            lmac_bits: peer.lmac_bits,
            lmac_acked: peer.lmac_acked,
            empty: v.conn_empty,
            sn: v.conn_sn,
            nesn: v.conn_nesn,
            flow: v.conn_flow,
            ptype: v.conn_pkt_type,
            data: v.payload.as_ptr(),
            len: v.payload_len,
        };
        if receive_peer(p, l, plan.k, &rx, peer, out) != 0 {
            return Err(());
        }
        pl_t_peer_observe(p, sync, peer.sample_index as i64);
        observed(p, l, sync, peer.sample_index as i64);
        if let Some(next) = selected_next {
            if !(*l.cast::<sle_controller::link::Link>()).promote_lmac_data(next) {
                return reason(p, c"lmac_lookahead_promote");
            }
            if e::terminal_runtime_tx((&raw mut (*p).pairing).cast(), &mut actual) != 0 {
                return reason(p, c"lmac_lookahead_pair_tx");
            }
        }
        let completed = if selected_next.is_some() {
            (*l.cast::<sle_controller::link::Link>()).lmac_second_complete_with_next(
                &*(&raw const actual).cast(),
                &*(&raw const *out).cast(),
                true,
                crate::link::payload_equals,
            )
        } else {
            e::sle_link_lmac_second_complete(l, ptx, out)
        };
        if completed != 0 {
            return reason(p, c"lmac_reply_completion_identity");
        }
        if a::pl_t_options_value.secure_terminal != 0
            && actual.empty == 0
            && e::terminal_runtime_submitted((&raw mut (*p).pairing).cast(), &actual) != 0
        {
            return reason(p, c"pair_submitted");
        }
        (*p).played += 1;
        if extended {
            let stats = &mut (*p).ft2;
            if actual.empty != 0 {
                stats.empty += 1;
                stats.calibration_due += u32::from(calibration_due);
                if calibration_due && got_self {
                    stats.after_calibration = plan.k + 1;
                }
            } else if actual.ptype == e::SLE_PTYPE_DATA as u8 {
                stats.data += 1;
                stats.retries += u32::from(actual.retx != 0);
                stats.retry_after_no_rx +=
                    u32::from(actual.retx != 0 && plan.k > 0 && stats.after_no_rx == plan.k);
            } else {
                stats.control += 1;
            }
        }
        (*p).self_witness += u32::from(got_self);
        (*p).self_missing += u32::from(!got_self);
        (*p).last_sent = 1;
        if a::pl_t_options_value.discard_log != 0 {
            return Ok(true);
        }
        let mut payload = [0; 65];
        crate::g_engine::hex(
            &mut payload,
            v.payload.as_ptr(),
            usize::from(v.payload_len.min(32)),
        );
        trace!(p,c"lmac_reply",c",\"k\":%lld,\"peer_sample\":%lld,\"first_dac\":%lld,\"acked\":%u,\"self\":%d,\"payload32\":\"%s\"",plan.k,peer.sample_index as i64,st.first,u32::from(out.acked),i32::from(got_self),payload.as_ptr());
        Ok(true)
    }
}
#[expect(
    clippy::too_many_arguments,
    reason = "Keep the event timing, driver receipt and borrowed RX storage explicit"
)]
pub(super) unsafe fn second_event(
    p: *mut a::pl_t_app,
    l: *mut e::sle_link_t,
    plan: &e::sle_link_tx_t,
    rd: &e::sle_link_direction_t,
    td: &e::sle_link_direction_t,
    current: i64,
    ifs: i64,
    slot: i64,
    seen: &mut [e::sle_found_frame_t; 4],
    out: &mut e::sle_link_rx_out_t,
    recall: Option<&pl::slio_radio>,
    prepare_started: Option<i64>,
    fastlock: Option<&mut crate::pl_terminal_fastlock::RollingFastlock>,
) -> Result<bool, ()> {
    unsafe {
        let opt = (&raw const a::pl_t_options_value).read();
        let radio = (*p).r.cast::<pl::sle_radio_pl_io>();
        let sync = ns(plan.ev.t_ns, FS);
        // The current and queued slots are already pinned by the driver.
        // Overlap the spare-slot transfer with candidate sealing as well as RX.
        if let Some(cache) = fastlock
            && recall.is_some()
            && prepare_started.is_none()
            && let Err(rc) =
                cache.prestage(&*radio, &*l.cast::<sle_controller::link::Link>(), plan.k)
        {
            pl_t_fail(p, c"rolling_fastlock_prestage".as_ptr(), rc);
            return Err(());
        }
        let comp =
            PRE - crate::pl_connection_rate::wave_sync(
                (*(*p).r).connection_bw,
                (*(*p).r).connection_format,
            ) - (*p).cal.offset;
        let mut ptx = e::sle_link_tx_t::default();
        let rc = e::sle_link_lmac_second_prepare(l, &mut ptx);
        if rc != 0 {
            return reason(p, c"reply_prepare_or_budget");
        }
        if opt.secure_terminal != 0 {
            let rc = e::terminal_runtime_tx((&raw mut (*p).pairing).cast(), &mut ptx);
            if rc != 0 {
                a::pl_t_record(
                    p,
                    c"pair_tx_error".as_ptr(),
                    c",\"error\":%d,\"state\":%u,\"k\":%lld,\"retx\":%u,\"len\":%u".as_ptr(),
                    rc,
                    (*p).pairing.pair.state,
                    plan.k,
                    ptx.retx as u32,
                    u32::from(ptx.len),
                );
                return reason(p, c"pair_tx");
            }
        }
        let info = pl_t_a2_info(&ptx);
        let link = &*l.cast::<sle_controller::link::Link>();
        let offer = link.q[link.q_head as usize];
        let sealed_next = (*radio).io_backend.lmac_next != 0;
        let next = (ptx.empty == 0
            && (ptx.retx != 0 || sealed_next)
            && ptx.ptype == e::SLE_PTYPE_DATA as u8
            && link.q_len != 0
            && !offer.data.is_null()
            && offer.ptype == e::SLE_PTYPE_DATA as u8
            && (*radio).connection_format == 1
            && (*radio).io_backend.security.id != 0
            && crate::pl_terminal_fastlock::pair_ready(p)
            && allow_ft2_offer(
                link,
                &(*p).ft2,
                (*p).cal.last_sample,
                sync,
                sealed_next,
                opt.ft2_period_refresh != 0,
            )
            && (link.reply_budget(
                u32::from(rd.pdu_max),
                0,
                u32::from(offer.len) + u32::from(ptx.mic_bytes),
                0,
            ) == 0
                || sealed_next))
            .then_some(offer);
        let win_lo = sync - HALF;
        let mut win_hi = sync + HALF;
        let start_ns = mono();
        let now_before = pl_t_now(p);
        let sampled_ns = if opt.observe_event >= 0 { mono() } else { 0 };
        if (*p).err != 0 {
            return Err(());
        }
        let margin = win_lo - now_before;
        let full_lead = us(i64::from(opt.prepare_us + opt.fire_us + opt.guard_us));
        // Charge preparation at its actual start, before waiting for READY.
        // Only a timed, sealed FT2 reply has a separate final FIRE deadline.
        let guard = crate::pl_terminal_fastlock::event_guard(
            &*radio,
            recall.and(prepare_started).map(|start| win_lo - start),
            full_lead,
        );
        let required_lead = if guard == pl::SLE_PL_IO_EVENT_GUARD {
            full_lead
        } else {
            i64::from(guard)
        };
        if margin < required_lead {
            if td.pdu_max > 255 {
                record_late(
                    &mut (*p).ft2,
                    plan.k,
                    guard,
                    (*radio).io_backend.lmac_current != 0,
                    (*radio).io_backend.lmac_next != 0,
                );
            }
            no_rx(l, out);
            (*p).last_sent = 0;
            trace!(
                p,
                c"event_skipped",
                c",\"k\":%lld,\"margin_us\":%.2f",
                plan.k,
                margin as f64 / 4.0
            );
            return Ok(false);
        }
        let mut st = pl::sle_radio_pl_io_reply_st::default();
        let mut er;
        {
            let reply_len = if ptx.empty != 0 {
                0
            } else {
                u32::from(ptx.len) + u32::from(ptx.mic_bytes)
            };
            let next_len = next.map_or(0, |offer| u32::from(offer.len) + u32::from(ptx.mic_bytes));
            let (_, tail) = link
                .reply_span(
                    u32::from(rd.pdu_max),
                    0,
                    reply_len.max(next_len),
                    i32::from(ptx.empty),
                )
                .map_err(|err| {
                    (*p).reason = e::sle_reply_admission_name(err);
                })?;
            let grant = ns(
                (*l.cast::<sle_controller::link::Link>()).event_grant_ns(plan.k),
                FS,
            );
            let end = sync - PRE + grant;
            win_hi = win_hi.min(sync + grant - ns(tail, FS));
            let origin = win_lo - PRE;
            if a::pl_t_retained_cal_guard(p, current, origin, end) == 0 {
                return reason(p, c"calibration_interval_expired");
            }
            if td.pdu_max > 255 {
                let age_us = ((end - (*p).cal.last_sample) / us(1)) as u32;
                (*p).ft2.max_cal_age_us = (*p).ft2.max_cal_age_us.max(age_us);
            }
            let mut event = pl::slio_event {
                slot_origin_sample: (origin as u64).to_le(),
                tx_target_sample: (origin as u64).to_le(),
                rx_open_sample: (win_lo as u64).to_le(),
                // The PL takes the last included sync sample, as does lmac_result.
                rx_close_sample: (win_hi as u64).to_le(),
                event_end_sample: (end as u64).to_le(),
                submit_by_sample: ((win_lo - i64::from(guard)) as u64).to_le(),
                radio_ready_by_sample: ((win_lo - i64::from(guard)) as u64).to_le(),
                expected_rx_sample: (sync as u64).to_le(),
                frequency_hz: (plan.ev.mhz as u64 * 1_000_000).to_le(),
                rx_seed: u16::from(plan.ev.white_seed).to_le(),
                tx_seed: u16::from(plan.ev.white_seed).to_le(),
                time_valid: 11u32.to_le(),
                schedule_gen: ptx.config_generation.to_le(),
                action: (pl::SLIO_RX_THEN_REPLY as u16).to_le(),
                rx_limit: 1u16.to_le(),
                radio_mode: 1u16.to_le(),
                guard_samples: guard.to_le(),
                ..Default::default()
            };
            if let Some(receipt) = recall {
                apply_receipt(&*radio, &mut event, receipt);
            }
            let meta = pl::slio_event_metadata {
                info: info | (u32::from(ptx.len) << 9),
                pre: PRE as u32,
                comp: comp as i32,
                flags: if recall.is_none() {
                    pl::SLIO_PS_RADIO_READY
                } else {
                    0
                } | pl::SLIO_PS_CAL_VALID
                    | pl::SLIO_PS_RX_ARMED,
                calibration_gen: 1,
                epoch_base: (*(*p).r).base,
                calibration_start: (*p).cal.last_sample as u64,
                calibration_end: ((*p).cal.last_sample + i64::from(a::CAL_TTL)) as u64,
                ..Default::default()
            };
            (*(*p).r).io_backend.ifs_samples = ifs as u32;
            (*(*p).r).io_backend.slot_samples = slot as u32;
            er = event_submit(
                radio,
                &event,
                &meta,
                td.lid,
                td.crc_init & 0xffffff,
                u32::from(plan.ev.white_seed),
                meta.info,
                ptx.data,
                ptx.len as usize,
                next.map_or(&[], |offer| {
                    slice::from_raw_parts(offer.data, usize::from(offer.len))
                }),
            );
            if plan.k == 0 && er == 0 && (*p).accepted_ns != 0 {
                // Host observation immediately after the successful EVENT ioctl.
                (*p).connection_ns = mono();
                trace!(
                    p,
                    c"first_event_accepted",
                    c",\"k\":0,\"accept_tx_done_ns\":%lld,\"event_accepted_ns\":%lld,\"first_setup_us\":%.3f",
                    (*p).accepted_ns,
                    (*p).connection_ns,
                    ((*p).connection_ns - (*p).accepted_ns) as f64 / 1000.0
                );
            }
            if er == -(pl::ETIME as i32) || er == -(pl::ENOBUFS as i32) {
                if td.pdu_max > 255 {
                    (*p).ft2.submit_late += u32::from(er == -(pl::ETIME as i32));
                    if er == -(pl::ETIME as i32) {
                        match (*radio).submit_slack {
                            i64::MIN => (), // No final sample was taken.
                            slack if slack < 0 => (*p).ft2.late_before_submit += 1,
                            _ => (*p).ft2.late_at_submit += 1,
                        }
                    }
                    (*p).ft2.submit_busy += u32::from(er == -(pl::ENOBUFS as i32));
                }
                no_rx(l, out);
                (*p).last_sent = 0;
                trace!(
                    p,
                    c"reply_event_skipped", c",\"k\":%lld,\"error\":%d", plan.k, er
                );
                return Ok(false);
            }
        }
        if sampled_ns != 0 {
            // Bracket the existing observation. Converting the logical time
            // back to hardware samples loses at most sample_scale - 1 pairs.
            let r = &*radio;
            if let Ok(now) = u64::try_from(now_before)
                && let Some(sample) = crate::pl_connection_rate::hardware(r, now)
            {
                trace!(
                    p,
                    c"reply_observe",
                    c",\"k\":%lld,\"start_ns\":%lld,\"end_ns\":%lld,\"sample\":%llu,\"scale\":%u,\"primary\":%llu,\"alternate\":%llu,\"guard\":%u,\"prepare_start\":%lld,\"map_pending\":%u",
                    plan.k,
                    start_ns,
                    sampled_ns,
                    sample,
                    r.io_backend.sample_scale,
                    r.io_backend.lmac_current,
                    r.io_backend.lmac_next,
                    guard,
                    prepare_started.unwrap_or(-1),
                    u32::from(link.pend_map.active != 0)
                );
            }
        }
        trace!(p,c"reply_armed",c",\"k\":%lld,\"mhz\":%d,\"seed\":%u,\"sync\":%lld,\"margin_us\":%.2f,\"info\":%u,\"len\":%u,\"retx\":%d,\"job\":%llu,\"result\":%d,\"phase\":%u",plan.k,plan.ev.mhz,u32::from(plan.ev.white_seed),sync,margin as f64/4.0,info,u32::from(ptx.len),ptx.retx,(*(*p).r).io_backend.event_id,er,if er==0{st.phase}else{0});
        if er != 0 {
            trace!(
                p,
                c"reply_submit_reject",
                c",\"error\":%d,\"reason\":%u,\"offset\":%u",
                er,
                u32::from_le((*(*p).r).io_backend.reject.reason),
                u32::from_le((*(*p).r).io_backend.reject.error_offset)
            );
            pl_t_fail(p, c"reply_arm".as_ptr(), er);
            return Err(());
        }
        if (*(*p).r).io_backend.event_pending == 0 || (*(*p).r).io_backend.event_id == 0 {
            return reason(p, c"reply_arm_rejected");
        }
        let mut n = 0;
        (*p).rx_min = win_lo;
        let limit = (*(*p).r).event_end as i64 + us(a::RX_DRAIN_US as i64);
        let mut wake_ns = sample_deadline_ns(start_ns, now_before, limit + 1);
        loop {
            let got = collect(p, seen, &mut n);
            if got < 0 {
                return Err(());
            }
            if got > 0 {
                continue;
            }
            er = sle_radio_pl_io_reply_status(radio, &mut st);
            if er != 0 {
                pl_t_fail(p, c"reply_status".as_ptr(), er);
                return Err(());
            }
            if st.terminal != 0 && (*(*p).r).io_backend.event_pending == 0 {
                if (*(*p).r).retained.queued != 0 {
                    continue;
                }
                break;
            }
            let start_ns = mono();
            if start_ns >= wake_ns {
                let now = pl_t_now(p);
                if (*p).err != 0 {
                    return Err(());
                }
                if now > limit {
                    // POLLIN describes the driver ledger. A CQ can arrive after
                    // the previous check, or before the IRQ worker has copied it.
                    // FETCH runs the collector synchronously before we fail the
                    // event. The on-air window and its deadline stay unchanged.
                    let rc = retained_collect_at_deadline(radio);
                    if rc != 0 {
                        pl_t_fail(p, c"reply_deadline_collect".as_ptr(), rc);
                        return Err(());
                    }
                    if (*radio).io_backend.event_pending == 0 {
                        os::fprintf(
                                os::stderr,
                                c"reply_deadline_drained k=%lld now=%lld limit=%lld status=%u reason=%u\n".as_ptr(),
                                plan.k,
                                now,
                                limit,
                                (*radio).io_backend.terminal.status,
                                (*radio).io_backend.terminal.reason,
                            );
                        continue;
                    }
                    if (*p).reason.is_null() {
                        (*p).reason = c"reply_not_terminal".as_ptr();
                    }
                    os::fprintf(os::stderr, c"reply_not_terminal k=%lld id=%llu now=%lld limit=%lld terminal=%u pending=%d stage=%d acked=%d queued=%u\n".as_ptr(), plan.k, (*radio).io_backend.event_id, now, limit, u32::from(st.terminal != 0), (*radio).io_backend.event_pending, (*radio).retained.stage, (*radio).retained.event_acked, (*radio).retained.queued);
                    return Err(());
                }
                wake_ns = sample_deadline_ns(start_ns, now, limit + 1);
            }
            if pl_t_live(p) == 0 || pl_t_wait_poll(p, wake_ns, 1) < 0 {
                return Err(());
            }
        }
        lmac_result(
            p,
            l,
            plan,
            &ptx,
            rd,
            sync,
            win_hi,
            &st,
            &seen[..n],
            out,
            next,
        )
    }
}

pub(super) unsafe fn initialize_link(
    link: *mut e::sle_link_t,
    schedule: &e::sle_conn_sched_t,
    profile: &e::sle_tx_indication_t,
) -> i32 {
    unsafe {
        e::sle_link_init(
            link,
            e::sle_link_role_t_SLE_LINK_ROLE_T,
            schedule,
            profile.first_crc_init,
        );
        e::sle_link_t_set_reply_profile_backend(
            link,
            profile,
            e::sle_reply_backend_t_SLE_REPLY_BACKEND_PL,
        )
    }
}

/// One protected transition in the running connection. Its EVENT time is on
/// the projected new hop sequence and uses the normal role-specific origin.
struct TimedPhy {
    request: pl::slio_phy_instant,
    target_k: i64,
    apply_at: i64,
    prepare_at: i64,
    link_mode: u32,
}

fn phy_cut_times(
    prepare: i64,
    submit_by: i64,
    old_event_end: Option<i64>,
) -> Result<(i64, i64), i32> {
    let mut apply = prepare - us(1000);
    if let Some(end) = old_event_end {
        // Pending old EVENTs must end strictly before the 32-tick drain at 16 MS/s.
        apply = apply.max(end + us(2) + 1);
    }
    if apply >= submit_by {
        return Err(-(pl::ETIME as i32));
    }
    Ok((apply, (apply + us(1000)).min(submit_by)))
}

unsafe fn arm_timed_phy(
    p: *mut a::pl_t_app,
    l: &sle_controller::link::Link,
    recover_us: i32,
) -> Result<TimedPhy, i32> {
    unsafe {
        let wrong = -(pl::EPROTO as i32);
        let (k, event, target) = l.pending_phy_event().ok_or(wrong)?;
        let (profile, link_mode) = crate::pl_radio::instant_profile(
            target.first_frame_type,
            target.first_bw,
            target.first_pilot == 0,
        )
        .ok_or(wrong)?;
        let schedule_gen = l.config_generation.checked_add(1).ok_or(wrong)?;
        let id = u64::try_from(k).map_err(|_| wrong)?;
        let sync = ns(event.t_ns, FS);
        let start = if l.local_order == 1 {
            sync - HALF - PRE
        } else {
            sync - crate::pl_connection_rate::wave_sync(target.first_bw, target.first_frame_type)
                - (*p).cal.offset
        };
        let submit_by = if l.local_order == 1 {
            sync - HALF
        } else {
            start
        } - i64::from(pl::SLE_PL_IO_EVENT_GUARD);
        let old_end = (k - 1 > l.last_k)
            .then(|| ns(l.event(k - 1).t_ns, FS) - PRE + ns(l.event_grant_ns(k - 1), FS));
        let (apply_at, prepare_at) =
            phy_cut_times(sync - us(i64::from(recover_us)), submit_by, old_end)?;
        let radio = &*(*p).r.cast::<pl::sle_radio_pl_io>();
        let request =
            crate::pl_radio::phy_instant_request(radio, profile, schedule_gen, id, apply_at, start)
                .ok_or(wrong)?;
        let receipt =
            crate::pl_radio::phy_instant_read(radio.fd, request, pl::SLIO_PHY_INSTANT_ARM)?;
        let generation = request.generation;
        let crc24 = target.first_crc_init & 0xff_ffff;
        trace!(p,c"phy_instant_arm",c",\"k\":%lld,\"target_k\":%lld,\"slot\":%u,\"instant\":%u,\"id\":%llu,\"generation\":%u,\"profile\":%u,\"state\":%u,\"apply_sample\":%llu,\"event_start_sample\":%llu,\"mhz\":%d,\"lid\":%u,\"crc_init\":%u,\"seed\":%u,\"session\":%llu,\"epoch\":%llu,\"security\":%llu,\"tx_counter\":%llu,\"rx_counter\":%llu,\"sn\":%u,\"nesn\":%u,\"sealed_tx\":%llu",l.last_k,k,event.slot,l.phy_instant,id,generation,profile,receipt.state,request.apply_sample,request.event_start_sample,event.mhz,target.first_lid,crc24,u32::from(event.white_seed),request.session,request.epoch,request.security,(*p).pairing.pair.tx_next,(*p).pairing.pair.rx_next,u32::from(l.arq.tx_sn),u32::from(l.arq.rx_nesn),radio.io_backend.lmac_current);
        if receipt.state != pl::SLIO_PHY_INSTANT_PENDING {
            return Err(if receipt.state == pl::SLIO_PHY_INSTANT_EXPIRED {
                -(pl::ETIME as i32)
            } else {
                wrong
            });
        }
        os::printf(c"\nPHY_INSTANT k=%lld target_k=%lld slot=%u instant=%u id=%llu generation=%u profile=%u apply_sample=%llu event_start_sample=%llu mhz=%d lid=%06x crc=%06x seed=%u\n".as_ptr(),l.last_k,k,event.slot,l.phy_instant,id,generation,profile,request.apply_sample,request.event_start_sample,event.mhz,target.first_lid,crc24,u32::from(event.white_seed));
        os::fflush(os::stdout);
        Ok(TimedPhy {
            request,
            target_k: k,
            apply_at,
            prepare_at,
            link_mode,
        })
    }
}

unsafe fn confirm_timed_phy(p: *mut a::pl_t_app, planned: &TimedPhy) -> Result<(), i32> {
    unsafe {
        if pl_t_wait_sample(p, planned.apply_at) != 0 {
            return Err(-(pl::EINTR as i32));
        }
        let radio = (*p).r.cast::<pl::sle_radio_pl_io>();
        loop {
            let receipt = crate::pl_radio::phy_instant_read(
                (*radio).fd,
                planned.request,
                pl::SLIO_PHY_INSTANT_QUERY,
            );
            match receipt {
                Ok(q) if q.state == pl::SLIO_PHY_INSTANT_APPLIED => {
                    trace!(p,c"phy_instant_applied",c",\"target_k\":%lld,\"id\":%llu,\"generation\":%u,\"profile\":%u,\"session\":%llu,\"epoch\":%llu,\"apply_sample\":%llu,\"actual_apply_sample\":%llu,\"event_start_sample\":%llu,\"actual_event_start_sample\":%llu",planned.target_k,q.id,q.generation,q.active_profile,q.session,q.epoch,q.apply_sample,q.actual_apply_sample,q.event_start_sample,q.actual_event_start_sample);
                    crate::pl_radio::phy_instant_applied(&mut *radio, planned.link_mode);
                    return Ok(());
                }
                Ok(q) if q.state != pl::SLIO_PHY_INSTANT_PENDING => {
                    trace!(
                        p,
                        c"phy_instant_terminal",
                        c",\"id\":%llu,\"generation\":%u,\"state\":%u,\"profile\":%u",
                        q.id,
                        q.generation,
                        q.state,
                        q.active_profile
                    );
                    return Err(if q.state == pl::SLIO_PHY_INSTANT_EXPIRED {
                        -(pl::ETIME as i32)
                    } else {
                        -(pl::EPROTO as i32)
                    });
                }
                Err(rc) if rc != -(pl::EAGAIN as i32) => return Err(rc),
                _ => {}
            }
            if pl_t_live(p) == 0 {
                return Err(-(pl::EINTR as i32));
            }
            if pl_t_now(p) >= planned.prepare_at {
                return Err(-(pl::ETIME as i32));
            }
            pl_t_pause_us(p, 50);
        }
    }
}

unsafe fn timed_phy_evidence(
    p: *mut a::pl_t_app,
    l: *const e::sle_link_t,
    kind: &CStr,
    k: i64,
    id: u64,
    sealed_before: u64,
) {
    unsafe {
        let mut rx = (*p).phy_peer_receipt;
        let event = &(*p).phy_event_receipt;
        if event.present == 0 || rx.event_id != event.event_id {
            rx = Default::default();
        }
        let r = &*(*p).r;
        let b = &r.io_backend;
        trace!(p,kind,c",\"k\":%lld,\"id\":%llu,\"session\":%llu,\"epoch\":%llu,\"security\":%llu,\"profile\":%u,\"event_id\":%llu,\"event_result_id\":%llu,\"event_status\":%u,\"event_reason\":%u,\"prepared_sample\":%llu,\"tx_first_sample\":%llu,\"tx_last_sample\":%llu,\"selected_tx\":%llu,\"sealed_before\":%llu,\"sealed_after\":%llu,\"rx_result_id\":%llu,\"rx_status\":%u,\"header_sample\":%llu,\"body_sample\":%llu,\"header_crc\":%u,\"body_crc\":%u,\"mic\":%u,\"rx_length\":%u,\"counters_valid\":%u,\"tx_counter\":%llu,\"rx_counter\":%llu,\"next_tx_counter\":%llu,\"next_rx_counter\":%llu,\"sn\":%u,\"nesn\":%u,\"link_bits\":%u,\"acked_tx\":%llu",k,id,b.session,b.epoch,u64::from_le(b.security.id),b.phy_profile,event.event_id,event.result_id,u32::from(event.status),event.reason,event.s[1],event.s[2],event.s[3],event.ref_,sealed_before,b.lmac_current,rx.result_id,u32::from(rx.status),rx.s[0],rx.s[1],u32::from(rx.crc&15),u32::from(rx.crc>>4),u32::from(rx.mic),rx.length,u32::from(rx.valid&pl::SLIO_VALID_COUNTERS!=0),rx.tx_counter,rx.rx_counter,(*p).pairing.pair.tx_next,(*p).pairing.pair.rx_next,u32::from((*l).arq.tx_sn),u32::from((*l).arq.rx_nesn),u32::from(rx.link_bits),rx.acked_id);
    }
}

pub(super) unsafe fn prepare_link(
    p: *const a::pl_t_app,
    compact_grants: bool,
) -> Result<*mut a::sle_link_t, i32> {
    unsafe {
        let mut s = e::sle_conn_sched_t::default();
        if e::sle_conn_sched_init(
            &mut s,
            samples((*p).request_sample, FS),
            (&raw const (*p).txi).cast(),
        ) != 0
        {
            return Err(sle_controller::admission::SCHEDULE);
        }
        let l = (&raw mut LINK).cast::<e::sle_link_t>();
        let admission = initialize_link(l, &s, &*(&raw const (*p).txi).cast());
        if admission != 0 {
            return Err(admission);
        }
        if compact_grants {
            (*l).compact_grants = [
                (*p).txi.first_max_time_offset,
                (*p).txi.second_max_time_offset,
            ];
        }
        Ok(l.cast())
    }
}

// Negotiate only after the live secured FT2 handoff. The peer may
// have announced LENGTH before the instant, when both directions were short.
unsafe fn negotiate_tx_length(
    p: *mut a::pl_t_app,
    wire: u16,
    request: &mut Option<u32>,
) -> Result<(), &'static CStr> {
    unsafe {
        let link = &mut *(*p).link.cast::<sle_controller::link::Link>();
        let b = &(*(*p).r).io_backend;
        if link.reply_profile.second_pdu_max > 255 {
            return Ok(());
        }
        if b.phy_profile != pl::SLIO_PHY_FT2_4M
            || b.security.id == 0
            || (*p).terminal_ready == 0
            || !crate::pl_terminal_fastlock::pair_ready(p)
            || !link.idle()
            || link.pend_map.active != 0
            || link.pend_param.active != 0
            || link.phy_pending != 0
            || b.lmac_current != 0
            || b.lmac_next != 0
        {
            return Ok(());
        }
        // The FT1 access session is torn down before the first connected
        // event. Its zeroed capability cache is not the new binding.
        if b.extended_tx_wire < wire {
            return Err(c"ft2_tx_capability");
        }
        let opt = (&raw const a::pl_t_options_value).read();
        let receive = opt.ft2_rx_wire;
        let proposed = link
            .long_tx_profile(wire, receive)
            .map_err(|_| c"ft2_tx_profile")?;
        let grant = (i64::from(proposed.first_max_time_offset)
            + i64::from(proposed.second_max_time_offset)
            + 2)
            * sle_controller::clock::BASE_SLOT_NS;
        let staged =
            !crate::pl_terminal_fastlock::ft2_period_fits(link, grant, pl::SLE_PL_IO_EVENT_GUARD);
        if proposed.second_max_time_offset > (*p).access_diag.offered_tx_offset
            || (staged
                && (b.cached_reply_capable == 0
                    || opt.preload_frame == 0
                    || opt.rolling_fastlock == 0
                    || opt.fire_us + opt.guard_us > 500
                    || !crate::pl_terminal_fastlock::ft2_period_fits(
                        link,
                        grant,
                        crate::pl_terminal_fastlock::CACHED_FIRE_GUARD,
                    )))
        {
            return Err(c"ft2_tx_grant");
        }
        match *request {
            None => {
                *request = Some(
                    link.request_long_tx(wire, receive)
                        .map_err(|_| c"ft2_length_request")?,
                );
                trace!(
                    p,
                    c"ft2_length_request",
                    c",\"tx_wire\":%u",
                    u32::from(wire)
                );
            }
            Some(id) => {
                link.confirm_long_tx(id, wire)
                    .map_err(|_| c"ft2_length_unconfirmed")?;
                (*(*p).r).io_backend.cached_reply_active = u8::from(staged);
                os::printf(
                    c"FT2_TX_READY wire=%u grant_us=%lld\n".as_ptr(),
                    u32::from(wire),
                    grant / 1000,
                );
                os::fflush(os::stdout);
                trace!(
                    p,
                    c"ft2_length_confirmed",
                    c",\"tx_wire\":%u,\"rx_wire\":%u,\"grant_ns\":%lld,\"staged\":%d",
                    u32::from(wire),
                    u32::from(proposed.first_pdu_max),
                    grant,
                    i32::from(staged)
                );
            }
        }
        Ok(())
    }
}

pub(super) unsafe fn pl_t_connection(
    p: *mut a::pl_t_app,
    rolling: Option<&mut RollingFastlock>,
) -> i32 {
    unsafe {
        if (*p).link.is_null() {
            match prepare_link(p, false) {
                Ok(link) => (*p).link = link,
                Err(admission) => {
                    (*p).reason = e::sle_reply_admission_name(admission);
                    return -1;
                }
            }
        }
        let result = run_connection(p, rolling);
        (*p).link = ptr::null_mut();
        result
    }
}

unsafe fn run_connection(p: *mut a::pl_t_app, mut rolling: Option<&mut RollingFastlock>) -> i32 {
    unsafe {
        let opt = (&raw const a::pl_t_options_value).read();
        let direct = direct_ft2(&opt);
        let l = (*p).link.cast::<e::sle_link_t>();
        let mut s = (*l).s;
        if opt.observe_event >= 0 {
            let mut ev = e::sle_conn_event_t::default();
            e::sle_conn_event(&s, opt.observe_event as u32, &mut ev);
            let until_us = (ns(ev.t_ns, FS) - pl_t_now(p)) / 4;
            os::printf(
                c"observer_plan k=%u mhz=%d seed=%u lid=%06x crc=%06x until_us=%lld\n".as_ptr(),
                opt.observe_event as u32,
                ev.mhz,
                u32::from(ev.white_seed),
                (*p).txi.first_lid,
                (*p).txi.first_crc_init & 0xffffff,
                until_us,
            );
            os::fflush(os::stdout);
        }
        let mut cfg = e::sle_link_configuration::default();
        e::sle_link_get_configuration(l, &mut cfg);
        if opt.phy_instant != 0 {
            e::sle_link_enable_phy_indications(l, 0, 0);
            (*l).phy_instant_capable = 1;
        } else if opt.live_phy != 0 {
            match crate::pl_radio::reconfig_capable((*(*p).r).fd) {
                Ok(caps) => {
                    e::sle_link_enable_phy_indications(
                        l,
                        i32::from(caps & pl::PL_IO_PHY_FT2_RX_MCS8_CAPABLE != 0),
                        i32::from(caps & pl::PL_IO_PHY_FT2_RX_NO_PILOT_CAPABLE != 0),
                    );
                }
                Err(rc) => {
                    pl_t_fail(p, c"phy_update_capability".as_ptr(), rc);
                    return -1;
                }
            }
        }
        if opt.fixed_16m != 0 || cfg.profile.first_bw != 0 || cfg.profile.first_frame_type == 1 {
            let mut ev = e::sle_conn_event_t::default();
            e::sle_conn_event(&s, 0, &mut ev);
            if pl_t_ensure(
                p,
                ev.mhz,
                ev.white_seed.into(),
                1,
                cfg.profile.first_lid,
                cfg.profile.first_crc_init,
            ) != 0
            {
                return -1;
            }
        }
        (*p).peer_clock = Default::default();
        (*p).peer_tracking = 0;
        (*p).peer_bound = (ns(i64::from(s.period_slots) * s.slot_ns, FS) / 2 - HALF).max(HALF);
        e::sle_sdu_rx_init((&raw mut (*p).sdu).cast(), e::SLE_SDU_MAX as usize);
        if opt.plain_terminal != 0 || opt.secure_terminal != 0 {
            e::terminal_ssap_server_init((&raw mut (*p).ssap).cast(), 520);
            (*p).ssap.allow_plaintext = opt.plain_terminal;
            if opt.secure_terminal != 0
                && e::terminal_runtime_bind(
                    (&raw mut (*p).pairing).cast(),
                    (*p).peer.as_ptr(),
                    s.sync32,
                ) != 0
            {
                (*p).reason = c"pair_bind".as_ptr();
                return -1;
            }
            if opt.secure_terminal != 0 && (opt.connection_format == 1 || opt.fixed_16m != 0) {
                (*p).pairing.pair.cfg.t_first =
                    u8::from(cfg.order == e::sle_link_order_t_SLE_LINK_FIRST);
            }
            os::printf(
                c"CONNECTED %s lid=%06x crc=%u\n".as_ptr(),
                if opt.secure_terminal != 0 {
                    c"pairing"
                } else {
                    c"plaintext"
                }
                .as_ptr(),
                s.lid,
                (*p).txi.first_crc_init,
            );
            os::fflush(os::stdout);
        }
        if opt.events != 0 {
            if cfg.order != e::sle_link_order_t_SLE_LINK_FIRST {
                (*p).reason = c"events_require_t_first".as_ptr();
                return -1;
            }
        } else if opt.event0_19b != 0 {
            let pdu = [
                0x88, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
            ];
            if cfg.order != e::sle_link_order_t_SLE_LINK_FIRST
                || pl_t_queue_pdu(p, pdu.as_ptr(), pdu.len()) != 0
            {
                (*p).reason = c"event0_probe_profile".as_ptr();
                return -1;
            }
        } else {
            let mut q = [0; e::SLE_CMTC_REQ_SDU_LEN as usize + 2];
            let mut n = 0;
            if e::sle_cmtc_capability_request(0, q.as_mut_ptr().add(2), q.len() - 2, &mut n) != 0 {
                (*p).reason = c"cmtc_failed".as_ptr();
                return -1;
            }
            q[0] = ((n & 0x1f) << 3) as u8;
            q[1] = ((n >> 5) & 0x3f) as u8;
            if pl_t_queue_pdu(p, q.as_ptr(), n + 2) != 0 {
                (*p).reason = c"cmtc_failed".as_ptr();
                return -1;
            }
        }
        let ifs = ns(s.intra_gap_ns, FS);
        let slot = ns(s.slot_ns, FS);
        let comp =
            PRE - crate::pl_connection_rate::wave_sync(
                (*(*p).r).connection_bw,
                (*(*p).r).connection_format,
            ) - (*p).cal.offset;
        if opt.events != 0 {
            (*p).connection_ns = mono();
            (*p).period_ns = i64::from(s.period_slots) * s.slot_ns;
            (*p).quiet = 1;
        }
        trace!(p,c"connection_begin",c",\"t0_sample\":%lld,\"lid\":%u,\"crc_init\":%u,\"period_slots\":%u,\"slot\":%lld,\"ifs\":%lld,\"pre\":%lld,\"comp\":%lld,\"timeout_ms\":%u",ns(s.t0_ns,FS),s.lid,(*p).txi.first_crc_init,s.period_slots,slot,ifs,PRE,comp,s.timeout_ms);
        if !(0..=4096).contains(&ifs) || !(100..=0xffffffff).contains(&slot) || PRE > 4096 {
            (*p).reason = c"reply_timing_unsupported".as_ptr();
            return -1;
        }
        // The initial FT1 hop still uses ordinary LO tuning. Bind the connected
        // context now so FRAME loading can reuse it without a late session bind.
        let initial_ft1 = rolling.is_some()
            && opt.fixed_16m != 0
            && cfg.order == e::sle_link_order_t_SLE_LINK_SECOND
            && cfg.profile.first_bw == 0
            && cfg.profile.first_frame_type == 0;
        if direct || initial_ft1 {
            let radio = &mut *(*p).r.cast::<pl::sle_radio_pl_io>();
            let mut first = e::sle_conn_event_t::default();
            e::sle_conn_event(&s, 0, &mut first);
            let request = pl::pl_io_phy_tx_load {
                epoch: radio.epoch,
                flags: pl::PL_IO_PHY_TX_CONNECT,
                lid: cfg.profile.first_lid,
                crc_init: cfg.profile.first_crc_init & 0xffffff,
                seed: u32::from(first.white_seed),
                ..Default::default()
            };
            radio.io_backend.ifs_samples = ifs as u32;
            radio.io_backend.slot_samples = slot as u32;
            let rc = crate::pl_objects::sle_io_context(radio.fd, &mut radio.io_backend, &request);
            if rc != 0 {
                let stage = if direct {
                    c"direct_ft2_context"
                } else {
                    c"first_ft1_context"
                };
                pl_t_fail(p, stage.as_ptr(), rc);
                return -1;
            }
        }
        let mut deadline = mono() + i64::from(opt.connect_seconds) * 1_000_000_000;
        let mut result = -1;
        (*p).last_sent = 0;
        // Out.data may borrow these records until the end of this iteration.
        let mut seen = [e::sle_found_frame_t::default(); 4];
        let mut first_peer = e::sle_frame_t::default();
        let mut rejoining = false;
        let mut reservation = None;
        let mut first_protected = None;
        let mut sealed_before = 0;
        let mut length_request = None;
        while pl_t_live(p) != 0 {
            if mono() > deadline {
                (*p).reason = c"connect_time_budget".as_ptr();
                break;
            }
            // Wait for an applied period, never a proposed one. Once the
            // request has gone out, finish it under the actual grant.
            if opt.ft2_tx_wire != 0
                && (length_request.is_some()
                    || opt.ft2_tx_after_slots == 0
                    || (*l).s.period_slots == u32::from(opt.ft2_tx_after_slots))
                && let Err(why) = negotiate_tx_length(p, opt.ft2_tx_wire, &mut length_request)
            {
                (*p).reason = why.as_ptr();
                break;
            }
            if opt.events != 0 && e::sle_link_idle(l) != 0 {
                let mut pdu = [0; 19];
                pl_t_event_payload(pdu.as_mut_ptr(), (*p).n_fresh);
                if pl_t_queue_pdu(p, pdu.as_ptr(), pdu.len()) != 0 {
                    (*p).reason = c"events_queue".as_ptr();
                    break;
                }
                (*p).n_fresh += 1;
            }
            let mut first_new = None;
            if opt.phy_instant != 0 {
                if reservation.is_none() && (*l).phy_pending != 0 {
                    if rolling.as_deref().is_some_and(RollingFastlock::active) {
                        // The initial upgrade precedes pin ownership. A
                        // subsequent PHY transition needs a joint retune fence.
                        (*p).reason = c"rolling_fastlock_phy_reconfiguration".as_ptr();
                        break;
                    }
                    match arm_timed_phy(p, &*l.cast::<sle_controller::link::Link>(), opt.recover_us)
                    {
                        Ok(booked) => {
                            (*p).phy_anchor_frozen = 1;
                            reservation = Some(booked);
                        }
                        Err(rc) => {
                            pl_t_fail(p, c"phy_instant_arm".as_ptr(), rc);
                            break;
                        }
                    }
                }
                if reservation
                    .as_ref()
                    .is_some_and(|q| q.target_k == (*l).last_k + 1)
                {
                    let booked = reservation.as_ref().unwrap();
                    timed_phy_evidence(
                        p,
                        l,
                        c"phy_instant_last_old",
                        (*l).last_k,
                        booked.request.id,
                        sealed_before,
                    );
                    if let Err(rc) = confirm_timed_phy(p, booked) {
                        pl_t_fail(p, c"phy_instant_confirm".as_ptr(), rc);
                        break;
                    }
                    (*p).phy_anchor_frozen = 0;
                    first_new = reservation.take();
                }
            }
            let awaiting_initial_phy = opt.live_phy != 0 && (*(*p).r).io_backend.sample_scale <= 1;
            if opt.secure_terminal != 0
                && !awaiting_initial_phy
                && pl_t_secure_pre_event(p, l.cast()) != 0
            {
                (*p).reason = c"pair_pre_event".as_ptr();
                break;
            }
            let mut plan = e::sle_link_tx_t::default();
            if e::sle_link_event_prepare(l, 0, 0, &mut plan) != 0 {
                (*p).reason = if e::sle_link_down_reason(l) == e::SLE_LINK_REASON_TIMEOUT as u8 {
                    c"supervision_timeout"
                } else {
                    c"link_down"
                }
                .as_ptr();
                break;
            }
            e::sle_link_get_configuration(l, &mut cfg);
            e::sle_link_get_schedule(l, &mut s);
            if plan.apply[..plan.n_apply as usize]
                .iter()
                .any(|change| change.what == 1)
            {
                let period = i64::from(s.period_slots) * s.slot_ns;
                (*p).peer_bound = (ns(period, FS) / 2 - HALF).max(HALF);
                (*p).period_ns = period;
                (*p).txi = (&raw const cfg.profile)
                    .cast::<a::sle_tx_indication_t>()
                    .read();
            }
            let apply_phy = plan.apply[..plan.n_apply as usize]
                .iter()
                .any(|change| change.what == 3);
            if opt.phy_instant != 0 && (apply_phy || first_new.is_some()) {
                if !apply_phy
                    || first_new.as_ref().is_none_or(|q| {
                        q.target_k != plan.k || q.request.schedule_gen != plan.config_generation
                    })
                {
                    (*p).reason = c"phy_instant_event_identity".as_ptr();
                    break;
                }
                (*p).txi = (&raw const cfg.profile)
                    .cast::<a::sle_tx_indication_t>()
                    .read();
                if let Some(id) = first_protected.replace(first_new.as_ref().unwrap().request.id) {
                    trace!(p, c"phy_instant_protected_missing", c",\"id\":%llu", id);
                }
            } else if apply_phy {
                let profile = &cfg.profile;
                let mode = crate::pl_radio::a2_mode(
                    profile.first_frame_type,
                    profile.first_bw,
                    profile.second_pilot == 0,
                )
                .unwrap();
                let mode = mode
                    | pl::PL_IO_PHY_LINK_CONNECT
                    | if profile.first_frame_type == 1 && profile.first_pilot == 3 {
                        pl::PL_IO_PHY_FT2_RX_NO_PILOT
                    } else {
                        0
                    };
                let seed = u32::from(plan.ev.white_seed);
                let crc = profile.first_crc_init & 0xffffff;
                let radio = (*p).r.cast::<pl::sle_radio_pl_io>();
                let rc = if (*radio).io_backend.sample_scale <= 1 {
                    if opt.secure_terminal != 0 && (*radio).io_backend.lmac_current != 0 {
                        pl_t_fail(p, c"phy_update_pending_tx".as_ptr(), -(pl::EBUSY as i32));
                        break;
                    }
                    if let Err(rc) = crate::pl_connection_rate::prepare(&mut *radio) {
                        pl_t_fail(p, c"phy_update_sample_rate".as_ptr(), rc);
                        break;
                    }
                    // The AD9361 clock change can exceed the age of the last self witness.
                    // Recalibrate on the 16 MS/s access path before watching the next event.
                    if pl_t_calibrate(p) != 0 {
                        break;
                    }
                    (*radio).connection_format = profile.first_frame_type;
                    (*radio).connection_bw = profile.first_bw;
                    (*radio).ft2_pilot4 = u8::from(profile.second_pilot == 0);
                    rejoining = true;
                    crate::pl_radio::start(radio, seed, mode, profile.first_lid, crc)
                } else {
                    crate::pl_radio::reconfigure_radio(
                        radio,
                        seed,
                        mode,
                        profile.first_lid,
                        crc,
                        opt.secure_terminal != 0,
                    )
                };
                if rc == 0 && rejoining {
                    (*l).phy_indications = 0;
                    (*radio).io_backend.initial_sn = (*l).arq.tx_sn;
                    (*radio).io_backend.initial_nesn = (*l).arq.rx_nesn;
                    if opt.secure_terminal != 0 {
                        (*radio).io_backend.initial_rx_counter = (*p).pairing.pair.rx_next;
                        (*radio).io_backend.initial_tx_counter = (*p).pairing.pair.tx_next;
                    }
                }
                if rc != 0 {
                    pl_t_fail(p, c"phy_update_reconfig".as_ptr(), rc);
                    break;
                }
                // The first security session uses the sync word of the active PHY.
                if opt.secure_terminal != 0
                    && (*p).pairing.pair.state
                        == sle_crypto::pairing_abi::terminal_pair_t_state_TERMINAL_T_READY
                {
                    (*p).pairing.pair.cfg.sync_low32 = s.sync32;
                }
                (*p).txi = (&raw const cfg.profile)
                    .cast::<a::sle_tx_indication_t>()
                    .read();
                (*(*p).r).rate_trace = Default::default();
                (*(*p).r).rate_cal_pending = 1;
                let b = &(*(*p).r).io_backend;
                trace!(p,c"phy_update_applied",c",\"k\":%lld,\"slot\":%u,\"instant\":%u,\"format\":%u,\"bw\":%u,\"pilot\":%u,\"second_pilot\":%u,\"session_id\":%llu,\"context_id\":%llu,\"security_id\":%llu,\"tx_counter\":%llu,\"rx_counter\":%llu",plan.k,plan.ev.slot,(*l).phy_instant,u32::from(profile.first_frame_type),u32::from(profile.first_bw),u32::from(profile.first_pilot),u32::from(profile.second_pilot),b.session,b.context,u64::from_le(b.security.id),(*p).pairing.pair.tx_next,(*p).pairing.pair.rx_next);
            }
            if opt.events != 0 && a::pl_t_event_begin(p, (&raw const plan).cast()).is_null() {
                (*p).reason = c"events_nonconsecutive".as_ptr();
                break;
            }
            let ifs = ns(s.intra_gap_ns, FS);
            let slot = ns(s.slot_ns, FS);
            let (mut rd, mut td) = (
                e::sle_link_direction_t::default(),
                e::sle_link_direction_t::default(),
            );
            e::sle_link_direction(l, 0, &mut rd);
            e::sle_link_direction(l, 1, &mut td);
            (*p).ft2.planned += u32::from(td.pdu_max > 255);
            let sync = ns(plan.ev.t_ns, FS);
            let prepare_at = sync - us(i64::from(opt.recover_us));
            if rejoining {
                if pl_t_now(p) >= prepare_at {
                    let mut out = e::sle_link_rx_out_t::default();
                    no_rx(l, &mut out);
                    continue;
                }
                rejoining = false;
                trace!(p, c"phy_update_rejoined", c",\"k\":%lld", plan.k);
            }
            let prefetch = opt.secure_terminal != 0
                && cfg.order != e::sle_link_order_t_SLE_LINK_FIRST
                && cfg.profile.second_frame_type == 1
                && (*p).terminal_ready != 0
                && crate::pl_terminal_fastlock::pair_ready(p);
            let late_input = prefetch && opt.binary_stdin != 0;
            if !late_input
                && (opt.plain_terminal != 0 || opt.secure_terminal != 0)
                && !pl_t_queue_sdu_fragment(p, prefetch)
            {
                break;
            }
            let ft2_ready = cfg.profile.first_frame_type == 1
                && cfg.profile.second_frame_type == 1
                && cfg.profile.first_bw == 2
                && cfg.profile.second_bw == 2;
            // For an in-link PHY update, the driver and PL fence timed recall
            // until the first EVENT on the new PHY is accepted.
            let mut fastlock = rolling.as_deref_mut().filter(|r| {
                direct
                    || r.active()
                    || ((*p).terminal_ready != 0
                        && (opt.phy_instant == 0
                            || (ft2_ready && !apply_phy && reservation.is_none())))
            });
            if let Some(cache) = fastlock.as_deref_mut() {
                let radio = &mut *(*p).r.cast::<pl::sle_radio_pl_io>();
                let link = &*l.cast::<sle_controller::link::Link>();
                if cfg.order == e::sle_link_order_t_SLE_LINK_FIRST
                    || (!ft2_ready
                        && (cfg.profile.first_bw != 0 || cfg.profile.first_frame_type != 0))
                    || (!direct && !crate::pl_terminal_fastlock::pair_ready(p))
                {
                    (*p).reason = c"rolling_fastlock_profile".as_ptr();
                    break;
                }
                let handoff = !direct && ft2_ready && !cache.active();
                let arm_k = if handoff {
                    if radio.rate_cal_pending == 0 && (*p).cal.valid != 0 {
                        crate::pl_terminal_fastlock::ft2_handoff_event(
                            link,
                            plan.k,
                            (*p).cal.last_sample,
                        )
                    } else {
                        None
                    }
                } else {
                    Some(plan.k)
                };
                if let Some(k) = arm_k {
                    let armed = match cache.arm(radio, link, k, opt.observe_event >= 0) {
                        Ok(armed) => armed,
                        Err(rc) => {
                            pl_t_fail(p, c"rolling_fastlock_arm".as_ptr(), rc);
                            break;
                        }
                    };
                    if (handoff && armed) || (!handoff && !armed) {
                        // Once the next recall owns the radio, do not submit
                        // an ordinary EVENT for the one handoff event.
                        let mut out = e::sle_link_rx_out_t::default();
                        no_rx(l, &mut out);
                        (*p).last_sent = 0;
                        if handoff {
                            trace!(
                                p,
                                c"rolling_fastlock_handoff",
                                c",\"k\":%lld,\"next\":%lld",
                                plan.k,
                                k
                            );
                        } else {
                            (*p).ft2.missed_arm += u32::from(td.pdu_max > 255);
                            trace!(
                                p,
                                c"rolling_fastlock_missed",
                                c",\"k\":%lld,\"stage\":\"arm\"",
                                plan.k
                            );
                        }
                        continue;
                    }
                }
                if handoff {
                    fastlock = None;
                }
            }
            let prepare_at = if let Some(cache) = fastlock.as_ref()
                && ft2_ready
            {
                match cache.ready_sample(&*(*p).r.cast()) {
                    Ok(sample) => sample,
                    Err(rc) => {
                        pl_t_fail(p, c"rolling_fastlock_ready_sample".as_ptr(), rc);
                        break;
                    }
                }
            } else {
                prepare_at
            };
            let mut prepare_started = None;
            if opt.preload_frame != 0 && late_input && ft2_ready && fastlock.is_some() {
                if pl_t_live(p) == 0 {
                    break;
                }
                if (*(*p).r).io_backend.cached_reply_active != 0
                    && let Some(cache) = fastlock.as_deref_mut()
                {
                    prepare_started = Some(pl_t_now(p));
                    if (*p).err != 0 {
                        break;
                    }
                    // Reserve the unused slot before sealing DATA. The previous
                    // selection and all queued hops remain pinned until READY.
                    if let Err(rc) = cache.prestage(
                        &*(*p).r.cast::<pl::sle_radio_pl_io>(),
                        &*l.cast::<sle_controller::link::Link>(),
                        plan.k,
                    ) {
                        pl_t_fail(p, c"rolling_fastlock_prestage".as_ptr(), rc);
                        break;
                    }
                }
                if let Err(rc) = preload_data(p, l, &plan, u32::from(rd.pdu_max), prepare_at) {
                    pl_t_fail(p, c"preload_data".as_ptr(), rc);
                    break;
                }
            }
            // The startup ensure already tuned both LOs and started A2. Submit
            // immediately on this hop; the PL still owns the timed RX window.
            let prepared = initial_ft1 && plan.k == 0 && fastlock.is_none();
            let Some(observed) = wait_until_sample(p, if prepared { 0 } else { prepare_at }) else {
                break;
            };
            // A sealed alternate or an unsent primary cannot take another
            // offer here. Service stdin at retirement. The final submit still
            // samples the hardware clock after loading and validating frames.
            let backend = &(*(*p).r).io_backend;
            let primary = backend.lmac_current != 0 && (*l).arq.has_cur != 0 && (*l).cur_sent == 0;
            let current =
                if prepared || (prepare_started.is_some() && (backend.lmac_next != 0 || primary)) {
                    observed
                } else {
                    if late_input && !pl_t_queue_sdu_fragment(p, prefetch) {
                        break;
                    }
                    pl_t_now(p)
                };
            if pl_t_live(p) == 0 {
                break;
            }
            if e::radio_cal_fresh((&raw const (*p).cal).cast(), current, i64::from(a::CAL_TTL)) == 0
            {
                trace!(
                    p,
                    c"calibration_expired",
                    c",\"k\":%lld,\"sample\":%lld,\"last_witness\":%lld,\"fastlock\":%i",
                    plan.k,
                    current,
                    (*p).cal.last_sample,
                    i32::from(fastlock.is_some())
                );
                (*p).reason = c"calibration_expired".as_ptr();
                break;
            }
            if !(*p).active.is_null() {
                (*(*p).active).prepare_ns = mono();
            }
            let recall = if let Some(cache) = fastlock.as_deref_mut() {
                match cache.ready(&mut *(*p).r.cast::<pl::sle_radio_pl_io>()) {
                    Ok(Some(receipt)) => Some(receipt),
                    Ok(None) => {
                        (*p).ft2.missed_ready += u32::from(td.pdu_max > 255);
                        let mut out = e::sle_link_rx_out_t::default();
                        no_rx(l, &mut out);
                        (*p).last_sent = 0;
                        trace!(
                            p,
                            c"rolling_fastlock_missed", c",\"k\":%lld,\"stage\":\"ready\"", plan.k
                        );
                        continue;
                    }
                    Err(rc) => {
                        pl_t_fail(p, c"rolling_fastlock_ready".as_ptr(), rc);
                        break;
                    }
                }
            } else {
                if !prepared
                    && pl_t_ensure(
                        p,
                        plan.ev.mhz,
                        i32::from(plan.ev.white_seed),
                        1,
                        rd.lid,
                        rd.crc_init,
                    ) != 0
                {
                    break;
                }
                None
            };
            let mut out = e::sle_link_rx_out_t::default();
            if opt.phy_instant != 0 {
                (*p).phy_event_receipt = Default::default();
                (*p).phy_peer_receipt = Default::default();
                sealed_before = (*(*p).r).io_backend.lmac_current;
            }
            let completed = if cfg.order == e::sle_link_order_t_SLE_LINK_FIRST {
                (pl_t_first_event(p, l, &mut plan, &mut first_peer, &mut out) == 0).then_some(true)
            } else {
                second_event(
                    p,
                    l,
                    &plan,
                    &rd,
                    &td,
                    current,
                    ifs,
                    slot,
                    &mut seen,
                    &mut out,
                    recall.as_ref(),
                    prepare_started,
                    fastlock.as_deref_mut(),
                )
                .ok()
            };
            // Drain the background IIO transaction on every exit from
            // second_event, before releasing the reservation or restoring LO.
            if let Some(cache) = fastlock.as_deref_mut()
                && let Err(rc) =
                    cache.finish_prestage((*(*p).r).fd, completed.is_some() && pl_t_live(p) != 0)
            {
                pl_t_fail(p, c"rolling_fastlock_finish".as_ptr(), rc);
                break;
            }
            if let (Some(cache), Some(receipt)) = (fastlock, recall)
                && completed.is_some()
            {
                if let Err(rc) = cache.retire(&*(*p).r.cast::<pl::sle_radio_pl_io>(), &receipt) {
                    pl_t_fail(p, c"rolling_fastlock_retire".as_ptr(), rc);
                    break;
                }
                trace!(p, c"rolling_fastlock_event",
                    c",\"k\":%lld,\"mhz\":%d,\"apply\":%llu,\"ready\":%llu,\"slot\":%u,\"ref\":%llu,\"prestage_install_ns\":%llu,\"prestage_wait_ns\":%llu,\"queued_sdu\":%u",
                    plan.k, plan.ev.mhz, receipt.first_sample, receipt.last_sample,
                    receipt.rx_slot, receipt.command_id, cache.prestage_install_ns, cache.prestage_wait_ns,
                    crate::terminal::terminal_sdu_queue_count((&raw const (*p).terminal_tx).cast()) as u32);
            }
            if let Some(q) = first_new {
                timed_phy_evidence(
                    p,
                    l,
                    c"phy_instant_first_new",
                    plan.k,
                    q.request.id,
                    sealed_before,
                );
                if (*p).phy_event_receipt.present == 0 && (*p).reason.is_null() {
                    (*p).reason = c"phy_instant_first_event_missing".as_ptr();
                    break;
                }
            }
            if let Some(id) = first_protected {
                let rx = &(*p).phy_peer_receipt;
                if completed == Some(true)
                    && rx.present != 0
                    && rx.length != 0
                    && u32::from(rx.mic) == pl::SLIO_CHECK_PASS
                {
                    timed_phy_evidence(
                        p,
                        l,
                        c"phy_instant_first_protected",
                        plan.k,
                        id,
                        sealed_before,
                    );
                    first_protected = None;
                }
            }
            let Some(completed) = completed else { break };
            if opt.plain_terminal != 0 || opt.secure_terminal != 0 {
                let ctrl = out.ctrl;
                if matches!(ctrl.opcode, 0xe | 0xf) && ctrl.len == 8 && ctrl.declared_len == 8 {
                    let len = ctrl.peer.length;
                    trace!(p,c"terminal_data_length",c",\"k\":%lld,\"peer_rx_bytes\":%u,\"peer_rx_time_us\":%u,\"peer_tx_bytes\":%u,\"peer_tx_time_us\":%u",plan.k,u32::from(len.rx_bytes),u32::from(len.rx_time_us),u32::from(len.tx_bytes),u32::from(len.tx_time_us));
                }
                pl_t_terminal_poll(p);
            }
            if !completed {
                continue;
            }
            if opt.events != 0 {
                if e::sle_link_is_down(l) != 0 {
                    (*p).reason = c"events_link_down".as_ptr();
                    break;
                }
                if (*p).n_started == opt.events as u32 {
                    result = if (*p).events == opt.events as u32
                        && (*p).played + (*p).skipped == opt.events as u32
                        && (*(*p).active).complete != 0
                    {
                        0
                    } else {
                        -1
                    };
                    (*p).reason = if result == 0 {
                        c"events_sustained_complete"
                    } else {
                        c"events_incomplete"
                    }
                    .as_ptr();
                    break;
                }
                continue;
            }
            if opt.event0_19b != 0 {
                result = if plan.k == 0 && (*p).played == 1 && out.acked != 0 && (*p).valid == 1 {
                    0
                } else {
                    -1
                };
                (*p).reason = if result == 0 {
                    c"event0_19b_acked"
                } else {
                    c"event0_19b_failed"
                }
                .as_ptr();
                break;
            }
            if out.deliver != 0
                && u32::from(out.ptype) == e::SLE_PTYPE_DATA
                && out.len != 0
                && e::sle_sdu_rx_feed(
                    (&raw mut (*p).sdu).cast(),
                    out.data,
                    out.len as usize,
                    Some(pl_t_on_sdu),
                    p.cast(),
                ) != 0
            {
                (*p).reason = c"sdu_reassembly".as_ptr();
                break;
            }
            // An explicit live stream renews only on a real ACK in the
            // negotiated protected session. EOF, STOP, calibration, radio
            // timeouts and supervision remain independent of this watchdog.
            if opt.stream_until_stop != 0
                && out.acked != 0
                && (*p).terminal_ready != 0
                && (*l).reply_profile.second_pdu_max > 255
                && crate::pl_terminal_fastlock::pair_ready(p)
            {
                let now = mono();
                deadline = now + i64::from(opt.connect_seconds) * 1_000_000_000;
                (*p).deadline_ns = now + i64::from(opt.seconds) * 1_000_000_000;
            }
            if out.deliver != 0 || out.acked != 0 {
                trace!(
                    p,
                    c"link_event",
                    c",\"k\":%lld,\"deliver\":%u,\"acked\":%u,\"ptype\":%u,\"len\":%u",
                    plan.k,
                    u32::from(out.deliver),
                    u32::from(out.acked),
                    u32::from(out.ptype),
                    u32::from(out.len)
                );
            }
            if e::sle_link_is_down(l) != 0 {
                (*p).reason = c"peer_disconnect_or_bad_control".as_ptr();
                break;
            }
            if !(*p).reason.is_null() {
                break;
            }
            e::sle_link_get_schedule(l, &mut s);
            let mut metrics = e::sle_link_metrics::default();
            e::sle_link_get_metrics(l, &mut metrics);
            if opt.plain_terminal == 0
                && opt.secure_terminal == 0
                && (*p).valid > 1
                && metrics.n_ack != 0
                && metrics.n_deliver != 0
                && e::radio_maintained(
                    (*p).first_peer_ns,
                    (*p).last_peer_ns,
                    samples(pl_t_now(p), FS),
                    i64::from(opt.hold_seconds) * 1_000_000_000,
                    i64::from(s.timeout_ms) * 1_000_000,
                    100_000_000,
                ) != 0
            {
                (*p).reason = c"connection_maintained".as_ptr();
                result = 0;
                break;
            }
        }
        if (opt.plain_terminal != 0 || opt.secure_terminal != 0)
            && !(*p).reason.is_null()
            && CStr::from_ptr((*p).reason) == c"terminal_user_stop"
        {
            result = if opt.secure_terminal == 0
                || e::terminal_runtime_encrypted((&raw const (*p).pairing).cast()) != 0
            {
                0
            } else {
                -1
            };
        }
        if result == 0 && (*(*p).r).rate_cal_pending != 0 {
            result = -1;
            (*p).reason = c"connection_phy_cal_unconfirmed".as_ptr();
        }
        if let Some(q) = reservation {
            let fd = (*(*p).r).fd;
            match crate::pl_radio::phy_instant_read(fd, q.request, pl::SLIO_PHY_INSTANT_CANCEL) {
                Ok(receipt) => trace!(
                    p,
                    c"phy_instant_stop",
                    c",\"id\":%llu,\"generation\":%u,\"state\":%u",
                    receipt.id,
                    receipt.generation,
                    receipt.state
                ),
                Err(rc) => trace!(
                    p,
                    c"phy_instant_stop",
                    c",\"id\":%llu,\"generation\":%u,\"error\":%d",
                    q.request.id,
                    q.request.generation,
                    rc
                ),
            }
        }
        if let Some(id) = first_protected {
            trace!(p, c"phy_instant_protected_missing", c",\"id\":%llu", id);
        }
        // An input stop or a calibration failure can precede second_event.
        if let Some(cache) = rolling.as_deref_mut()
            && let Err(rc) = cache.finish_prestage((*(*p).r).fd, false)
        {
            pl_t_fail(p, c"rolling_fastlock_abort".as_ptr(), rc);
            result = -1;
        }
        e::sle_link_event_cancel(l);
        // The terminal process owns the Fastlock STOP fence and LO restore.
        if !rolling.as_deref().is_some_and(RollingFastlock::active) {
            let stop = sle_radio_pl_io_stop((*p).r.cast());
            if stop != 0 {
                pl_t_fail(p, c"connection_stop".as_ptr(), stop);
                result = -1;
            }
        }
        (*p).quiet = 0;
        // Report even with JSON disabled, outside the receive/retry path.
        if opt.discard_log != 0 && opt.events == 0 && (*p).connection_ns != 0 {
            os::fprintf(
                os::stderr,
                c"first_event_accepted k=0 first_setup_us=%.3f\n".as_ptr(),
                ((*p).connection_ns - (*p).accepted_ns) as f64 / 1000.0,
            );
        }
        let mut m = e::sle_link_metrics::default();
        e::sle_link_get_metrics(l, &mut m);
        trace!(p,c"connection_end",c",\"result\":%d,\"events\":%u,\"valid\":%u,\"played\":%u,\"flipped\":%u,\"silent_mismatch\":%u,\"expired\":%u,\"prepare_late\":%u,\"self_witness\":%u,\"self_missing\":%u,\"n_tx\":%u,\"n_retx\":%u,\"n_ack\":%u,\"n_deliver\":%u,\"n_dup\":%u,\"n_badbody\":%u,\"cmtc_peer_rsp\":%d,\"span_ns\":%lld",result,(*p).events,(*p).valid,(*p).played,(*p).flipped,(*p).silent_mismatch,(*p).expired,(*p).prepare_late,(*p).self_witness,(*p).self_missing,m.n_tx,m.n_retx,m.n_ack,m.n_deliver,m.n_dup,m.n_badbody,(*p).cmtc_peer_rsp,(*p).last_peer_ns-(*p).first_peer_ns);
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ft2_losses_are_adjacent_only_on_consecutive_scheduled_events() {
        let mut stats = a::pl_t_ft2_stats::default();
        record_no_rx(&mut stats, 0);
        record_no_rx(&mut stats, 1);
        record_no_rx(&mut stats, 3);
        assert_eq!((stats.no_rx, stats.consecutive_no_rx), (3, 1));
        assert_eq!((stats.no_rx_run, stats.max_no_rx_run), (1, 2));
        stats.after_calibration = 5;
        record_late(&mut stats, 5, pl::SLE_PL_IO_EVENT_GUARD, true, false);
        record_late(
            &mut stats,
            6,
            crate::pl_terminal_fastlock::CACHED_FIRE_GUARD,
            true,
            true,
        );
        assert_eq!((stats.missed_lead, stats.missed_after_calibration), (2, 1));
        assert_eq!(
            (
                stats.missed_full_guard,
                stats.late_primary,
                stats.late_alternate
            ),
            (1, 1, 1)
        );
    }

    #[test]
    fn short_ft2_refresh_keeps_sixteen_full_periods_and_a_grant() {
        let mut link: sle_controller::link::Link = unsafe { core::mem::zeroed() };
        link.s.slot_ns = sle_controller::clock::BASE_SLOT_NS;
        link.reply_profile.first_pdu_max = 31;
        link.reply_profile.second_pdu_max = 1524;
        link.reply_profile.first_max_time_offset = 1;
        link.reply_profile.second_max_time_offset = 18;
        let mut stats = a::pl_t_ft2_stats::default();
        let witness = us(20_000);
        for period in 40..=42 {
            link.s.period_slots = period;
            let limit = witness + i64::from(a::CAL_TTL) - us(16 * i64::from(period) * 125 + 2625);
            assert!(!allow_ft2_offer(
                &link,
                &stats,
                witness,
                limit - 1,
                false,
                false
            ));
            assert!(allow_ft2_offer(
                &link,
                &stats,
                witness,
                limit - 1,
                false,
                true
            ));
            assert!(!allow_ft2_offer(&link, &stats, witness, limit, false, true));
            assert!(!allow_ft2_offer(
                &link,
                &stats,
                witness,
                witness - 1,
                false,
                true
            ));
        }
        let later = witness + us(140_000);
        link.s.period_slots = 43;
        assert!(!allow_ft2_offer(&link, &stats, witness, later, false, true));
        link.s.period_slots = 42;
        link.pend_map.active = 1;
        assert!(!allow_ft2_offer(&link, &stats, witness, later, false, true));
        link.pend_map.active = 0;
        stats.max_no_rx_run = 8;
        assert!(!allow_ft2_offer(&link, &stats, witness, later, false, true));
        assert!(allow_ft2_offer(&link, &stats, witness, later, true, true));
    }

    #[test]
    fn calibration_probe_at_43_slots_preserves_the_retry_margin() {
        let period = us(5_375);
        assert!(allow_data_lookahead(0, 23 * period, false));
        assert!(!allow_data_lookahead(0, 24 * period, false));
        assert!(allow_data_lookahead(0, 24 * period, true));
        assert!(26 * period < i64::from(a::CAL_TTL));
    }

    #[test]
    fn lookahead_leaves_time_for_an_empty_calibration_reply() {
        let witness = us(10_000);
        let half_lifetime = i64::from(a::CAL_TTL) / 2;
        for period_us in [12_500, 5_000] {
            let period = us(period_us);
            let probe = (0..)
                .map(|k| witness + k * period)
                .find(|&sample| !allow_data_lookahead(witness, sample, false))
                .unwrap();
            assert_eq!(probe - witness, half_lifetime);
            assert!(allow_data_lookahead(witness, probe, true));
            assert!(!allow_data_lookahead(witness, probe + period, false));
            assert!(probe + 2 * period < witness + i64::from(a::CAL_TTL));
            let new_witness = probe + period;
            assert!(allow_data_lookahead(
                new_witness,
                new_witness + period,
                false
            ));
        }
    }

    #[test]
    fn access_receipts_keep_the_first_window_and_original_no_rx_reason() {
        let mut diag = a::pl_t_access_diag::default();
        let mut backend = a::sle_io_backend::default();
        let mut plan = e::sle_link_tx_t::default();
        for i in 0..=diag.replies.len() {
            plan.k = 2 * i as i64;
            plan.ev.mhz = 2402 + i as i32;
            backend.event_id = 200 + i as u64;
            backend.terminal.status = pl::SLIO_FAILED;
            backend.terminal.reason = if i == 0 {
                pl::SLIO_REASON_NO_RX
            } else {
                pl::SLIO_REASON_PREPARE_LATE
            };
            record_access_reply(&mut diag, i, &plan, &backend);
        }
        let first = diag.replies[0];
        assert_eq!((first.k, first.id, first.mhz), (0, 200, 2402));
        assert_eq!(
            (first.status, first.reason),
            (pl::SLIO_FAILED, pl::SLIO_REASON_NO_RX)
        );
        let last = diag.replies[15];
        assert_eq!(
            (last.k, last.id, last.reason),
            (30, 215, pl::SLIO_REASON_PREPARE_LATE)
        );
    }

    #[test]
    fn silent_reply_consumes_only_the_confirmed_header_ack_of_this_event() {
        // A failed 1M FT2 body produced link_bits=3, ACK=1, no FRAME.
        let mut backend = a::sle_io_backend {
            event_id: 5,
            lmac_event: 5,
            lmac_valid: 1,
            lmac_bits: 3,
            lmac_ack: 1,
            ..Default::default()
        };
        let mut header = e::sle_found_frame_t {
            sample_index: 90,
            lmac_valid: 1,
            lmac_acked: 1,
            lmac_bits: 3,
            ..Default::default()
        };
        header.frame.crc12_ok = 1;
        let retained = core::slice::from_ref(&header);
        assert!(silent_acked_header(&backend, retained, 80..=90).is_some());
        assert!(silent_acked_header(&backend, retained, 80..=89).is_none());
        assert!(silent_acked_header(&backend, retained, 80..=100).is_some());
        assert!(silent_acked_header(&backend, retained, 100..=120).is_none());
        backend.event_id += 1;
        assert!(silent_acked_header(&backend, retained, 80..=100).is_none());
        backend.event_id = 5;
        backend.lmac_ack = 0;
        assert!(silent_acked_header(&backend, retained, 80..=100).is_none());
    }
}

#[cfg(test)]
mod phy_tests {
    use sle_controller::{
        access_policy, admission,
        clock::{self, Schedule},
        frame::FoundFrame,
        link::{Link, Rx, RxOutput, Tx},
        profile::TxIndication,
    };

    #[test]
    fn lookahead_advances_text_only_after_the_current_frame_is_acked() {
        let mut link = new_link(&native_access_profile(), true, 1);
        let text = "下一帧".as_bytes();
        assert_eq!(
            link.push(
                super::e::SLE_PTYPE_DATA as u8,
                text.as_ptr(),
                text.len() as u16
            ),
            0
        );
        let next = link.q[link.q_head as usize];
        link.arq.has_cur = 1;
        assert!(!link.promote_lmac_data(next));
        assert_eq!(link.q_len, 1);
        link.arq.has_cur = 0;
        assert!(link.promote_lmac_data(next));
        assert_eq!(link.q_len, 0);
        assert_eq!(link.cur.len as usize, text.len());
        assert_eq!(
            unsafe { core::slice::from_raw_parts(link.cur.data, text.len()) },
            text
        );
        assert!(!link.promote_lmac_data(next));
    }

    #[test]
    fn preloaded_primary_survives_a_missed_event_without_becoming_a_retry() {
        let profile = native_access_profile();
        let mut link = new_link(&profile, true, 1);
        link.compact_grants = [
            profile.first_max_time_offset,
            profile.second_max_time_offset,
        ];
        let first_event = prepare(&mut link);
        phy_indication(&mut link, FT2_4M, first_event.ev.slot + 200, 8);
        prepare(&mut link);
        link.reply_profile = link.long_tx_profile(1524, 0).unwrap();
        link.local_values();
        let data = [0x42; 32];
        assert_eq!(
            link.push(super::e::SLE_PTYPE_DATA as u8, data.as_ptr(), 32),
            0
        );
        assert!(super::stable_data_head(&link));
        let first = link.q[link.q_head as usize];
        let sn = link.arq.tx_sn;
        assert!(link.promote_lmac_data(first));
        assert!(!super::stable_data_head(&link));
        assert_eq!(link.enqueue_ctrl(&[0xc, 0, 2, 0, 0], false, 0), 0);
        link.on_rx(&Rx::default(), None, &mut RxOutput::default(), |_, _| false);
        prepare(&mut link);
        let mut tx = Tx::default();
        assert_eq!(link.lmac_second_prepare(&mut tx, |_, _| false), 0);
        assert_eq!(tx.data, data.as_ptr());
        assert_eq!((tx.sn, tx.retx, link.cur_sent, link.cq_len), (sn, 0, 0, 1));

        // A missed recall above predates selection. Now cancel after the
        // pairing layer has cached the offer, but before any DAC take.
        use sle_crypto::{pairing_abi, terminal_runtime_abi as runtime};
        let mut pair = runtime::terminal_runtime {
            bound: 1,
            ..Default::default()
        };
        pair.pair.state = pairing_abi::terminal_pair_t_state_TERMINAL_T_ENCRYPTED;
        pair.pair.tx_secure = 1;
        pair.pair.external_cipher = 1;
        for attempt in 0..2 {
            if attempt == 1 {
                link.event_cancel();
                prepare(&mut link);
                assert_eq!(link.lmac_second_prepare(&mut tx, |_, _| false), 0);
                assert_eq!((tx.sn, tx.retx, link.cur_sent, link.cq_len), (sn, 0, 0, 1));
            }
            let mut offer = runtime::sle_link_tx_t {
                data: tx.data,
                len: tx.len,
                ptype: tx.ptype,
                sn: tx.sn,
                ..Default::default()
            };
            assert_eq!(
                unsafe { crate::pair_runtime::terminal_runtime_tx(&mut pair, &mut offer) },
                0
            );
            assert_eq!((pair.tx_cached, pair.tx_submitted), (1, 0));
            assert_eq!(&pair.wire[..data.len()], &data);
        }
    }

    #[test]
    fn cached_alternate_stops_at_the_map_instant() {
        let mut link = new_link(&native_access_profile(), true, 1);
        let event = prepare(&mut link);
        let data = [0x42; 32];
        link.reply_profile.second_pdu_max = 1524;
        link.pend_map.active = 1;
        link.pend_map.instant = event.ev.slot + 1;
        assert!(!super::stable_data_head(&link));
        link.arq.has_cur = 1;
        link.cur.data = data.as_ptr();
        link.cur.ptype = super::e::SLE_PTYPE_DATA as u8;
        link.cur_sent = 1;
        assert!(super::stable_data_head(&link));
        link.pend_map.instant = event.ev.slot;
        assert!(!super::stable_data_head(&link));
    }

    #[test]
    fn preload_requires_a_sent_data_head_and_no_control_or_schedule_change() {
        let mut link = new_link(&native_access_profile(), true, 1);
        let data = [1_u8, 2, 3];
        link.arq.has_cur = 1;
        link.cur.data = data.as_ptr();
        link.cur.len = data.len() as u16;
        link.cur.ptype = super::e::SLE_PTYPE_DATA as u8;
        assert!(!super::stable_data_head(&link));
        link.cur_sent = 1;
        assert!(super::stable_data_head(&link));
        link.cq_len = 1;
        assert!(!super::stable_data_head(&link));
        link.cq_len = 0;
        link.pend_map.active = 1;
        assert!(!super::stable_data_head(&link));
        link.pend_map.active = 0;
        link.phy_pending = 1;
        assert!(!super::stable_data_head(&link));
        link.phy_pending = 0;
        link.pend_param.active = 1;
        assert!(!super::stable_data_head(&link));
    }

    #[test]
    fn ft2_handoff_books_the_next_event_only_with_a_fresh_witness() {
        use crate::pl_terminal_fastlock::ft2_handoff_event;
        let mut profile = native_access_profile();
        profile.group_period_slots = 100;
        profile.event_period_slots = 100;
        let mut link = new_link(&profile, true, 1);
        let first = prepare(&mut link);
        phy_indication(&mut link, FT2_4M, first.ev.slot + 100, 8);
        let current = prepare(&mut link);
        assert_eq!(link.reply_profile.first_frame_type, 1);
        let sync = super::ns(current.ev.t_ns, super::FS);
        let witness = sync - super::us(12_000);
        assert_eq!(
            ft2_handoff_event(&link, current.k, witness),
            Some(current.k + 1)
        );
        assert_eq!(
            ft2_handoff_event(&link, current.k, sync - super::us(250_000)),
            None
        );
        link.pend_param.active = 1;
        assert_eq!(ft2_handoff_event(&link, current.k, witness), None);
        link.pend_param.active = 0;
        link.pend_map.active = 1;
        assert_eq!(ft2_handoff_event(&link, current.k, witness), None);
    }

    const FT1_1M: u32 = 0x01da_f000;
    const FT2_4M: u32 = 0x01da_aa11;

    fn native_access_profile() -> TxIndication {
        // WS73E's first request in the accepted 25 ms, secure fixed-rate run.
        let body = [
            0x11, 0x00, 0x00, 0x00, 0x00, 0x19, 0xea, 0x3f, 0x01, 0x3c, 0x50, 0x14, 0x00, 0x00,
            0x72, 0x4f, 0x00, 0xc8, 0x00, 0xc8, 0x00, 0x7d, 0x00, 0x00, 0x00, 0x01, 0xc2, 0x53,
            0x4c, 0x45, 0x00, 0x20, 0x08, 0x00, 0x00, 0x20, 0x6f, 0xc3, 0xef, 0x6f, 0xc3, 0xef,
            0x00, 0xff, 0xff, 0x3f, 0x32, 0x64, 0x64, 0x01, 0x00, 0x7c, 0x64, 0x01, 0x00, 0x7c,
            0x00, 0x00, 0xfc, 0x01, 0xfe, 0xff, 0xbf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x3f,
            0x03, 0x06, 0xff, 0xcd, 0x81, 0x6a, 0x43, 0x18,
        ];
        let local = access_policy::compact_terminal_profile(&request_profile(&body)).unwrap();
        assert_eq!(local.group_period_slots, 200);
        assert_eq!(local.intra_event_gap_us, 125);
        assert_eq!(local.first_second, 1);
        local
    }

    fn request_profile(body: &[u8]) -> TxIndication {
        let mut air = FoundFrame {
            channel_mhz: 2426,
            ..Default::default()
        };
        air.frame.seed = 22;
        air.frame.packet_type = 4;
        air.frame.broadcast_type = 1;
        air.frame.crc12_ok = 1;
        air.frame.crc24_ok = 1;
        air.frame.has_crc24 = 1;
        air.frame.length = body.len() as u16;
        air.frame.payload_len = body.len() as u16;
        air.frame.payload[..body.len()].copy_from_slice(body);
        let (pdu, reason) =
            access_policy::request_validate(&[0xc2, 0x53, 0x4c, 0x45, 0, 0x20], &air);
        assert_eq!(reason, None);
        let pdu = pdu.unwrap();
        let tlv = pdu.tlv[..usize::from(pdu.n_tlv)]
            .iter()
            .find(|tlv| tlv.kind == 1)
            .unwrap();
        let off = usize::from(tlv.off);
        let mut profile = TxIndication::default();
        assert_eq!(profile.parse(&pdu.data[off..off + usize::from(tlv.len)]), 0);
        profile
    }

    fn new_link(profile: &TxIndication, timed: bool, role: u32) -> Link {
        let mut schedule = Schedule::default();
        assert_eq!(schedule.init(1_000_000_000, profile), 0);
        // The C link initializer starts with the same all-zero ABI state.
        let mut link: Link = unsafe { core::mem::zeroed() };
        link.initialize(role, &schedule, profile.first_crc_init);
        link.enable_phy_indications(false, false);
        link.phy_instant_capable = i32::from(timed);
        assert_eq!(link.set_reply_profile(profile, 1), admission::OK);
        link
    }

    fn prepare(link: &mut Link) -> Tx {
        let mut plan = Tx::default();
        assert_eq!(link.event_prepare(0, 0, &mut plan), 0);
        plan
    }

    fn phy_indication(link: &mut Link, fields: u32, instant: u32, declared_len: u8) {
        let mut pdu = [0; 11];
        pdu[..3].copy_from_slice(&[0x18, 0, declared_len]);
        pdu[3..7].copy_from_slice(&fields.to_le_bytes());
        pdu[7..].copy_from_slice(&instant.to_le_bytes());
        receive_control(link, &pdu);
    }

    fn receive_control(link: &mut Link, pdu: &[u8]) {
        link.on_rx(
            &Rx {
                kind: 3,
                ptype: 3,
                data: pdu.as_ptr(),
                len: pdu.len() as u16,
                lmac_valid: 1,
                lmac_bits: 7,
                ..Rx::default()
            },
            Some(pdu),
            &mut RxOutput::default(),
            |_, _| false,
        );
    }

    fn authenticated_control(link: &mut Link, wire: &[u8]) {
        let mut runtime = sle_crypto::terminal_runtime_abi::terminal_runtime {
            bound: 1,
            pair: sle_crypto::pairing_abi::terminal_pair_t {
                state: sle_crypto::pairing_abi::terminal_pair_t_state_TERMINAL_T_ENCRYPTED,
                external_cipher: 1,
                rx_secure: 1,
                ..Default::default()
            },
            ..Default::default()
        };
        let rx = sle_crypto::terminal_runtime_abi::sle_link_rx_t {
            kind: super::e::sle_rx_kind_t_SLE_RX_OK,
            ptype: super::e::SLE_PTYPE_CTRL as u8,
            lmac_valid: 1,
            lmac_bits: 7,
            data: wire.as_ptr(),
            len: wire.len() as u16,
            ..Default::default()
        };
        assert_eq!(
            unsafe {
                crate::pair_runtime::terminal_runtime_pl_rx(
                    &mut runtime,
                    (link as *mut Link).cast(),
                    &rx,
                    1,
                    0,
                    1,
                    &mut Default::default(),
                    &mut Default::default(),
                    1,
                )
            },
            0
        );
        assert_eq!(runtime.mic_ok, 1);
    }

    #[test]
    fn authenticated_interval_change_needs_room_after_reference() {
        use sle_controller::control::ParamUpdate;
        for (period, offset) in [(200, 0), (100, 0), (100, 20)] {
            let mut base = native_access_profile();
            base.group_period_slots = period;
            base.event_period_slots = period;
            let mut link = new_link(&base, true, 1);
            link.compact_grants = [base.first_max_time_offset, base.second_max_time_offset];
            let old = prepare(&mut link);
            phy_indication(&mut link, FT2_4M, old.ev.slot + u32::from(period), 8);
            let ft2 = prepare(&mut link);
            let update = ParamUpdate {
                ref_slot: link.event(ft2.k + 7).slot,
                offset_slots: offset,
                period_slots: 40,
                intra_gap_us: 125,
                inter_gap_us: 125,
                timeout_10ms: 500,
                first_second: 1,
                sched_slot: 4,
                ..Default::default()
            };
            let mut wire = [0; 20];
            assert_eq!(update.build(&mut wire), 20);
            authenticated_control(&mut link, &wire);
            assert_eq!(
                link.proc.last.reject_reason,
                if offset == 0 { 0x0f } else { 0 }
            );
            assert_eq!(link.pend_param.active, i32::from(offset != 0));
            assert_eq!(link.s.period_slots, u32::from(period));
        }
    }

    #[test]
    fn compact_ft2_period_update_and_direct_short_schedule() {
        use sle_controller::control::ParamUpdate;
        let base = native_access_profile();
        let mut app = super::a::pl_t_app::default();
        assert_eq!(unsafe { super::pl_t_connection(&raw mut app, None) }, -1);
        assert!(app.link.is_null());
        app.reason = core::ptr::null();
        unsafe { crate::access::write_tx_indication((&raw mut app.txi).cast(), base) };
        let prepared = unsafe { super::prepare_link(&app, true) }.unwrap();
        assert!(app.link.is_null());
        let compact = unsafe { (*prepared.cast::<Link>()).compact_grants };
        assert_eq!(
            compact,
            [base.first_max_time_offset, base.second_max_time_offset]
        );
        for period in 16..=80 {
            let mut link = new_link(&base, true, 1);
            let old = prepare(&mut link);
            phy_indication(&mut link, FT2_4M, old.ev.slot + 200, 8);
            let ft2 = prepare(&mut link);
            let reference = link.event(ft2.k + 1);
            let update = ParamUpdate {
                ref_slot: reference.slot,
                offset_slots: period,
                period_slots: period,
                intra_gap_us: 125,
                timeout_10ms: 100,
                first_second: 1,
                sched_slot: 4,
                ..Default::default()
            };
            if period == 20 {
                assert!(!link.param_values_valid(&update));
            }
            link.compact_grants = compact;
            assert!(!link.param_values_valid(&ParamUpdate {
                offset_slots: 8,
                ..update
            }));
            let mut wire = [0; 20];
            assert_eq!(update.build(&mut wire), 20);
            authenticated_control(&mut link, &wire);
            assert_eq!(
                (link.pend_param.k_ref, link.arq.rx_nesn, link.cq_len),
                (i64::from(reference.k), 1, 0)
            );
            let last = prepare(&mut link);
            let span = i64::from(period) * clock::BASE_SLOT_NS;
            assert_eq!(
                (last.ev.slot, last.n_apply, link.s.period_slots),
                (reference.slot, 0, 200)
            );
            assert_eq!(link.event_grant_ns(last.k), 1_125_000);
            let first = prepare(&mut link);
            assert_eq!(
                (first.k, first.apply[0].what, first.config_generation),
                (last.k + 1, 1, ft2.config_generation + 1)
            );
            assert_eq!(
                (link.s.base_slot, link.s.timeout_ms),
                (reference.slot + u32::from(period), 1000)
            );
            assert_eq!(first.ev.t_ns - last.ev.t_ns, span);
            assert_eq!(prepare(&mut link).ev.t_ns - first.ev.t_ns, span);
            assert_eq!(
                link.reply_profile.event_period_slots,
                base.event_period_slots
            );
            assert!(link.param_values_valid(&ParamUpdate {
                inter_gap_us: 250,
                ..update
            }));
            let mut direct = link.reply_profile;
            direct.event_period_slots = period;
            let mut capability = sle_controller::access::RequestInfo::default();
            assert_eq!(
                capability.parse(&access_policy::connection_capability(false, 2, 1, 2)),
                0
            );
            let mut request = [0; 84];
            assert_eq!(
                sle_controller::access::request_build(
                    &[1; 6],
                    &direct.peer_id,
                    &direct,
                    &capability,
                    &mut request
                ),
                request.len()
            );
            let direct = request_profile(&request);
            unsafe { crate::access::write_tx_indication((&raw mut app.txi).cast(), direct) };
            let prepared = unsafe { super::prepare_link(&app, false) }.unwrap();
            let direct_link = unsafe { &mut *prepared.cast::<Link>() };
            assert_eq!(direct_link.compact_grants, [0; 2]);
            assert_eq!(
                crate::pl_terminal_fastlock::direct_ft2_fits(direct_link),
                span == 5_000_000
            );
            assert_eq!(
                admission::budget(&direct, 1, 255, 0, 255, 0),
                Ok((525_250, 927_500))
            );
            let first = prepare(direct_link);
            assert_eq!(prepare(direct_link).ev.t_ns - first.ev.t_ns, span);
        }
        app.txi.first_pilot = 3;
        assert_eq!(
            unsafe { super::prepare_link(&app, false) },
            Err(admission::PILOT)
        );
        assert!(app.link.is_null());
    }

    #[test]
    fn timed_phy_cut_fits_between_old_event_drain_and_new_submit() {
        use super::{phy_cut_times, us};
        assert_eq!(
            phy_cut_times(us(18_000), us(23_400), Some(us(4615))),
            Ok((us(17_000), us(18_000)))
        );
        let end = us(1115);
        let cut = end + us(2) + 1;
        assert_eq!(
            phy_cut_times(us(1000), us(2400), Some(end)),
            Ok((cut, cut + us(1000)))
        );
        assert!(phy_cut_times(us(1000), cut, Some(end)).is_err());
    }

    #[test]
    fn crossed_length_requests_advertise_one_offer_before_data_admission() {
        let profile = native_access_profile();
        let mut link = new_link(&profile, true, 1);
        link.compact_grants = [
            profile.first_max_time_offset,
            profile.second_max_time_offset,
        ];
        let first = prepare(&mut link);
        phy_indication(&mut link, FT2_4M, first.ev.slot + 200, 8);
        prepare(&mut link);
        let id = link.request_long_tx(1524, 0).unwrap();
        let mut tx = Tx::default();
        assert_eq!(link.lmac_second_prepare(&mut tx, |_, _| false), 0);
        // The peer's LENGTH_REQ arrived in the event carrying our own request.
        receive_control(
            &mut link,
            &[14, 0, 8, 0xf4, 5, 0xff, 0xff, 1, 1, 0xff, 0xff],
        );
        assert_eq!(link.cq_len, 1);
        let answer = &link.cq[link.cq_head as usize];
        assert_eq!(&answer.inl[..3], &[15, 0, 8]);
        assert_eq!(&answer.inl[3..11], &link.cur.inl[3..11]);
        assert_eq!(link.direction(true).pdu_max, 255);
        assert!(link.confirm_long_tx(id, 1524).is_err());
    }

    #[test]
    fn long_tx_is_directional_and_needs_a_new_matching_length_answer() {
        use crate::pl_terminal_service::terminal_fragment_budget;
        for (wire, time, receive, grant_slots) in [
            (512u16, 766u16, 0u8, 13),
            (1024, 1489, 0, 18),
            (1480, 2135, 0, 24),
            (1524, 2194, 0, 24),
            (1524, 2194, 31, 21),
        ] {
            let profile = native_access_profile();
            let mut link = new_link(&profile, true, 1);
            link.compact_grants = [
                profile.first_max_time_offset,
                profile.second_max_time_offset,
            ];
            let first = prepare(&mut link);
            assert!(link.request_long_tx(wire, 0).is_err());
            phy_indication(&mut link, FT2_4M, first.ev.slot + 200, 8);
            let current = prepare(&mut link);
            assert!(link.request_long_tx(wire, 30).is_err());
            let id = link.request_long_tx(wire, receive).unwrap();
            assert!(link.confirm_long_tx(id, wire).is_err());
            assert_eq!(link.direction(true).pdu_max, 255);
            assert_eq!(link.direction(false).pdu_max, 255);
            let mut tx = Tx::default();
            assert_eq!(link.lmac_second_prepare(&mut tx, |_, _| false), 0);
            assert_eq!(&link.cur.inl[0..3], &[14, 0, 8]);
            if receive == 31 {
                assert_eq!(&link.cur.inl[3..7], &[31, 0, 0x5a, 1]);
            }
            assert_eq!(&link.cur.inl[7..9], &wire.to_le_bytes());
            assert_eq!(&link.cur.inl[9..11], &time.to_le_bytes());
            let mut out = RxOutput::default();
            link.on_rx(
                &Rx {
                    kind: 3,
                    empty: 1,
                    lmac_valid: 1,
                    ..Rx::default()
                },
                None,
                &mut out,
                |_, _| false,
            );
            assert_eq!(link.lmac_second_complete(&tx, &out, |_, _| false), 0);
            let next = prepare(&mut link);
            let response = [15, 0, 8, 0xf4, 5, 0xff, 0xff, 1, 1, 0xff, 0xff];
            link.on_rx(
                &Rx {
                    kind: 3,
                    ptype: 3,
                    lmac_valid: 1,
                    lmac_acked: 1,
                    lmac_bits: 7,
                    len: response.len() as u16,
                    data: response.as_ptr(),
                    ..Rx::default()
                },
                Some(&response),
                &mut out,
                |_, _| false,
            );
            assert!(link.confirm_long_tx(id + 1, wire).is_err());
            assert!(link.confirm_long_tx(id, wire - 1).is_err());
            assert!(link.long_tx_profile(1525, 0).is_err());
            link.proc.peer.length.rx_time_us = time - 1;
            assert!(link.confirm_long_tx(id, wire).is_err());
            link.proc.peer.length.rx_time_us = time;
            link.confirm_long_tx(id, wire).unwrap();
            assert_eq!(link.event_grant_ns(next.k), grant_slots * 125_000);
            let rx_limit = if receive == 0 {
                255
            } else {
                u16::from(receive)
            };
            assert_eq!(link.direction(false).pdu_max, rx_limit);
            assert_eq!(
                link.reply_budget(u32::from(rx_limit), 0, u32::from(wire), 0),
                0
            );
            assert_ne!(
                link.reply_budget(u32::from(rx_limit) + 1, 0, u32::from(wire), 0),
                0
            );
            assert_eq!(link.direction(true).pdu_max, wire);
            assert_eq!(terminal_fragment_budget(&link, true), usize::from(wire) - 6);
            assert_ne!(link.reply_budget(255, 0, u32::from(wire) + 1, 0), 0);
            assert_ne!(
                link.reply_budget(u32::from(rx_limit), 0, u32::from(wire) + 1, 0),
                0
            );
            assert!(link.config_generation > current.config_generation);
        }
    }

    #[test]
    fn terminal_voice_budget_uses_applied_phy_and_peer_receive_limits() {
        use crate::pl_terminal_service::terminal_fragment_budget;
        use sle_controller::{sdu::Receiver, sdu_queue::Queue};
        use sle_host::terminal::Server;

        let mut link = new_link(&native_access_profile(), true, 1);
        let first = prepare(&mut link);
        // 251 wire bytes / 2,120 us in the peer's RX direction, 31 B in its TX direction.
        receive_control(&mut link, &[14, 0, 8, 251, 0, 0x48, 8, 31, 0, 0x5a, 1]);
        assert_eq!(link.direction(false).pdu_max, 31);
        assert_eq!(terminal_fragment_budget(&link, true), 24);
        phy_indication(&mut link, FT2_4M, first.ev.slot + 200, 8);
        assert_eq!(terminal_fragment_budget(&link, true), 24);
        assert_eq!(prepare(&mut link).apply[0].what, 3);
        assert_eq!(terminal_fragment_budget(&link, false), 249);
        assert_eq!(terminal_fragment_budget(&link, true), 245);

        let mut server = Server::new(520).unwrap();
        server.mtu = 520;
        server.negotiated = 1;
        server.discovered = 1;
        let voice = [b'A'; 212];
        let mut sdu = [0; sle_host::terminal::SDU_MAX];
        let n = server.notify(true, &voice, &mut sdu).unwrap();
        assert_eq!(n, 222);
        let mut queue = Queue::default();
        assert!(queue.push(&sdu[..n]));
        let mut pdu = [0; 255];
        let len = queue.offer(terminal_fragment_budget(&link, true), &mut pdu);
        assert_eq!(len, 224);
        use sle_crypto::{pairing_abi, terminal_runtime_abi as runtime};
        let mut pair = runtime::terminal_runtime {
            bound: 1,
            ..Default::default()
        };
        pair.pair.state = pairing_abi::terminal_pair_t_state_TERMINAL_T_ENCRYPTED;
        pair.pair.tx_secure = 1;
        pair.pair.external_cipher = 1;
        let offer = runtime::sle_link_tx_t {
            data: pdu.as_ptr(),
            len: len as u16,
            ..Default::default()
        };
        for _ in 0..2 {
            let mut tx = offer;
            assert_eq!(
                unsafe { crate::pair_runtime::terminal_runtime_tx(&mut pair, &mut tx) },
                0
            );
            assert_eq!((tx.len, tx.mic_bytes), (224, 4));
            assert_eq!(&pair.wire[..len], &pdu[..len]);
            assert_eq!(
                unsafe { crate::pair_runtime::terminal_runtime_submitted(&mut pair, &tx) },
                0
            );
        }
        let mut delivered = 0;
        Receiver::new(sdu.len())
            .feed(&pdu[..len], |value, fragments| {
                assert_eq!(value, &sdu[..n]);
                assert_eq!(fragments, 1);
                delivered += 1;
            })
            .unwrap();
        assert_eq!(delivered, 1);
        assert!(queue.accept());
        assert!(queue.is_empty());

        // Keep the current PHY and lower each of the peer's receive limits in turn.
        receive_control(&mut link, &[15, 0, 8, 31, 0, 0x48, 8, 251, 0, 0x5a, 1]);
        assert_eq!(terminal_fragment_budget(&link, true), 25);
        receive_control(&mut link, &[15, 0, 8, 251, 0, 0x5a, 1, 31, 0, 0x48, 8]);
        assert!(terminal_fragment_budget(&link, true) < n);
        link.proc.have_length = 0;
        assert_eq!(terminal_fragment_budget(&link, true), 24);
    }

    #[test]
    fn profile_prediction_at_wrapped_map_instant_does_not_advance_the_link() {
        let mut profile = native_access_profile();
        profile.base_slot = clock::SLOT_MASK - 199;
        let mut link = new_link(&profile, true, 1);
        let old = prepare(&mut link);
        let original = link.event(1);
        link.pend_map.active = 1;
        link.pend_map.instant = 0;
        link.pend_map.map = [0; 10];
        let first = if original.phys < 2 { 2 } else { 0 };
        for channel in first..first + 2 {
            let rf = clock::phys_to_rf(channel) as usize;
            link.pend_map.map[rf / 8] |= 1 << (rf % 8);
        }
        assert!(!link.pending_map_applies(old.ev.slot));
        assert_eq!(link.profile_event(0).mhz, old.ev.mhz);
        let predicted = link.profile_event(1);
        assert_eq!(predicted.slot, 0);
        assert_ne!(predicted.mhz, original.mhz);
        assert_eq!(link.event(1).mhz, original.mhz);
        assert_eq!(link.config_generation, old.config_generation);
        let next = prepare(&mut link);
        assert_eq!((next.ev.mhz, next.apply[0].what), (predicted.mhz, 2));
        assert_eq!(next.config_generation, old.config_generation + 1);
        assert!(!link.pending_map_applies(next.ev.slot));
    }

    #[test]
    fn native_access_phy_indication_wrap_and_return_preserve_link_state() {
        let mut profile = native_access_profile();
        profile.base_slot = clock::SLOT_MASK - 199;
        let mut link = new_link(&profile, true, 1);
        let identity = link.connection_id;
        let old = prepare(&mut link);
        let initial_generation = old.config_generation;
        assert_eq!(old.ev.slot, profile.base_slot);
        link.arq.has_cur = 1;
        let data = [1, 2, 3];
        link.cur.data = data.as_ptr();
        link.cur.len = data.len() as u16;

        // The wrapped instant is between events. The event at slot 200 uses FT2.
        phy_indication(&mut link, FT2_4M, 1, 8);
        let (k, projected, new_profile) = link.pending_phy_event().unwrap();
        assert_eq!((k, projected.slot, projected.white_seed), (2, 200, 72));
        assert_eq!(new_profile.first_frame_type, 1);
        assert_eq!(new_profile.first_bw, 2);
        assert_eq!(link.reply_profile.first_frame_type, 0);
        let intermediate = prepare(&mut link);
        assert_eq!((intermediate.ev.slot, intermediate.n_apply), (0, 0));
        let next = prepare(&mut link);
        assert_eq!((next.k, next.apply[0].what), (k, 3));
        assert_eq!((next.ev.mhz, next.ev.t_ns), (projected.mhz, projected.t_ns));
        assert_eq!(next.config_generation, initial_generation + 1);
        assert_eq!(next.ev.t_ns - old.ev.t_ns, 50_000_000);
        assert_eq!(link.connection_id, identity);
        assert_eq!(
            (link.arq.has_cur, link.arq.tx_sn, link.arq.rx_nesn),
            (1, 1, 1)
        );
        assert_eq!(link.cur.data, data.as_ptr());

        phy_indication(&mut link, FT1_1M, 400, 8);
        assert_eq!(link.pending_phy_event().unwrap().0, 3);
        let next = prepare(&mut link);
        assert_eq!((next.ev.slot, next.apply[0].what), (400, 3));
        assert_eq!(next.config_generation, initial_generation + 2);
        assert_eq!(link.reply_profile.first_frame_type, 0);
        assert_eq!(link.connection_id, identity);
        assert_eq!(link.cur.data, data.as_ptr());
    }

    #[test]
    fn native_phy_indication_ignores_reserved_bits() {
        let mut profile = native_access_profile();
        profile.base_slot = 3000;
        let mut link = new_link(&profile, true, 1);
        let event = link.event(58);
        link.last_valid_ns = event.t_ns;
        let mut plan = Tx::default();
        assert_eq!(
            link.event_prepare(event.t_ns - clock::PREAMBLE_NS, 0, &mut plan),
            0
        );
        assert_eq!((plan.k, plan.ev.slot), (58, 14600));

        // Authenticated WS73E indication with the requested FT2 4M profile.
        phy_indication(&mut link, 0x69da_aa11, 16000, 8);
        let (k, projected, target) = link.pending_phy_event().unwrap();
        assert_eq!((k, projected.slot), (65, 16000));
        assert_eq!((target.first_frame_type, target.second_frame_type), (1, 1));
        assert_eq!((target.first_bw, target.second_bw), (2, 2));
        assert_eq!((target.first_pilot, target.second_pilot), (2, 2));
        assert_eq!((target.first_feedback, target.second_feedback), (26, 7));
    }

    #[test]
    fn phy_indication_refuses_bad_direction_fields_expiry_and_legacy_downgrade() {
        let profile = native_access_profile();
        let mut link = new_link(&profile, true, 1);
        let start = prepare(&mut link).ev.slot;
        let future = start + 4 * 200;
        phy_indication(&mut link, FT2_4M, future, 7);
        assert_eq!(link.proc.last.action, 2); // UNKNOWN response
        prepare(&mut link);
        phy_indication(&mut link, FT2_4M ^ (1 << 10), future, 8);
        assert_eq!(link.proc.last.reject_reason, 0x0e); // incompatible directional rates
        prepare(&mut link);
        phy_indication(&mut link, FT2_4M | (1 << 21), future, 8);
        assert_eq!(link.proc.last.reject_reason, 0x0e); // undefined first feedback value
        prepare(&mut link);
        phy_indication(&mut link, FT2_4M, future | (1 << 30), 8);
        assert_eq!(link.proc.last.reject_reason, 0x0f);
        prepare(&mut link);
        phy_indication(&mut link, FT2_4M, start, 8);
        assert_eq!(link.down_reason, 0xf0);
        assert_eq!(link.phy_pending, 0);

        let mut gateway = new_link(&profile, true, 0);
        prepare(&mut gateway);
        phy_indication(&mut gateway, FT2_4M, future, 8);
        assert_eq!(gateway.phy_pending, 0);

        let high = TxIndication {
            first_frame_type: 1,
            second_frame_type: 1,
            first_bw: 2,
            second_bw: 2,
            first_pilot: 2,
            second_pilot: 2,
            ..profile
        };
        let mut legacy = new_link(&high, false, 1);
        prepare(&mut legacy);
        phy_indication(&mut legacy, FT1_1M, future, 8);
        assert_eq!(legacy.proc.last.reject_reason, 0x0e);
        assert_eq!(legacy.phy_pending, 0);
    }
}
