// SPDX-License-Identifier: AGPL-3.0-only

//! Access profile fields shared with the transitional C ABI.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct AccessResource {
    pub req_offset_us: u16,
    pub req_max_len: u8,
    pub rsp_offset_us: u16,
    pub gt: u8,
    pub count: u8,
    pub req_type: u8,
    pub carry_info: u8,
    pub peer_id_type: u8,
    pub id_present: u8,
    pub peer_id: [u8; 6],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TxIndication {
    pub base_slot: u32,
    pub start_offset_us: u32,
    pub group_period_slots: u16,
    pub event_period_slots: u16,
    pub intra_event_gap_us: u16,
    pub inter_event_gap_us: u16,
    pub event_count: u8,
    pub peer_id: [u8; 6],
    pub peer_id_type: u8,
    pub sleep_clock_accuracy: u8,
    pub first_second: u8,
    pub rsv0: u8,
    pub first_frame_type: u8,
    pub second_frame_type: u8,
    pub first_crc_type: u8,
    pub second_crc_type: u8,
    pub first_feedback: u8,
    pub second_feedback: u8,
    pub sched_slot: u8,
    pub rsv1: u8,
    pub first_lid: u32,
    pub second_lid: u32,
    pub first_bw: u8,
    pub second_bw: u8,
    pub first_pilot: u8,
    pub second_pilot: u8,
    pub first_pdu_max: u16,
    pub second_pdu_max: u16,
    pub first_max_time_offset: u16,
    pub second_max_time_offset: u16,
    pub first_crc_init: u32,
    pub second_crc_init: u32,
    pub latency_groups: u16,
    pub timeout_10ms: u16,
    pub hop_map: [u8; 25],
    pub hop_map_len: u8,
}

pub fn sched_slot_us(code: u8) -> u32 {
    if code <= 4 {
        25 * (u32::from(code) + 1)
    } else {
        0
    }
}
impl AccessResource {
    pub fn window_len_us(&self) -> u32 {
        if self.count == 0 || u32::from(self.rsp_offset_us) < u32::from(self.req_offset_us) + 125 {
            return 0;
        }
        (u32::from(self.rsp_offset_us) - u32::from(self.req_offset_us) - 125)
            / u32::from(self.count)
    }
}
