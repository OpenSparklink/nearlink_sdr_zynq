// SPDX-License-Identifier: AGPL-3.0-only

//! PL T pairing handoff, ACK-owned transmit slots and bidirectional terminal SDUs.
use crate::pl_security::SecError;
use crate::pl_terminal_main::pair_security;
use crate::{link, pair_runtime as pairing, terminal};
use core::{
    ffi::{c_int, c_void},
    ptr, slice,
};
use sle_controller::{admission::connection_air_ns, link::Link, sdu::HEADER_LEN};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_terminal_abi as a, runtime_abi as os};
macro_rules! trace {($p:expr,$kind:expr,$fmt:expr $(,$arg:expr)* $(,)?)=>{a::pl_t_record($p,$kind.as_ptr(),$fmt.as_ptr() $(,$arg)*)};}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_secure_pre_event(p: *mut a::pl_t_app, l: *mut a::sle_link_t) -> i32 {
    unsafe {
        let r = &raw mut (*p).pairing;
        let now = (crate::iio::sle_iio_now_ns() / 1_000_000) as u64;
        let security = pair_security(p);
        // Dual links queue work on the shared PL engine after EVENT retirement.
        if security.ecdh == pairing::Ecdh::Synchronous
            && security.handle.is_none()
            && (*p).valid != 0
            && (*(*p).r).io_backend.context != 0
            && (*(*p).r).retained.queued == 0
            && (*(*p).r).io_backend.event_pending == 0
        {
            match crate::pl_security::sec_keygen(security.fd, (*p).context_slot) {
                Ok((handle, public)) => {
                    (*r).pair.public_le = public;
                    sle_crypto::crypto::wipe(&mut (*r).pair.private_be);
                    crate::pl_terminal_main::bind_pair_security(p, handle);
                }
                Err(SecError::Io(rc)) => return rc,
                Err(SecError::Rejected(code)) => {
                    trace!(p, c"pair_keygen_rejected", c",\"code\":%u", code);
                    return sle_crypto::pairing_abi::SLE_PAIR_ERR_CRYPTO;
                }
            }
        }
        let security = pair_security(p);
        let err = pairing::terminal_runtime_poll_pl(r.cast(), now, security);
        if err != 0 {
            return err;
        }
        if (*r).pair.state != (*p).pair_state {
            (*p).pair_state = (*r).pair.state;
            if a::pl_t_options_value.dual_peer != 0 {
                os::printf(
                    c"slot=%u connection=%llu pl_handle=%s ".as_ptr(),
                    (*p).context_slot,
                    (*p).connection_id,
                    if security.handle.is_some() {
                        c"true"
                    } else {
                        c"false"
                    }
                    .as_ptr(),
                );
            }
            os::printf(
                c"PAIR state=%u rx_secure=%d tx_secure=%d external=%d\n".as_ptr(),
                (*p).pair_state,
                (*r).pair.rx_secure,
                (*r).pair.tx_secure,
                (*r).pair.external_cipher,
            );
            os::fflush(os::stdout);
        }
        if (*r).pair.rx_secure != 0 && (*r).pair.external_cipher == 0 {
            let mut metrics = e::sle_link_metrics::default();
            link::sle_link_get_metrics(l.cast(), &mut metrics);
            let retain_start = metrics.has_current != 0 || (*r).tx_cached != 0;
            if retain_start {
                if (*(*p).r).io_backend.lmac_current == 0 {
                    return 0;
                }
                match crate::pl_security::sec_caps(security.fd) {
                    Ok(caps) if caps.capabilities & pl::SLIO_SEC_CAP_START_HANDOFF != 0 => {}
                    Ok(_) => return 0,
                    Err(SecError::Io(rc)) => return rc,
                    Err(SecError::Rejected(_)) => return -(pl::EPROTO as i32),
                }
            }
            if (*(*p).r).retained.queued != 0 || (*(*p).r).io_backend.event_pending != 0 {
                return -(pl::EBUSY as i32);
            }
            let b = (&raw mut (*(*p).r).io_backend).cast::<pl::sle_io_backend>();
            let Some(handle) = security.handle else {
                return sle_crypto::pairing_abi::SLE_PAIR_ERR_STATE;
            };
            let result = sle_host::pair_target::handoff_external(
                &mut *(&raw mut (*r).pair).cast(),
                |context| {
                    crate::pl_objects::sle_io_activate_sec_handle(
                        security.fd,
                        b,
                        handle,
                        context,
                        retain_start,
                    )
                    .map_err(|error| match error {
                        SecError::Io(rc) => rc,
                        SecError::Rejected(code) => {
                            trace!(p, c"pair_sk_rejected", c",\"code\":%u", code);
                            sle_crypto::pairing_abi::SLE_PAIR_ERR_CRYPTO
                        }
                    })
                },
            );
            trace!(
                p,
                c"pair_handoff",
                c",\"error\":%d,\"tx_next\":%llu,\"rx_next\":%llu,\"pl_handle\":true",
                result.err().unwrap_or(0),
                (*r).pair.tx_next,
                (*r).pair.rx_next
            );
            if let Err(error) = result {
                (*r).error = error;
                return error;
            }
        }
        pairing::terminal_runtime_queue(r.cast(), (&raw mut (*p).pair_tx).cast(), l.cast())
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_queue_pdu(p: *mut a::pl_t_app, data: *const u8, n: usize) -> i32 {
    unsafe {
        if n == 0 || n > (*p).tx[0].len() {
            return -1;
        }
        for i in 0..(*p).tx.len() {
            let buffer = (*p).tx[i].as_mut_ptr();
            if (*p).tx_used[i] != 0
                && link::sle_link_buffer_referenced((*p).link.cast(), buffer) != 0
            {
                continue;
            }
            ptr::copy_nonoverlapping(data, buffer, n);
            if link::sle_link_push((*p).link.cast(), e::SLE_PTYPE_DATA as u8, buffer, n as u16) != 0
            {
                (*p).tx_used[i] = 0;
                return -1;
            }
            (*p).tx_used[i] = 1;
            return 0;
        }
        -1
    }
}
unsafe fn queue_sdu(p: *mut a::pl_t_app, data: *const u8, n: usize) -> i32 {
    unsafe { terminal::terminal_sdu_queue_push((&raw mut (*p).terminal_tx).cast(), data, n) }
}
unsafe fn encrypted(p: *mut a::pl_t_app) -> i32 {
    unsafe {
        i32::from(
            a::pl_t_options_value.secure_terminal != 0
                && pairing::terminal_runtime_encrypted((&raw const (*p).pairing).cast()) != 0,
        )
    }
}

unsafe fn queue_notify(p: *mut a::pl_t_app, encrypted: i32, payload: &[u8]) -> bool {
    unsafe {
        let mut sdu = [0; e::SLE_SDU_MAX as usize];
        let mut n = 0;
        if terminal::terminal_ssap_server_notify(
            (&raw mut (*p).ssap).cast(),
            encrypted,
            payload.as_ptr(),
            payload.len(),
            sdu.as_mut_ptr(),
            sdu.len(),
            &mut n,
        ) != 0
            || queue_sdu(p, sdu.as_ptr(), n) != 0
        {
            (*p).reason = c"terminal_notify_queue".as_ptr();
            return false;
        }
        if !(*p).log.is_null() && a::pl_t_options_value.observe_event >= 0 {
            trace!(
                p,
                c"notify_enqueued",
                c",\"ordinal\":%llu,\"bytes\":%u,\"depth\":%u",
                (*p).ssap.notifications,
                payload.len() as u32,
                terminal::terminal_sdu_queue_count((&raw const (*p).terminal_tx).cast()) as u32
            );
        }
        true
    }
}

unsafe fn poll_binary_stdin(p: *mut a::pl_t_app, fd: c_int, encrypted: i32) {
    // Keep four queue entries available for link-generated responses.
    unsafe { read_binary_to_depth(p, fd, encrypted, 28) }
}

unsafe fn read_binary_to_depth(p: *mut a::pl_t_app, fd: c_int, encrypted: i32, depth: usize) {
    unsafe {
        let queue = (&raw const (*p).terminal_tx).cast();
        let input = &mut (*p).binary_input;
        while (*p).reason.is_null() && terminal::terminal_sdu_queue_count(queue) < depth {
            let pending = &input.data[input.start..input.end];
            if let [low, high, bytes @ ..] = pending {
                let len = usize::from(u16::from_le_bytes([*low, *high]));
                if len == 0 {
                    (*p).reason = c"terminal_user_stop".as_ptr();
                    return;
                }
                if len > e::TERMINAL_SSAP_VALUE_MAX as usize {
                    os::fprintf(
                        os::stderr,
                        c"ERROR binary frame exceeds 512 bytes\n".as_ptr(),
                    );
                    (*p).reason = c"terminal_input_overflow".as_ptr();
                    return;
                }
                if let Some(payload) = bytes.get(..len) {
                    input.start += 2 + len;
                    if !queue_notify(p, encrypted, payload) {
                        return;
                    }
                    continue;
                }
            }

            // Retain the incomplete header or payload while reading the next chunk.
            input.data.copy_within(input.start..input.end, 0);
            input.end -= input.start;
            input.start = 0;
            let space = &mut input.data[input.end..];
            let got = os::read(fd, space.as_mut_ptr().cast(), space.len());
            if got > 0 {
                input.end += got as usize;
                continue;
            }
            if got == 0 {
                (*p).reason = c"terminal_input_closed".as_ptr();
            } else if ![os::EAGAIN as i32, os::EINTR as i32].contains(&*os::__errno_location()) {
                (*p).reason = c"terminal_input_error".as_ptr();
            }
            return;
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_terminal_poll(p: *mut a::pl_t_app) {
    unsafe {
        if a::pl_t_options_value.dual_peer != 0 {
            let server = &(*p).ssap;
            if server.discovered != 0
                && server.writes > server.notifications
                && terminal::terminal_sdu_queue_count((&raw const (*p).terminal_tx).cast()) < 3
            {
                let mut value = [0u8; 48];
                let n = os::snprintf(
                    value.as_mut_ptr().cast(),
                    value.len() as _,
                    c"slot=%u write=%llu".as_ptr(),
                    (*p).context_slot,
                    server.notifications + 1,
                );
                if n <= 0 || n as usize >= value.len() {
                    (*p).reason = c"terminal_notify_format".as_ptr();
                } else if queue_notify(p, encrypted(p), &value[..n as usize]) {
                    os::printf(
                        c"NOTIFY queued connection=%llu %s\n".as_ptr(),
                        (*p).connection_id,
                        value.as_ptr(),
                    );
                    os::fflush(os::stdout);
                }
            }
            return;
        }
        let binary_stdin = a::pl_t_options_value.binary_stdin != 0;
        if (*p).ssap.discovered != 0 && (*p).terminal_ready == 0 {
            (*p).terminal_ready = 1;
            os::printf(
                if binary_stdin {
                    c"READY %s: binary stdin (u16 LE length, up to 512 bytes, 0 to stop).\n"
                } else {
                    c"READY %s: enter a line (UTF-8, up to 512 bytes), /quit to stop.\n"
                }
                .as_ptr(),
                if a::pl_t_options_value.secure_terminal != 0 {
                    c"encrypted"
                } else {
                    c"plaintext"
                }
                .as_ptr(),
            );
            os::fflush(os::stdout);
        }
        if binary_stdin {
            if (*p).terminal_ready != 0 {
                poll_binary_stdin(p, 0, encrypted(p));
            }
            return;
        }
        if (*p).terminal_ready != 0
            && terminal::terminal_sdu_queue_count((&raw const (*p).terminal_tx).cast()) < 3
        {
            for _ in 0..514 {
                let mut byte = 0u8;
                let got = os::read(0, (&raw mut byte).cast(), 1);
                if got < 0
                    && [os::EAGAIN as i32, os::EINTR as i32].contains(&*os::__errno_location())
                {
                    break;
                }
                if got <= 0 {
                    (*p).reason = if got != 0 {
                        c"terminal_input_error"
                    } else {
                        c"terminal_input_closed"
                    }
                    .as_ptr();
                    break;
                }
                let mut line = [0; e::TERMINAL_SSAP_VALUE_MAX as usize];
                let mut len = 0;
                let event = terminal::terminal_input_feed(
                    (&raw mut (*p).terminal_input).cast(),
                    byte,
                    line.as_mut_ptr(),
                    &mut len,
                );
                if event == sle_application::terminal::Event::Pending as i32 {
                    continue;
                }
                if event == sle_application::terminal::Event::Overflow as i32 {
                    os::printf(c"ERROR line exceeds 512 bytes\n".as_ptr());
                } else if event == sle_application::terminal::Event::Quit as i32 {
                    (*p).reason = c"terminal_user_stop".as_ptr();
                } else if queue_notify(p, encrypted(p), &line[..len]) {
                    os::printf(c"TX queued %zu bytes\n".as_ptr(), len);
                }
                os::fflush(os::stdout);
                break;
            }
        }
    }
}

pub(super) fn terminal_fragment_budget(l: &Link, secure: bool) -> usize {
    let p = &l.reply_profile;
    let (format, bw, pilot) = if l.local_order == 0 {
        (p.first_frame_type, p.first_bw, p.first_pilot)
    } else {
        (p.second_frame_type, p.second_bw, p.second_pilot)
    };
    let have_length = l.proc.have_length != 0;
    let overhead = HEADER_LEN + usize::from(secure) * pairing::MIC_BYTES;
    let ceiling =
        if secure && format == 1 && bw == 2 && pilot == 2 && l.local_order == 1 && l.role == 1 {
            pl::SLIO_FT2_TX_MAX_WIRE as usize
        } else {
            255
        };
    let mut wire_max = usize::from(l.direction(true).pdu_max).min(ceiling);
    if format != 1 || !have_length {
        wire_max = wire_max.min(24 + overhead);
    }
    let peer_rx_max = u32::from(l.direction(false).pdu_max);
    let peer_rx_time_ns = i64::from(l.proc.peer.length.rx_time_us) * 1000;
    (overhead + 1..=wire_max)
        .rev()
        .find(|&wire| {
            let wire = wire as u32;
            (!have_length
                || connection_air_ns(wire, false, bw, format, pilot == 0) <= peer_rx_time_ns)
                && l.reply_budget(peer_rx_max, 0, wire, 0) == 0
        })
        .map_or(0, |wire| wire - overhead)
}

pub(super) unsafe fn pl_t_queue_sdu_fragment(p: *mut a::pl_t_app, prefetch: bool) -> bool {
    unsafe {
        let l = &*(*p).link.cast::<Link>();
        let queue = (&raw mut (*p).terminal_tx).cast();
        let secure = a::pl_t_options_value.secure_terminal != 0 && (*p).pairing.pair.tx_secure != 0;
        let aggregate = secure
            && a::pl_t_options_value.aggregate_sdu != 0
            && l.reply_profile.first_frame_type == 1
            && l.proc.have_length != 0;
        // A whole group may have arrived during the radio wait. Bound
        // the late poll and never wait for more input to fill a PDU.
        if prefetch && a::pl_t_options_value.binary_stdin != 0 {
            read_binary_to_depth(p, 0, encrypted(p), if aggregate { 3 } else { 1 });
            if !(*p).reason.is_null() {
                return false;
            }
        }
        // Stage at most one more PDU behind current. Keep LL control and PHY
        // changes on their existing priority path until a FRAME is sealed.
        let may_prefetch = prefetch
            && l.arq.has_cur != 0
            && l.cur.ptype == e::SLE_PTYPE_DATA as u8
            && l.cur_sent != 0
            && l.q_len == 0
            && l.cq_len == 0
            && l.proc.request_pending == 0
            && l.phy_pending == 0;
        let before = terminal::terminal_sdu_queue_count(queue);
        if before == 0 || !(l.idle() || may_prefetch) {
            return true;
        }
        let mut pdu = [0; pl::SLIO_FT2_TX_MAX_PLAIN as usize];
        let extended = l.reply_profile.second_pdu_max > 255;
        let budget = terminal_fragment_budget(l, secure);
        let n = if aggregate {
            (*queue).offer_aggregate(budget, &mut pdu)
        } else {
            terminal::terminal_sdu_queue_offer(queue, budget, pdu.as_mut_ptr(), pdu.len())
        };
        if n == 0
            || pl_t_queue_pdu(p, pdu.as_ptr(), n) != 0
            || terminal::terminal_sdu_queue_accept(queue) != 0
        {
            (*p).reason = c"terminal_fragment_queue".as_ptr();
            return false;
        }
        if aggregate {
            let records = before - terminal::terminal_sdu_queue_count(queue);
            if extended {
                (*p).ft2.aggregate_pdus += 1;
                (*p).ft2.aggregate_sdus += records as u32;
            }
            if records > 1 && !(*p).log.is_null() {
                trace!(
                    p,
                    c"terminal_aggregate",
                    c",\"records\":%u,\"clear_bytes\":%u",
                    records as u32,
                    n as u32
                );
            }
        }
        true
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pl_t_on_sdu(ctx: *mut c_void, data: *const u8, n: usize, fragments: u32) {
    unsafe {
        let p = ctx.cast::<a::pl_t_app>();
        let bytes = if n == 0 {
            &[]
        } else {
            slice::from_raw_parts(data, n)
        };
        let mut text = [0; 129];
        crate::g_engine::hex(&mut text, data, n.min(64));
        trace!(
            p,
            c"sdu_deliver",
            c",\"len\":%zu,\"fragments\":%u,\"payload64\":\"%s\"",
            n,
            fragments,
            text.as_ptr()
        );
        let business =
            a::pl_t_options_value.plain_terminal != 0 || a::pl_t_options_value.secure_terminal != 0;
        if business && n >= 2 && bytes[0] == 10 && bytes[1] == 0 {
            let mut reply = [0; e::SLE_SDU_MAX as usize];
            let mut len = 0;
            let writes = (*p).ssap.writes;
            let err = terminal::terminal_ssap_server_rx(
                (&raw mut (*p).ssap).cast(),
                encrypted(p),
                data,
                n,
                reply.as_mut_ptr(),
                reply.len(),
                &mut len,
            );
            if err != 0 || (len != 0 && queue_sdu(p, reply.as_ptr(), len) != 0) {
                trace!(p, c"terminal_ssap_error", c",\"error\":%d", err);
                (*p).reason = c"terminal_ssap_error".as_ptr();
                return;
            }
            if (*p).ssap.writes != writes {
                if a::pl_t_options_value.dual_peer != 0 {
                    if len != 0 {
                        (*p).write_confirms += 1;
                        os::printf(
                            c"WRITE_CONFIRM queued slot=%u connection=%llu count=%llu\n".as_ptr(),
                            (*p).context_slot,
                            (*p).connection_id,
                            (*p).write_confirms,
                        );
                    }
                    os::printf(
                        c"WRITE delivered slot=%u connection=%llu write=%llu [%zu bytes] ".as_ptr(),
                        (*p).context_slot,
                        (*p).connection_id,
                        (*p).ssap.writes,
                        (*p).ssap.value_len,
                    );
                } else {
                    os::printf(c"RX [%zu bytes] ".as_ptr(), (*p).ssap.value_len);
                }
                os::fwrite(
                    (*p).ssap.value.as_ptr().cast(),
                    1,
                    (*p).ssap.value_len as _,
                    os::stdout,
                );
                os::printf(c"\n".as_ptr());
                os::fflush(os::stdout);
            }
            return;
        }
        let cmtc = n >= 2 && u16::from_le_bytes([bytes[0], bytes[1]]) == e::SLE_CMTC_TCID as u16;
        if cmtc && n > 4 && bytes[4] == 2 {
            let (mut id, mut mps, mut version) = (0, 0, 0);
            let err = e::sle_cmtc_capability_parse_rsp(data, n, &mut id, &mut mps, &mut version);
            trace!(
                p,
                c"cmtc_capability_peer_rsp",
                c",\"identifier\":%u,\"mps\":%u,\"version\":%u,\"error\":%d",
                u32::from(id),
                u32::from(mps),
                u32::from(version),
                err
            );
            if err != 0 {
                (*p).reason = c"cmtc_failed".as_ptr();
            } else {
                (*p).cmtc_peer_rsp = 1;
            }
            return;
        }
        if cmtc {
            let mut r = [0; e::SLE_CMTC_RSP_SDU_LEN as usize + 2];
            let mut len = 0;
            let err =
                e::sle_cmtc_capability_reply(data, n, r.as_mut_ptr().add(2), r.len() - 2, &mut len);
            trace!(
                p,
                c"cmtc_capability_req",
                c",\"identifier\":%u,\"error\":%d",
                u32::from(*bytes.get(5).unwrap_or(&0)),
                err
            );
            r[0] = ((len & 0x1f) << 3) as u8;
            r[1] = ((len >> 5) & 0x3f) as u8;
            if err != 0
                || if business {
                    queue_sdu(p, r.as_ptr().add(2), len) != 0
                } else {
                    pl_t_queue_pdu(p, r.as_ptr(), len + 2) != 0
                }
            {
                (*p).reason = c"cmtc_failed".as_ptr();
            }
            return;
        }
        trace!(p, c"sdu_unhandled", c",\"len\":%zu", n);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::ffi::CStr;
    use sle_controller::sdu::Receiver;
    use sle_crypto::{pairing_abi, terminal_runtime_abi as runtime};

    fn ready_terminal() -> a::pl_t_app {
        let mut p = a::pl_t_app::default();
        p.ssap.mtu = 520;
        p.ssap.negotiated = 1;
        p.ssap.discovered = 1;
        p
    }

    #[test]
    fn aggregate_notifications_share_one_wire_mic_and_keep_independent_lengths() {
        for (count, size, wire) in [
            (2, 100, 228),
            (3, 480, 1480),
            (3, 484, 1492),
            (3, 494, 1522),
        ] {
            let mut p = ready_terminal();
            let mut value = [0; 494];
            let mut packet = [0; pl::SLIO_FT2_TX_MAX_PLAIN as usize];
            for i in 0..count {
                for (j, byte) in value.iter_mut().enumerate() {
                    *byte = (i + j) as u8;
                }
                assert!(unsafe { queue_notify(&raw mut p, 1, &value[..size]) });
            }
            // Use the real queue and SSAP serializer. The long case checks
            // the proposed wire budget, not admission on the current board.
            let q = unsafe {
                &mut *(&raw mut p.terminal_tx).cast::<sle_controller::sdu_queue::Queue>()
            };
            let len = q.offer_aggregate(wire - HEADER_LEN - pairing::MIC_BYTES, &mut packet);
            assert_eq!(len + pairing::MIC_BYTES, wire);
            let mut received = 0;
            Receiver::new(520)
                .feed(&packet[..len], |sdu, parts| {
                    let body = sle_host::dtap::payload(sle_host::dtap::SSAP, sdu).unwrap();
                    assert_eq!(parts, 1);
                    assert_eq!(&body[..4], &[15, 3, 2, 0]);
                    assert_eq!(&body[4..6], &(size as u16).to_le_bytes());
                    assert_eq!(body.len(), 6 + size);
                    for (j, &byte) in body[6..].iter().enumerate() {
                        assert_eq!(byte, (received + j) as u8);
                    }
                    received += 1;
                })
                .unwrap();
            assert_eq!(received, count);
            assert!(q.accept());
            assert!(q.is_empty());
        }
    }

    #[test]
    fn full_ft2_group_keeps_an_over_budget_tail_for_the_next_event() {
        for (last, accepted) in [(495, 3), (496, 2)] {
            let mut p = ready_terminal();
            for len in [494, 495, last] {
                assert!(unsafe { queue_notify(&raw mut p, 1, &[0; 496][..len]) });
            }
            let q = unsafe {
                &mut *(&raw mut p.terminal_tx).cast::<sle_controller::sdu_queue::Queue>()
            };
            let mut out = [0; pl::SLIO_FT2_TX_MAX_PLAIN as usize];
            let budget = out.len() - HEADER_LEN;
            let n = q.offer_aggregate(budget, &mut out);
            assert_eq!(n, if accepted == 3 { 1520 } else { 1013 });
            assert!(q.accept());
            assert_eq!(q.len(), 3 - accepted);
            if accepted == 2 {
                assert_eq!(q.offer_aggregate(budget, &mut out), last + 12);
                assert!(q.accept());
            }
            assert!(q.is_empty());
        }
    }

    #[test]
    fn binary_stdin_preserves_split_frames_and_fits_encrypted_ft2() {
        let mut p = ready_terminal();
        let queue = (&raw mut p.terminal_tx).cast();
        let mut pipe = [0; 2];
        let frame = [235, 0, 0, b'\n', b'\r', 255];
        let mut tail = [0; 231 + 2 + 512 + 2];
        tail[231..233].copy_from_slice(&512u16.to_le_bytes());
        unsafe {
            assert_eq!(os::pipe2(pipe.as_mut_ptr(), os::O_NONBLOCK as i32), 0);
            let mut start = 0;
            for end in [1, frame.len()] {
                let chunk = &frame[start..end];
                assert_eq!(
                    os::write(pipe[1], chunk.as_ptr().cast(), chunk.len()),
                    chunk.len() as isize
                );
                poll_binary_stdin(&raw mut p, pipe[0], 1);
                assert!(p.reason.is_null());
                assert_eq!(terminal::terminal_sdu_queue_count(queue), 0);
                start = end;
            }
            assert_eq!(
                os::write(pipe[1], tail.as_ptr().cast(), tail.len()),
                tail.len() as isize
            );
            poll_binary_stdin(&raw mut p, pipe[0], 1);
            assert!(!p.reason.is_null());
            assert_eq!(CStr::from_ptr(p.reason), c"terminal_user_stop");
            assert_eq!(terminal::terminal_sdu_queue_count(queue), 2);
            for fd in pipe {
                assert_eq!(os::close(fd), 0);
            }

            let mut pdu = [0; 251];
            let len = terminal::terminal_sdu_queue_offer(queue, 245, pdu.as_mut_ptr(), pdu.len());
            assert_eq!(len, 247);
            let mut pair = runtime::terminal_runtime {
                bound: 1,
                ..Default::default()
            };
            pair.pair.state = pairing_abi::terminal_pair_t_state_TERMINAL_T_ENCRYPTED;
            pair.pair.external_cipher = 1;
            pair.pair.tx_secure = 1;
            let mut tx = runtime::sle_link_tx_t {
                data: pdu.as_ptr(),
                len: len as u16,
                ..Default::default()
            };
            assert_eq!(pairing::terminal_runtime_tx(&mut pair, &mut tx), 0);
            assert_eq!(tx.mic_bytes, 4);
            assert_eq!(usize::from(tx.len) + usize::from(tx.mic_bytes), 251);
            let mut delivered = 0;
            Receiver::new(245)
                .feed(&pdu[..len], |sdu, fragments| {
                    assert_eq!((sdu.len(), fragments), (245, 1));
                    assert_eq!(&sdu[10..14], &frame[2..]);
                    assert_eq!(&sdu[14..], &tail[..231]);
                    delivered += 1;
                })
                .unwrap();
            assert_eq!(delivered, 1);
        }
    }

    #[test]
    fn binary_stdin_resumes_at_watermark_and_rejects_oversize_header() {
        let mut p = ready_terminal();
        let queue = (&raw mut p.terminal_tx).cast();
        let mut pipe = [0; 2];
        let mut frames = [0; 29 * 3 + 2];
        let (packets, header) = frames.as_chunks_mut::<3>();
        for frame in packets {
            frame[0] = 1;
        }
        header.copy_from_slice(&513u16.to_le_bytes());
        unsafe {
            assert_eq!(os::pipe2(pipe.as_mut_ptr(), os::O_NONBLOCK as i32), 0);
            assert_eq!(
                os::write(pipe[1], frames.as_ptr().cast(), frames.len()),
                frames.len() as isize
            );
            poll_binary_stdin(&raw mut p, pipe[0], 1);
            assert!(p.reason.is_null());
            assert_eq!(terminal::terminal_sdu_queue_count(queue), 28);
            for _ in 0..2 {
                let mut pdu = [0; 13];
                assert_eq!(
                    terminal::terminal_sdu_queue_offer(queue, 245, pdu.as_mut_ptr(), pdu.len()),
                    13
                );
                assert_eq!(terminal::terminal_sdu_queue_accept(queue), 0);
            }
            poll_binary_stdin(&raw mut p, pipe[0], 1);
            assert!(!p.reason.is_null());
            assert_eq!(CStr::from_ptr(p.reason), c"terminal_input_overflow");
            assert_eq!(terminal::terminal_sdu_queue_count(queue), 27);
            for fd in pipe {
                assert_eq!(os::close(fd), 0);
            }
        }
    }
}
