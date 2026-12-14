// SPDX-License-Identifier: AGPL-3.0-only

//! PL G client: CMTC, MTU exchange, discovery and one-shot or paced writes.
use core::{
    ffi::{CStr, c_char, c_void},
    ptr::{self, addr_of_mut},
    slice,
};
use sle_controller::sdu::{self, Receiver};
use sle_crypto::engine_abi as a;
use sle_host::{
    cmtc, dtap,
    ssap::{
        Codec, Write, WriteItem,
        client::{self, WriteReply},
    },
};

const TX_MAX: usize = a::SLE_G_SSAP_TX_MAX as usize;
const SLOTS: usize = a::SLE_G_SSAP_TX_SLOTS as usize;
const WRITE_MAX: usize = a::SLE_G_SSAP_WRITE_MAX as usize;
const TIMEOUT: i64 = a::SLE_G_SSAP_WRITE_TIMEOUT_NS as i64;
const IDLE: i32 = 0;
const FINDING: i32 = 1;
const WRITING: i32 = 2;
const DONE: i32 = 3;
const READY: i32 = 4;

const EXCHANGE_RSP: u8 = a::sle_ssap_opcode_t_SLE_SSAP_EXCHANGE_INFO_RSP as u8;
const FIND_RSP: u8 = a::sle_ssap_opcode_t_SLE_SSAP_FIND_STRUCTURE_RSP as u8;
const WRITE_REQ: u8 = a::sle_ssap_opcode_t_SLE_SSAP_WRITE_REQ as u8;
const WRITE_RSP: u8 = a::sle_ssap_opcode_t_SLE_SSAP_WRITE_RSP as u8;
const ERROR_RSP: u8 = a::sle_ssap_opcode_t_SLE_SSAP_ERROR_RSP as u8;
const COMPLETE: u8 = a::SLE_SSAP_FRAG_NONE as u8;

macro_rules! record {
    ($s:expr, $kind:expr, $fmt:expr $(, $arg:expr)* $(,)?) => {
        ((*$s).log.unwrap())((*$s).log_ctx, $kind.as_ptr(), $fmt.as_ptr() $(, $arg)*)
    };
}

unsafe fn queue(s: *mut a::sle_g_ssap, link: *mut a::sle_link_t, pdu: &[u8]) -> bool {
    unsafe {
        // Slots stay in place until the link releases the corresponding PDU.
        for i in 0..SLOTS {
            let dst = addr_of_mut!((*s).tx[i]).cast::<u8>();
            if (*s).tx_used[i] != 0 && a::sle_link_buffer_referenced(link, dst) != 0 {
                continue;
            }
            ptr::copy_nonoverlapping(pdu.as_ptr(), dst, pdu.len());
            if a::sle_link_push(link, a::SLE_PTYPE_DATA as u8, dst, pdu.len() as u16) != 0 {
                (*s).tx_used[i] = 0;
                return false;
            }
            (*s).tx_used[i] = 1;
            (*s).tx_write_seq[i] = -1;
            (*s).last_slot = i as i32;
            return true;
        }
        false
    }
}

unsafe fn queue_cmtc(s: *mut a::sle_g_ssap, link: *mut a::sle_link_t, sdu: &[u8]) -> bool {
    unsafe {
        let mut b = [0; TX_MAX];
        let n = sdu::fragment(sdu, &mut 0, TX_MAX - 2, &mut b);
        n != 0 && queue(s, link, &b[..n])
    }
}

