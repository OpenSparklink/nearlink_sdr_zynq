// SPDX-License-Identifier: AGPL-3.0-only

//! WS63 1.10.108 CMTC capability profile. See sle_cmtc.h for standard mapping.
const REQUEST: [u8; 12] = [2, 0, 8, 0, 1, 0, 4, 0, 0xa0, 0, 0, 0];
const RESPONSE: [u8; 16] = [2, 0, 12, 0, 2, 0, 8, 0, 0xa0, 0, 0, 0, 90, 0, 1, 1];
pub fn request(identifier: u8) -> [u8; 12] {
    let mut data = REQUEST;
    data[5] = identifier;
    data
}
pub fn reply(request: &[u8]) -> Option<[u8; 16]> {
    if !matches(request, &REQUEST, 12) {
        return None;
    }
    let mut data = RESPONSE;
    data[5] = request[5];
    Some(data)
}
pub fn parse_response(response: &[u8]) -> Option<(u8, u16, u16)> {
    if !matches(response, &RESPONSE, 12) {
        return None;
    }
    Some((
        response[5],
        u16::from_le_bytes([response[12], response[13]]),
        u16::from_le_bytes([response[14], response[15]]),
    ))
}
fn matches(data: &[u8], template: &[u8], fixed: usize) -> bool {
    data.len() == template.len()
        && data[..5] == template[..5]
        && data[6..fixed] == template[6..fixed]
}
pub fn request_pdu(pdu: &[u8]) -> bool {
    pdu.len() == 14 && pdu[..2] == [12 << 3, 0] && matches(&pdu[2..], &REQUEST, 12)
}
pub fn response_pdu(pdu: &[u8]) -> bool {
    pdu.len() == 18 && pdu[..2] == [16 << 3, 0] && parse_response(&pdu[2..]).is_some()
}
