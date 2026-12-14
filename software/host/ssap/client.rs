// SPDX-License-Identifier: AGPL-3.0-only

//! SSAP client exchanges observed with the WS63 fixed-property service.

use super::{Codec, ExchangeInfo, FindStructureReq, Result};

pub fn exchange_request(mtu: u16, out: &mut [u8]) -> Result<usize> {
    ExchangeInfo {
        mtu_present: 1,
        version_present: 1,
        fragment_capable: 1,
        multi_processing: 1,
        mtu,
        version: 1,
        ..Default::default()
    }
    .encode(2, &[], out)
}

/// Return the advertised MTU before applying the client's own limit.
pub fn peer_mtu(msg: &[u8]) -> Option<u16> {
    if msg.first() != Some(&3) {
        return None;
    }
    let (info, _) = ExchangeInfo::decode(0, msg).ok()?;
    (info.mtu_present != 0 && info.mtu >= 23).then_some(info.mtu)
}

pub fn discover_properties(out: &mut [u8]) -> Result<usize> {
    FindStructureReq {
        find_type: 3,
        item_type: 0,
        start_handle: 1,
        end_handle: u16::MAX,
        ..Default::default()
    }
    .encode(4, &[], out)
}

/// Read the first handle from a complete property response.
/// Callers track a reported zero handle separately from an incomplete response.
pub fn first_property_handle(msg: &[u8]) -> Option<u16> {
    match msg {
        [5, control, lo, hi, ..] if control & 3 == 3 => Some(u16::from_le_bytes([*lo, *hi])),
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WriteReply {
    Ack,
    Echo,
    Status(u8),
}

/// Match one outstanding write. The WS63 status form uses control byte 0x0b.
pub fn write_reply(msg: &[u8], handle: u16, value: &[u8]) -> Option<WriteReply> {
    match msg {
        [14, 3] => Some(WriteReply::Ack),
        [14, 3, lo, hi, 0, echo @ ..]
            if u16::from_le_bytes([*lo, *hi]) == handle && echo == value =>
        {
            Some(WriteReply::Echo)
        }
        [14, 0x0b, 1, lo, hi, status] if u16::from_le_bytes([*lo, *hi]) == handle => {
            Some(WriteReply::Status(*status))
        }
        _ => None,
    }
}