unsafe fn queue_ssap(
    s: *mut a::sle_g_ssap,
    link: *mut a::sle_link_t,
    pdu: &[u8],
    what: &CStr,
) -> bool {
    unsafe {
        if pdu.is_empty() {
            return false;
        }
        let mut sdu = [0; TX_MAX - 2];
        let Some(payload) = dtap::frame_mut(dtap::SSAP, pdu.len(), &mut sdu) else {
            return false;
        };
        payload.copy_from_slice(pdu);
        let mut b = [0; TX_MAX];
        let n = sdu::fragment(
            &sdu[..pdu.len() + dtap::HEADER_LEN],
            &mut 0,
            TX_MAX - 2,
            &mut b,
        );
        if !queue(s, link, &b[..n]) {
            return false;
        }
        let mut h = [0; 2 * TX_MAX + 1];
        crate::g_engine::hex(&mut h, b.as_ptr(), n);
        record!(
            s,
            c"ssap_queued",
            c",\"what\":\"%s\",\"bytes\":\"%s\"",
            what.as_ptr(),
            h.as_ptr()
        );
        true
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_g_ssap_init(
    s: *mut a::sle_g_ssap,
    cfg: *const a::sle_g_ssap_cfg,
    log: a::sle_g_ssap_log,
    ctx: *mut c_void,
) -> i32 {
    unsafe {
        let cfg = *cfg;
        if cfg.mtu < 23
            || log.is_none()
            || (!cfg.write.is_null()
                && !(1..=WRITE_MAX).contains(&CStr::from_ptr(cfg.write).count_bytes()))
            || (cfg.events != 0
                && (cfg.events > 48_000
                    || !(1..=48_000).contains(&cfg.every)
                    || !cfg.write.is_null()
                    || !(8..=WRITE_MAX as u32).contains(&cfg.write_len)
                    || cfg.records.is_null()))
        {
            return -1;
        }
        ptr::write_bytes(s, 0, 1);
        (*s).cfg = cfg;
        (*s).log = log;
        (*s).log_ctx = ctx;
        sle_g_ssap_begin(s);
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_g_ssap_begin(s: *mut a::sle_g_ssap) {
    unsafe {
        (*s).cmtc_queued = 0;
        (*s).probe_queued = 0;
        (*s).validated = 0;
        (*s).write_verified = 0;
        (*s).failed = 0;
        (*s).state = IDLE;
        (*s).peer_mtu = 0;
        (*s).prop_handle = 0;
        (*s).write_deadline_ns = 0;
        (*s).cmtc_rsp = 0;
        (*s).cmtc_replied = 0;
        (*s).writes_queued = 0;
        (*s).rsp_verified = 0;
        (*s).rsp_mismatch = 0;
        (*s).timeouts = 0;
        (*s).first_k = -1;
        (*s).event_k = 0;
        (*s).now_ns = 0;
        (*s).failure = ptr::null();
        (*s).tx_write_seq = [-1; SLOTS];
        (*s).tx_used = [0; SLOTS];
        addr_of_mut!((*s).sdu_rx)
            .cast::<Receiver>()
            .write(Receiver::new(usize::from((*s).cfg.mtu) + 4));
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_g_ssap_link_up(s: *mut a::sle_g_ssap, link: *mut a::sle_link_t) {
    unsafe {
        if !queue_cmtc(s, link, &cmtc::request(0)) {
            (*s).failed = 1;
            return;
        }
        (*s).cmtc_queued = 1;
        record!(
            s,
            c"cmtc_capability_req_queued",
            c",\"identifier\":0,\"bitmap\":%u",
            a::SLE_CMTC_BITMAP
        );
    }
}

unsafe fn stream_timeout(s: *mut a::sle_g_ssap) {
    unsafe {
        (*s).timeouts += u32::from((*s).failed == 0);
        (*s).failed = 1;
        (*s).failure = c"ssap_write_timeout".as_ptr();
    }
}

unsafe fn value(s: *mut a::sle_g_ssap) -> *const c_char {
    unsafe {
        if (*s).cfg.events != 0 {
            addr_of_mut!((*s).value).cast()
        } else {
            (*s).cfg.write
        }
    }
}

unsafe fn queue_write(s: *mut a::sle_g_ssap, link: *mut a::sle_link_t) -> bool {
    unsafe {
        let data = CStr::from_ptr(value(s)).to_bytes();
        let w = Write {
            fragment: COMPLETE,
            item: WriteItem {
                handle: (*s).prop_handle,
                r#type: 0,
                value: data.as_ptr(),
                value_len: data.len() as u16,
            },
            ..Write::default()
        };
        let mut pdu = [0; 80];
        let n = w.encode(WRITE_REQ, data, &mut pdu).unwrap_or(0);
        if !queue_ssap(s, link, &pdu[..n], c"write_req") {
            return false;
        }
        (*s).state = WRITING;
        (*s).write_deadline_ns = 0;
        true
    }
}

unsafe fn queue_paced(s: *mut a::sle_g_ssap, link: *mut a::sle_link_t) -> bool {
    unsafe {
        let index = (*s).writes_queued;
        let k = (*s).event_k;
        let every = i64::from((*s).cfg.every);
        if (*s).first_k < 0 {
            (*s).first_k = k;
        }
        // Reserve a full slot for its response; keep one write outstanding.
        if k + every > i64::from((*s).cfg.events) || k < (*s).first_k + i64::from(index) * every {
            return true;
        }
        let len = (*s).cfg.write_len as usize;
        a::snprintf(
            addr_of_mut!((*s).value).cast(),
            (WRITE_MAX + 1) as _,
            c"w1%06u".as_ptr(),
            index,
        );
        let dst = addr_of_mut!((*s).value).cast::<c_char>();
        ptr::write_bytes(dst.add(8), b'x', len - 8);
        dst.add(len).write(0);
        if !queue_write(s, link) {
            (*s).failed = 1;
            return false;
        }
        let mut row = a::sle_g_ssap_write_record {
            queued_k: k,
            queued_ns: (*s).now_ns,
            response_k: -1,
            ..Default::default()
        };
        ptr::copy_nonoverlapping(dst, row.value.as_mut_ptr(), len + 1);
        (*s).cfg.records.add(index as usize).write(row);
        (*s).tx_write_seq[(*s).last_slot as usize] = index as i32;
        (*s).writes_queued += 1;
        (*s).write_deadline_ns = (*s).now_ns + TIMEOUT;
        true
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_g_ssap_pre_event(
    s: *mut a::sle_g_ssap,
    link: *mut a::sle_link_t,
    valid: u32,
    now: i64,
    reason: *mut *const c_char,
) -> i32 {
    unsafe {
        (*s).event_k = a::sle_link_last_event(link) + 1;
        (*s).now_ns = now;
        if (*s).failed != 0 {
            reason.write(if (*s).failure.is_null() {
                c"ssap_failed".as_ptr()
            } else {
                (*s).failure
            });
            return -1;
        }
        let paced = (*s).cfg.events != 0;
        if (*s).state == WRITING {
            if (*s).write_deadline_ns == 0 {
                (*s).write_deadline_ns = now + TIMEOUT;
            }
            if now > (*s).write_deadline_ns {
                if paced {
                    stream_timeout(s);
                }
                reason.write(c"ssap_write_timeout".as_ptr());
                return -1;
            }
        }
        if paced
            && (*s).state == READY
            && (*s).cmtc_rsp != 0
            && (*s).cmtc_replied != 0
            && ((*s).writes_queued != 0 || a::sle_link_idle(link) != 0)
            && !queue_paced(s, link)
        {
            reason.write(c"ssap_write_queue".as_ptr());
            return -1;
        }
        if (*s).probe_queued != 0 || valid < 2 {
            return 0;
        }
        let mut pdu = [0; 32];
        let n = client::exchange_request((*s).cfg.mtu, &mut pdu).unwrap_or(0);
        if !queue_ssap(s, link, &pdu[..n], c"exchange_info_req") {
            reason.write(c"ssap_probe_queue".as_ptr());
            return -1;
        }
        (*s).probe_queued = 1;
        0
    }
}

unsafe fn on_cmtc(s: *mut a::sle_g_ssap, link: *mut a::sle_link_t, pdu: &[u8]) {
    unsafe {
        if pdu.get(4) == Some(&2) {
            let parsed = cmtc::parse_response(pdu);
            let (id, mtu, version) = parsed.unwrap_or_default();
            let error: i32 = if parsed.is_some() { 0 } else { -1 };
            record!(
                s,
                c"cmtc_capability_peer_rsp",
                c",\"identifier\":%u,\"mps\":%u,\"version\":%u,\"error\":%d",
                u32::from(id),
                u32::from(mtu),
                u32::from(version),
                error
            );
            if error != 0 {
                (*s).failed = 1;
            } else {
                (*s).cmtc_rsp = 1;
            }
            return;
        }
        let response = cmtc::reply(pdu);
        let error: i32 = if response.is_some() { 0 } else { -1 };
        record!(
            s,
            c"cmtc_capability_req",
            c",\"identifier\":%u,\"error\":%d",
            u32::from(pdu.get(5).copied().unwrap_or(0)),
            error
        );
        if response.is_some_and(|rsp| queue_cmtc(s, link, &rsp)) {
            (*s).cmtc_replied = 1;
        } else {
            (*s).failed = 1;
        }
    }
}

unsafe fn on_write(s: *mut a::sle_g_ssap, msg: &[u8]) {
    unsafe {
        let value = CStr::from_ptr(value(s)).to_bytes();
        let reply = client::write_reply(msg, (*s).prop_handle, value);
        let ok = matches!(reply, Some(WriteReply::Ack | WriteReply::Echo));
        let status = match reply {
            Some(WriteReply::Status(code)) => Some(code),
            _ => None,
        };
        record!(
            s,
            c"ssap_write_rsp",
            c",\"ok\":%s,\"status\":%d",
            if ok { c"true" } else { c"false" }.as_ptr(),
            status.map_or(-1, i32::from)
        );
        if (*s).cfg.events != 0 {
            if (*s).now_ns > (*s).write_deadline_ns {
                stream_timeout(s);
                return;
            }
            if !ok {
                (*s).rsp_mismatch += 1;
                (*s).failed = 1;
                (*s).failure = c"ssap_write_mismatch".as_ptr();
                return;
            }
            let row = &mut *(*s).cfg.records.add((*s).rsp_verified as usize);
            (*s).rsp_verified += 1;
            row.response_k = (*s).event_k;
            row.response_ns = (*s).now_ns;
            row.verified = 1;
            row.echo = i32::from(reply == Some(WriteReply::Echo));
            (*s).state = READY;
            (*s).write_verified = 1;
            (*s).write_deadline_ns = 0;
        } else if ok {
            (*s).state = DONE;
            (*s).write_verified = 1;
        } else if status.is_some_and(|e| e != 0) {
            (*s).state = DONE;
        } else {
            (*s).failed = 1;
        }
    }
}

unsafe fn on_sdu(s: *mut a::sle_g_ssap, link: *mut a::sle_link_t, sdu: &[u8]) {
    unsafe {
        if sdu.starts_with(&[2, 0]) {
            on_cmtc(s, link, sdu);
            return;
        }
        let Some(msg) = dtap::payload(dtap::SSAP, sdu).filter(|msg| msg.len() >= 2) else {
            record!(s, c"ssap_rx_unparsed", c",\"len\":%zu", sdu.len());
            return;
        };
        let opcode = msg[0];
        record!(
            s,
            c"ssap_rx",
            c",\"opcode\":%u,\"len\":%zu",
            u32::from(opcode),
            msg.len()
        );
        let paced = (*s).cfg.events != 0;
        let writes = paced || !(*s).cfg.write.is_null();
        if opcode == EXCHANGE_RSP && (*s).probe_queued != 0 && (*s).validated == 0 {
            let mtu = client::peer_mtu(msg);
            record!(
                s,
                c"ssap_validation",
                c",\"what\":\"mtu_response\",\"ok\":%s,\"mtu\":%u",
                if mtu.is_some() { c"true" } else { c"false" }.as_ptr(),
                u32::from(mtu.unwrap_or(0))
            );
            let Some(mtu) = mtu else {
                (*s).failed = 1;
                return;
            };
            (*s).validated = 1;
            (*s).peer_mtu = mtu.min((*s).cfg.mtu);
            if !writes {
                (*s).state = DONE;
            }
        }
        if !writes {
            return;
        }
        match (opcode, (*s).state) {
            (EXCHANGE_RSP, IDLE) if (*s).validated != 0 => {
                let mut buf = [0; 32];
                let n = client::discover_properties(&mut buf).unwrap_or(0);
                if queue_ssap(s, link, &buf[..n], c"find_structure_req") {
                    (*s).state = FINDING;
                } else {
                    (*s).failed = 1;
                }
            }
            (FIND_RSP, FINDING) => {
                let Some(handle) = client::first_property_handle(msg) else {
                    if paced {
                        (*s).failed = 1;
                    }
                    return;
                };
                (*s).prop_handle = handle;
                if handle == 0 {
                    if paced {
                        (*s).failed = 1;
                    }
                    return;
                }
                record!(s, c"ssap_property", c",\"handle\":%u", u32::from(handle));
                if paced {
                    (*s).state = READY;
                } else if !queue_write(s, link) {
                    (*s).failed = 1;
                }
            }
            (WRITE_RSP, WRITING) => on_write(s, msg),
            (ERROR_RSP, state) => {
                record!(s, c"ssap_error_rsp", c",\"state\":%d", state);
                (*s).failed = 1;
            }
            (WRITE_RSP, _) if paced => {
                (*s).rsp_mismatch += 1;
                (*s).failed = 1;
                (*s).failure = c"ssap_write_unexpected_rsp".as_ptr();
            }
            _ => {}
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_g_ssap_arrival(s: *mut a::sle_g_ssap, k: i64, now: i64) {
    unsafe {
        (*s).event_k = k;
        (*s).now_ns = now;
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_g_ssap_tx_sequence(s: *const a::sle_g_ssap, data: *const u8) -> i32 {
    unsafe {
        for i in 0..SLOTS {
            if ptr::eq(data, core::ptr::addr_of!((*s).tx[i]).cast()) && (*s).tx_used[i] != 0 {
                return (*s).tx_write_seq[i];
            }
        }
        -1
    }
}

const _: () = {
    assert!(size_of::<Receiver>() == size_of::<a::sle_sdu_rx>());
    assert!(align_of::<Receiver>() == align_of::<a::sle_sdu_rx>());
};

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_g_ssap_deliver(
    s: *mut a::sle_g_ssap,
    link: *mut a::sle_link_t,
    data: *const u8,
    n: usize,
) {
    unsafe {
        let rx = &mut *addr_of_mut!((*s).sdu_rx).cast::<Receiver>();
        let pdu = if data.is_null() || n > isize::MAX as usize {
            &[]
        } else {
            slice::from_raw_parts(data, n)
        };
        // The callback borrows only the service and TX fields, never the receiver.
        if let Err(error) = rx.feed(pdu, |sdu, fragments| {
            let mut hex = [0; 2 * sdu::MAX + 1];
            crate::g_engine::hex(&mut hex, sdu.as_ptr(), sdu.len());
            record!(
                s,
                c"sdu_deliver",
                c",\"len\":%zu,\"fragments\":%u,\"payload\":\"%s\"",
                sdu.len(),
                fragments,
                hex.as_ptr()
            );
            on_sdu(s, link, sdu);
        }) {
            record!(
                s,
                c"sdu_reassembly_error",
                c",\"error\":%d,\"len\":%zu",
                error as i32,
                n
            );
            (*s).failed = 1;
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_g_ssap_done(s: *const a::sle_g_ssap) -> i32 {
    unsafe {
        let s = &*s;
        if s.failed != 0 || s.sdu_rx.pending != 0 || s.validated == 0 {
            return 0;
        }
        if s.cfg.events != 0 {
            i32::from(
                s.cmtc_rsp != 0
                    && s.cmtc_replied != 0
                    && s.state == READY
                    && s.writes_queued != 0
                    && s.writes_queued == s.rsp_verified,
            )
        } else {
            i32::from(s.state == DONE && (s.cfg.write.is_null() || s.write_verified != 0))
        }
    }
}
