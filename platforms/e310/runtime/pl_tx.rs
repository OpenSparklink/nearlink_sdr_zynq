// SPDX-License-Identifier: AGPL-3.0-only

//! Transmit frame bytes through the PL event interface.
use sle_crypto::pl_abi as a;

use crate::pl_radio::sle_radio_pl_io_event_tail;
use crate::pl_transport_event::{Event, classify};

const BUSY: i32 = -(a::EBUSY as i32);
const RANGE: i32 = -(a::ERANGE as i32);
const PROTO: i32 = -(a::EPROTO as i32);
const PERM: i32 = -(a::EPERM as i32);
const PENDING: i32 = a::SLE_PL_IO_TX_PENDING as i32;
const PREPARED: i32 = a::SLE_PL_IO_TX_PREPARED as i32;

fn busy(r: &a::sle_radio_pl_io) -> bool {
    r.running == 0 || matches!(r.tx_state, PENDING | PREPARED)
}

fn count_recall(r: &mut a::sle_radio_pl_io, ptype: u32) {
    if r.tx_recall_fd >= 0 {
        if ptype == 4 {
            r.requests_fired += 1;
        } else {
            r.markers_fired += 1;
        }
    }
}

unsafe fn a1_event(
    r: *mut a::sle_radio_pl_io,
    first: i64,
    seed: u32,
    info: u32,
    ptype: u32,
    payload: *const u8,
    n: usize,
) -> i32 {
    unsafe {
        let guard = a::SLE_PL_IO_EVENT_A1_GUARD;
        if first < i64::from(guard) {
            return RANGE;
        }
        let start = first as u64;
        let samples = sle_radio_pl_io_tx_samples(n) as u64;
        let mut end = start + samples + 4000 + 1;
        let by = start - u64::from(guard);
        let mut ev = a::slio_event {
            slot_origin_sample: start.to_le(),
            tx_target_sample: start.to_le(),
            event_end_sample: end.to_le(),
            submit_by_sample: by.to_le(),
            radio_ready_by_sample: by.to_le(),
            tx_seed: (seed as u16).to_le(),
            time_valid: 9u32.to_le(),
            schedule_gen: 1u64.to_le(),
            action: (a::SLIO_TX_ONLY as u16).to_le(),
            rx_limit: 1u16.to_le(),
            radio_mode: 1u16.to_le(),
            guard_samples: guard.to_le(),
            ..Default::default()
        };
        let mut m = a::slio_event_metadata {
            info,
            flags: a::SLIO_PS_RADIO_READY | a::SLIO_PS_CAL_VALID,
            calibration_gen: 1,
            epoch_base: (*r).base,
            calibration_start: start,
            calibration_end: end,
            ..Default::default()
        };
        if (*r).io_backend.retained != 0 {
            let rc = sle_radio_pl_io_event_tail(r);
            if rc != 0 {
                return rc;
            }
            // Hold the initial 0..512 sample self-leakage range outside rx_open.
            let open = if (*r).retained.a1_open > 0 {
                (*r).retained.a1_open as u64
            } else {
                start + crate::wave::radio_sync_in_wave() as u64 + 513
            };
            let close = if (*r).retained.a1_close > 0 {
                (*r).retained.a1_close as u64
            } else {
                open + 4
            };
            let receive_end =
                if ptype == sle_crypto::engine_abi::SLE_PTYPE_AUX && (*r).retained.a1_close > 0 {
                    use sle_controller::access_policy::ACCESS_REQUEST_MAX;
                    use sle_controller::clock::{frame_air_ns, ns_to_samples};
                    // The window bounds frame start. Keep the EVENT alive through the body and CRC.
                    close
                        + ns_to_samples(frame_air_ns(ACCESS_REQUEST_MAX.into(), false), 4_000_000)
                            as u64
                } else {
                    close
                };
            end = receive_end.max(start + samples + u64::from((*r).event_tail))
                + u64::from(a::SLE_PL_IO_RETAINED_END_MARGIN);
            ev.action = (a::SLIO_TX_FIRST_RX as u16).to_le();
            ev.rx_open_sample = open.to_le();
            ev.rx_close_sample = close.to_le();
            ev.event_end_sample = end.to_le();
            ev.rx_seed = (seed as u16).to_le();
            ev.time_valid = 11u32.to_le();
            m.flags |= a::SLIO_PS_RX_ARMED;
            m.calibration_end = end;
        }
        let rc = a::sle_radio_pl_io_event_submit(
            r, &ev, &m, 0xff_ffff, 0x55_5555, seed, info, payload, n as _,
        );
        if rc == 0 || (*r).io_backend.event_pending != 0 {
            count_recall(&mut *r, ptype);
        }
        rc
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_tx(
    r: *mut a::sle_radio_pl_io,
    first: i64,
    seed: u32,
    btype: u32,
    ptype: u32,
    payload: *const u8,
    n: usize,
) -> i32 {
    unsafe {
        let radio = &mut *r;
        if radio.recall_fd >= 0 {
            if radio.nslots == 0
                || radio.tx_recall_fd < 0
                || radio.rx_mhz != radio.tx_mhz
                || seed != radio.seed
            {
                return PERM;
            }
            if (btype, ptype, n, seed, radio.tx_mhz) == (0, 0, 16, 77, 2424) {
                if radio.markers_fired >= 48 {
                    return -(a::EDQUOT as i32);
                }
            } else if (btype, ptype, n) != (1, 4, 84) || seed >= 76 || radio.requests_fired != 0 {
                return PERM;
            }
        }
        if busy(radio) {
            return BUSY;
        }
        if crate::pl_connection_rate::relative(radio, first).is_none() {
            return RANGE;
        };
        if !(1..=255).contains(&n) || btype > 7 || ptype > 7 || payload.is_null() {
            return RANGE;
        }
        let info = btype | ptype << 3 | (n as u32) << 12;
        a1_event(r, first, seed, info, ptype, payload, n)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_reply_status(
    r: *mut a::sle_radio_pl_io,
    s: *mut a::sle_radio_pl_io_reply_st,
) -> i32 {
    unsafe {
        if (*r).io_backend.event_selected == 0 {
            return -(a::EOPNOTSUPP as i32);
        }
        let rc = a::sle_radio_pl_io_event_poll(r);
        if rc < 0 {
            return rc;
        }
        s.write(a::sle_radio_pl_io_reply_st {
            anchor: -1,
            body_anchor: -1,
            first: -1,
            ..Default::default()
        });
        if rc == 0 {
            return 0;
        }
        let r = &*r;
        let w = &r.io_backend.terminal;
        let s = &mut *s;
        let class = if r.io_backend.retained != 0
            && w.status == a::SLIO_FAILED
            && w.reason == a::SLIO_REASON_NO_CREDIT
        {
            Event::NoReply
        } else {
            classify(w)
        };
        s.terminal = 1;
        if matches!(class, Event::NoReply | Event::Mismatch | Event::PrepareLate) {
            s.result = a::SLE_PL_IO_REPLY_SILENT + if class == Event::Mismatch { 3 } else { 4 };
            return 0;
        }
        if r.io_backend.tx_lmac != 0 {
            if class != Event::Ok || w.flags & a::SLIO_EVENT_FIRST_VALID == 0 {
                return PROTO;
            }
            s.result = a::SLE_PL_IO_REPLY_PLAYED;
        } else {
            if class != Event::Ok || w.flags & a::SLIO_EVENT_REPLY_VALID == 0 {
                return PROTO;
            }
            s.flipped = i32::from(w.reply_flags & a::PL_IO_PHY_REPLY_FLIPPED != 0);
            s.admitted_record = i32::from(w.reply_flags & a::PL_IO_PHY_REPLY_ADMITTED_RECORD != 0);
            s.result = w.reply_code;
            s.exec = w.exec_word;
            s.tail = w.tail_samples;
            s.counts = w.counts;
        }
        s.peer_info = w.peer_info;
        s.anchor = if w.anchor_sample == 0 {
            -1
        } else {
            crate::pl_connection_rate::logical(r, w.anchor_sample as i64)
        };
        s.body_anchor = if w.body_sample == 0 {
            -1
        } else {
            crate::pl_connection_rate::logical(r, w.body_sample as i64)
        };
        s.first = crate::pl_connection_rate::logical(r, w.first_sample as i64);
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_tx_poll(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe {
        if (*r).tx_state != PENDING {
            return 0;
        }
        a::sle_radio_pl_io_event_poll(r).min(0)
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn sle_radio_pl_io_tx_samples(n: usize) -> i64 {
    4 * (8 * n as i64 + 88) + 56
}
/// Duration of the emitted stream on the 4 MHz event timeline. The last FT2
/// sample is at (raw_count - 1)/4, including the filter tail.
pub(crate) fn a2_wave_ticks(
    wire_octets: usize,
    frame_type: u8,
    bandwidth: u8,
    pilot4: bool,
) -> i64 {
    if frame_type == 1 {
        (crate::pl_connection_rate::ft2_dac_samples(wire_octets as u32, bandwidth, pilot4) + 3) / 4
    } else {
        sle_radio_pl_io_tx_samples_a2(wire_octets, 0)
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_radio_pl_io_tx_samples_a2(n: usize, crc32: i32) -> i64 {
    4 * (if n == 0 {
        64
    } else {
        8 * n as i64 + if crc32 != 0 { 96 } else { 88 }
    }) + 56
}
