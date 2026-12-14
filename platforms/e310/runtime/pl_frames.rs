// SPDX-License-Identifier: AGPL-3.0-only

//! Project retained frame headers into LL observations.
use sle_crypto::pl_abi as a;

pub(super) fn project_header(
    v: &mut a::sle_frame_t,
    connect: bool,
    seed: u32,
    info: u32,
    length: u32,
) {
    v.seed = seed as u8;
    v.length = length as u16;
    v.payload_len = v.length;
    v.crc12_ok = 1;
    if connect {
        v.kind = a::sle_frame_kind_t_SLE_FRAME_CONNECT;
        v.conn_pkt_type = (info & 3) as u8;
        v.conn_empty = ((info >> 2) & 1) as u8;
        v.conn_sn = ((info >> 3) & 1) as u8;
        v.conn_nesn = ((info >> 4) & 1) as u8;
        v.conn_flow = ((info >> 5) & 1) as u8;
        v.conn_mgmt_rx = ((info >> 6) & 1) as u8;
        v.conn_reserved = ((info >> 7) & 3) as u8;
        // Empty A2 has no body CRC. Retained RX requires a valid body otherwise.
        v.has_crc24 = i32::from(length != 0);
        v.crc24_ok = v.has_crc24;
    } else {
        v.kind = a::sle_frame_kind_t_SLE_FRAME_BROADCAST;
        v.broadcast_type = (info & 7) as u8;
        v.packet_type = ((info >> 3) & 7) as u8;
        v.reserved = ((info >> 6) & 63) as u8;
        v.crc24_ok = 1;
        v.has_crc24 = 1;
    }
}
