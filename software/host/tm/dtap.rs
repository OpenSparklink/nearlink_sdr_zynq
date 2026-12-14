// SPDX-License-Identifier: AGPL-3.0-only

//! DTAP basic frames carry one channel identifier, zero flags and a 16-bit length.

pub const SSAP: u8 = 0x0a;
pub const HEADER_LEN: usize = 4;

/// Return the complete payload of a basic frame addressed to this channel.
pub fn payload(channel: u8, frame: &[u8]) -> Option<&[u8]> {
    let &[id, 0, lo, hi, ref data @ ..] = frame else {
        return None;
    };
    (id == channel && usize::from(u16::from_le_bytes([lo, hi])) == data.len()).then_some(data)
}

/// Write the header and return the payload area, preserving any data already there.
pub fn frame_mut(channel: u8, len: usize, out: &mut [u8]) -> Option<&mut [u8]> {
    let [lo, hi] = u16::try_from(len).ok()?.to_le_bytes();
    let (header, payload) = out.split_at_mut_checked(HEADER_LEN)?;
    let payload = payload.get_mut(..len)?;
    header.copy_from_slice(&[channel, 0, lo, hi]);
    Some(payload)
}
