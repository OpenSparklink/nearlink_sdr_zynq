// SPDX-License-Identifier: AGPL-3.0-only

//! Transitional ABI for broadcast access payloads and TLVs.
use core::{ptr, slice};
use sle_controller::{
    access::{self, Broadcast, RequestInfo, ResourceWord, ResponseInfo},
    frame,
    profile::{self, AccessResource, TxIndication},
};
unsafe fn input<'a>(p: *const u8, n: usize) -> &'a [u8] {
    if n == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(p, n) }
    }
}
unsafe fn initialized_output<'a>(p: *mut u8, n: usize) -> &'a mut [u8] {
    if n == 0 {
        return &mut [];
    }
    unsafe {
        p.write_bytes(0, n);
        slice::from_raw_parts_mut(p, n)
    }
}
unsafe fn copy_output(out: *mut u8, bytes: &[u8], n: usize) -> usize {
    if n != 0 {
        unsafe {
            ptr::copy_nonoverlapping(bytes.as_ptr(), out, n);
        }
    }
    n
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_bcast_pdu_init(out: *mut Broadcast) {
    unsafe {
        out.write_bytes(0, 1);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_bcast_pdu_parse(p: *const u8, n: usize, out: *mut Broadcast) -> i32 {
    let mut value = Broadcast::default();
    let status = value.parse(unsafe { input(p, n) });
    unsafe {
        out.write(value);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_bcast_pdu_build(
    p: *const Broadcast,
    out: *mut u8,
    cap: usize,
) -> usize {
    let mut buf = [0; 255];
    let n = unsafe { (*p).build(&mut buf[..cap.min(255)]) };
    unsafe { copy_output(out, &buf, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_bcast_pdu_add_tlv(
    p: *mut Broadcast,
    kind: u8,
    data: *const u8,
    len: usize,
) -> i32 {
    if len > 255 {
        return access::RANGE;
    }
    let mut value = [0; 255];
    value[..len].copy_from_slice(unsafe { input(data, len) });
    unsafe { (*p).add(kind, &value[..len]) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_bcast_pdu_find_tlv(
    p: *const Broadcast,
    kind: u8,
    len: *mut usize,
) -> *const u8 {
    match unsafe { (*p).find(kind) } {
        None => ptr::null(),
        Some((offset, n)) => {
            if !len.is_null() {
                unsafe {
                    len.write(n);
                }
            }
            unsafe { ptr::addr_of!((*p).data).cast::<u8>().add(offset) }
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_resource_word_encode(p: *const ResourceWord, out: *mut u32) -> i32 {
    if out.is_null() {
        return access::RANGE;
    }
    let Some(p) = (unsafe { p.as_ref() }) else {
        return access::RANGE;
    };
    match p.encode() {
        Err(e) => e,
        Ok(word) => {
            unsafe {
                out.write(word);
            }
            access::OK
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_resource_word_decode(word: u32, out: *mut ResourceWord) {
    if !out.is_null() {
        unsafe { out.write(ResourceWord::decode(word)) };
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_resource_word_offset_us(p: *const ResourceWord) -> u32 {
    unsafe { (*p).offset_us() }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_resource_parse(
    p: *const u8,
    n: usize,
    units: *mut AccessResource,
    max: usize,
    count: *mut usize,
) -> i32 {
    let len = max.min(n.saturating_sub(6));
    let units = if len == 0 {
        &mut []
    } else {
        unsafe {
            units.write_bytes(0, len);
            slice::from_raw_parts_mut(units, len)
        }
    };
    match access::resource_parse(unsafe { input(p, n) }, units) {
        Err(e) => e,
        Ok(n) => {
            unsafe {
                count.write(n);
            }
            access::OK
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_resource_build(
    units: *const AccessResource,
    n: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if units.is_null() || n == 0 || cap < 6 {
        return 0;
    }
    let units = unsafe { slice::from_raw_parts(units, n) };
    let needed = 6 + units
        .iter()
        .map(|u| if u.id_present != 0 { 7 } else { 1 })
        .sum::<usize>();
    access::resource_build(units, unsafe { initialized_output(out, cap.min(needed)) })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_window_len_us(p: *const AccessResource) -> u32 {
    unsafe { (*p).window_len_us() }
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_sched_slot_us(code: u8) -> u32 {
    profile::sched_slot_us(code)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_tx_indication_parse(
    p: *const u8,
    n: usize,
    out: *mut TxIndication,
) -> i32 {
    let mut value = TxIndication::default();
    let status = value.parse(unsafe { input(p, n) });
    unsafe {
        write_tx_indication(out, value);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_tx_indication_build(
    p: *const TxIndication,
    out: *mut u8,
    cap: usize,
) -> usize {
    let mut bytes = [0; 75];
    let n = unsafe { (*p).build(&mut bytes[..cap.min(75)]) };
    unsafe { copy_output(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_req_info_parse(
    p: *const u8,
    n: usize,
    out: *mut RequestInfo,
) -> i32 {
    let mut value = RequestInfo::default();
    let status = value.parse(unsafe { input(p, n) });
    unsafe {
        out.write(value);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_req_info_build(
    p: *const RequestInfo,
    out: *mut u8,
    cap: usize,
) -> usize {
    let mut bytes = [0; 6];
    let n = unsafe { (*p).build(&mut bytes[..cap.min(6)]) };
    unsafe { copy_output(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_rsp_info_parse(
    p: *const u8,
    n: usize,
    out: *mut ResponseInfo,
) -> i32 {
    let mut value = ResponseInfo::default();
    let status = value.parse(unsafe { input(p, n) });
    unsafe {
        out.write(value);
    }
    status
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_rsp_info_build(
    p: *const ResponseInfo,
    out: *mut u8,
    cap: usize,
) -> usize {
    let mut bytes = [0; 53];
    let n = unsafe { (*p).build(&mut bytes[..cap.min(53)]) };
    unsafe { copy_output(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_request_build(
    local: *const [u8; 6],
    peer: *const [u8; 6],
    txi: *const TxIndication,
    req: *const RequestInfo,
    out: *mut u8,
    cap: usize,
) -> usize {
    let mut bytes = [0; 255];
    let n = access::request_build(
        unsafe { &*local },
        unsafe { &*peer },
        unsafe { &*txi },
        unsafe { &*req },
        &mut bytes[..cap.min(255)],
    );
    unsafe { copy_output(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_response_build(
    local: *const [u8; 6],
    rsp: *const ResponseInfo,
    out: *mut u8,
    cap: usize,
) -> usize {
    let mut bytes = [0; 255];
    let n = access::response_build(
        unsafe { &*local },
        unsafe { &*rsp },
        &mut bytes[..cap.min(255)],
    );
    unsafe { copy_output(out, &bytes, n) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_encode_frame(
    out: *mut u8,
    cap: usize,
    payload: *const u8,
    n: usize,
    channel: u8,
    btype: u8,
    ptype: u8,
) -> usize {
    if n > 255 || channel > 127 || btype > 7 || ptype > 7 || cap < 88 + 8 * n {
        return 0;
    }
    frame::encode_broadcast(
        unsafe { input(payload, n) },
        channel,
        btype,
        ptype,
        0,
        unsafe { initialized_output(out, 88 + 8 * n) },
    )
}

// C callers compare this wire-profile value bytewise; keep its padding zero.
pub(super) unsafe fn write_tx_indication(out: *mut TxIndication, value: TxIndication) {
    unsafe {
        out.write_bytes(0, 1);
        ptr::addr_of_mut!((*out).base_slot).write(value.base_slot);
        ptr::addr_of_mut!((*out).start_offset_us).write(value.start_offset_us);
        ptr::addr_of_mut!((*out).group_period_slots).write(value.group_period_slots);
        ptr::addr_of_mut!((*out).event_period_slots).write(value.event_period_slots);
        ptr::addr_of_mut!((*out).intra_event_gap_us).write(value.intra_event_gap_us);
        ptr::addr_of_mut!((*out).inter_event_gap_us).write(value.inter_event_gap_us);
        ptr::addr_of_mut!((*out).event_count).write(value.event_count);
        ptr::addr_of_mut!((*out).peer_id).write(value.peer_id);
        ptr::addr_of_mut!((*out).peer_id_type).write(value.peer_id_type);
        ptr::addr_of_mut!((*out).sleep_clock_accuracy).write(value.sleep_clock_accuracy);
        ptr::addr_of_mut!((*out).first_second).write(value.first_second);
        ptr::addr_of_mut!((*out).rsv0).write(value.rsv0);
        ptr::addr_of_mut!((*out).first_frame_type).write(value.first_frame_type);
        ptr::addr_of_mut!((*out).second_frame_type).write(value.second_frame_type);
        ptr::addr_of_mut!((*out).first_crc_type).write(value.first_crc_type);
        ptr::addr_of_mut!((*out).second_crc_type).write(value.second_crc_type);
        ptr::addr_of_mut!((*out).first_feedback).write(value.first_feedback);
        ptr::addr_of_mut!((*out).second_feedback).write(value.second_feedback);
        ptr::addr_of_mut!((*out).sched_slot).write(value.sched_slot);
        ptr::addr_of_mut!((*out).rsv1).write(value.rsv1);
        ptr::addr_of_mut!((*out).first_lid).write(value.first_lid);
        ptr::addr_of_mut!((*out).second_lid).write(value.second_lid);
        ptr::addr_of_mut!((*out).first_bw).write(value.first_bw);
        ptr::addr_of_mut!((*out).second_bw).write(value.second_bw);
        ptr::addr_of_mut!((*out).first_pilot).write(value.first_pilot);
        ptr::addr_of_mut!((*out).second_pilot).write(value.second_pilot);
        ptr::addr_of_mut!((*out).first_pdu_max).write(value.first_pdu_max);
        ptr::addr_of_mut!((*out).second_pdu_max).write(value.second_pdu_max);
        ptr::addr_of_mut!((*out).first_max_time_offset).write(value.first_max_time_offset);
        ptr::addr_of_mut!((*out).second_max_time_offset).write(value.second_max_time_offset);
        ptr::addr_of_mut!((*out).first_crc_init).write(value.first_crc_init);
        ptr::addr_of_mut!((*out).second_crc_init).write(value.second_crc_init);
        ptr::addr_of_mut!((*out).latency_groups).write(value.latency_groups);
        ptr::addr_of_mut!((*out).timeout_10ms).write(value.timeout_10ms);
        ptr::addr_of_mut!((*out).hop_map).write(value.hop_map);
        ptr::addr_of_mut!((*out).hop_map_len).write(value.hop_map_len);
    }
}
