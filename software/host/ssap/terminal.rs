// SPDX-License-Identifier: AGPL-3.0-only

//! Fixed-property DTAP/SSAP service used by the interactive terminal.
//! Input is authenticated (unless diagnostic plaintext is enabled) and already
//! deduplicated/reassembled by the link. Errors leave state and output intact.
use crate::dtap;
use crate::ssap::{Codec, ExchangeInfo, FindStructureReq, Write};

pub const SDU_MAX: usize = 1028;
pub const VALUE_MAX: usize = 512;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum Error {
    Argument = -1,
    State = -2,
    Format = -3,
    Unsupported = -4,
    Buffer = -5,
}

#[repr(C)]
pub struct Server {
    pub local_mtu: u16,
    pub mtu: u16,
    pub negotiated: i32,
    pub discovered: i32,
    pub allow_plaintext: i32,
    pub value: [u8; VALUE_MAX],
    pub value_len: usize,
    pub writes: u64,
    pub notifications: u64,
}

impl Default for Server {
    fn default() -> Self {
        Self {
            local_mtu: 0,
            mtu: 0,
            negotiated: 0,
            discovered: 0,
            allow_plaintext: 0,
            value: [0; VALUE_MAX],
            value_len: 0,
            writes: 0,
            notifications: 0,
        }
    }
}

impl Server {
    pub fn new(mtu: u16) -> Result<Self, Error> {
        if !(23..=1024).contains(&mtu) {
            return Err(Error::Argument);
        }
        Ok(Self {
            local_mtu: mtu,
            ..Self::default()
        })
    }

    pub fn receive(
        &mut self,
        encrypted: bool,
        input: &[u8],
        out: &mut [u8],
    ) -> Result<usize, Error> {
        if (!encrypted && self.allow_plaintext == 0) || self.local_mtu < 23 {
            return Err(Error::State);
        }
        let pdu = dtap::payload(dtap::SSAP, input)
            .filter(|pdu| (2..=SDU_MAX - dtap::HEADER_LEN).contains(&pdu.len()))
            .ok_or(Error::Format)?;
        let mut reply = [0u8; SDU_MAX];
        let mut mtu = self.mtu;
        let mut written = None;
        let n = match pdu[0] {
            2 => {
                if self.negotiated != 0 {
                    return Err(Error::State);
                }
                let (request, _) = ExchangeInfo::decode(0, pdu).map_err(|_| Error::Format)?;
                if request.mtu_present == 0 || request.mtu < 23 {
                    return Err(Error::Format);
                }
                mtu = request.mtu.min(self.local_mtu);
                ExchangeInfo {
                    mtu_present: 1,
                    version_present: 1,
                    mtu,
                    version: 1,
                    ..ExchangeInfo::default()
                }
                .encode(3, &[], &mut reply)
                .map_err(|_| Error::Buffer)?
            }
            op => {
                if self.negotiated == 0 {
                    return Err(Error::State);
                }
                if pdu.len() > self.mtu as usize {
                    return Err(Error::Format);
                }
                match op {
                    4 => {
                        let (request, _) =
                            FindStructureReq::decode(op, pdu).map_err(|_| Error::Format)?;
                        if request.find_type != 3
                            || !matches!(request.item_type, 0 | 2)
                            || request.rsp_mode != 0
                            || request.start_handle > 2
                            || request.end_handle < 2
                        {
                            return Err(Error::Unsupported);
                        }
                        // Observed WS63 handle2/UUID2323/property09/descriptor0101.
                        // MIX groups add STD count1 followed by CUS count0.
                        let property: &[u8] = if request.item_type == 2 {
                            &[5, 0x0b, 1, 2, 0, 0x23, 0x23, 9, 0, 0, 0, 1, 1, 0x80]
                        } else {
                            &[5, 3, 2, 0, 0x23, 0x23, 9, 0, 0, 0, 1, 1]
                        };
                        reply[..property.len()].copy_from_slice(property);
                        property.len()
                    }
                    12 | 13 => {
                        if self.discovered == 0 {
                            return Err(Error::State);
                        }
                        let (request, _) = Write::decode(op, pdu).map_err(|_| Error::Format)?;
                        if request.fragment != 3
                            || request.multi != 0
                            || request.oper != 0
                            || request.item.handle != 2
                            || request.item.r#type != 0
                            || request.item.value_len as usize > VALUE_MAX
                        {
                            return Err(Error::Unsupported);
                        }
                        let value = &pdu[5..];
                        written = Some(value);
                        if op == 13 {
                            reply[..5].copy_from_slice(&[14, 3, 2, 0, 0]);
                            reply[5..5 + value.len()].copy_from_slice(value);
                            5 + value.len()
                        } else {
                            0
                        }
                    }
                    _ => return Err(Error::Unsupported),
                }
            }
        };
        if n > mtu as usize {
            return Err(Error::Buffer);
        }
        if n != 0 {
            dtap::frame_mut(dtap::SSAP, n, out)
                .ok_or(Error::Buffer)?
                .copy_from_slice(&reply[..n]);
        }
        if let Some(value) = written {
            self.value[..value.len()].copy_from_slice(value);
            if value.len() < self.value_len {
                self.value[value.len()..self.value_len].fill(0);
            }
            self.value_len = value.len();
            self.writes = self.writes.wrapping_add(1);
        }
        match pdu[0] {
            2 => {
                self.mtu = mtu;
                self.negotiated = 1;
            }
            4 => self.discovered = 1,
            _ => {}
        }
        if n == 0 {
            return Ok(0);
        }
        Ok(n + dtap::HEADER_LEN)
    }

    pub fn notify(
        &mut self,
        encrypted: bool,
        value: &[u8],
        out: &mut [u8],
    ) -> Result<usize, Error> {
        if (!encrypted && self.allow_plaintext == 0) || self.negotiated == 0 || self.discovered == 0
        {
            return Err(Error::State);
        }
        if value.len() > VALUE_MAX || value.len() + 6 > self.mtu as usize {
            return Err(Error::Unsupported);
        }
        let msg = dtap::frame_mut(dtap::SSAP, value.len() + 6, out).ok_or(Error::Buffer)?;
        msg[..4].copy_from_slice(&[15, 3, 2, 0]);
        msg[4..6].copy_from_slice(&(value.len() as u16).to_le_bytes());
        msg[6..6 + value.len()].copy_from_slice(value);
        self.notifications = self.notifications.wrapping_add(1);
        Ok(value.len() + 10)
    }
}
