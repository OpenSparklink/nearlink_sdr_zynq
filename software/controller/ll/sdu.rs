// SPDX-License-Identifier: AGPL-3.0-only

//! Non-multiplexed link SDUs (GB/T 46803.2-2025, tables 146–148).
//!
//! One receiver belongs to one connection and direction. Feed only ordered,
//! CRC/MIC-checked, ARQ-deduplicated data PDUs. Validate the whole PDU before
//! publishing any records; a malformed tail discards the pending SDU as well.

pub const MAX: usize = 1028;
pub const HEADER_LEN: usize = 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum Error {
    Invalid = -1,
    Sequence = -2,
    Overflow = -3,
}

// C layout is retained only for existing embedded receiver objects. Private
// fields keep Rust callers from creating inconsistent reassembly state.
#[repr(C)]
pub struct Receiver {
    data: [u8; MAX],
    len: usize,
    limit: usize,
    fragments: u32,
    pending: i32,
}

impl Receiver {
    pub fn new(limit: usize) -> Self {
        Self {
            data: [0; MAX],
            len: 0,
            limit: if (1..=MAX).contains(&limit) { limit } else { 0 },
            fragments: 0,
            pending: 0,
        }
    }

    pub fn reset(&mut self) {
        *self = Self::new(self.limit);
    }

    fn validate(&self, pdu: &[u8]) -> Result<(), Error> {
        if !(1..=MAX).contains(&self.limit) || pdu.is_empty() {
            return Err(Error::Invalid);
        }
        let mut used = self.len;
        let mut pending = self.pending != 0;
        let mut rest = pdu;
        while !rest.is_empty() {
            let (segment, data, tail) = record(rest)?;
            if (segment < 2 && pending) || (segment >= 2 && !pending) {
                return Err(Error::Sequence);
            }
            if segment < 2 {
                used = 0;
            }
            if used > self.limit || data.len() > self.limit - used {
                return Err(Error::Overflow);
            }
            used += data.len();
            pending = segment == 1 || segment == 2;
            if !pending {
                used = 0;
            }
            rest = tail;
        }
        Ok(())
    }

    pub fn feed(&mut self, pdu: &[u8], mut deliver: impl FnMut(&[u8], u32)) -> Result<(), Error> {
        if let Err(error) = self.validate(pdu) {
            self.reset();
            return Err(error);
        }
        let mut rest = pdu;
        while !rest.is_empty() {
            // Validation above established every record boundary.
            let (segment, data, tail) = record(rest).expect("validated SDU record");
            if segment == 0 {
                deliver(data, 1);
            } else {
                if segment == 1 {
                    self.len = 0;
                    self.fragments = 0;
                }
                self.data[self.len..self.len + data.len()].copy_from_slice(data);
                self.len += data.len();
                self.fragments += 1;
                self.pending = i32::from(segment != 3);
                if segment == 3 {
                    deliver(&self.data[..self.len], self.fragments);
                    self.data[..self.len].fill(0);
                    self.len = 0;
                    self.fragments = 0;
                }
            }
            rest = tail;
        }
        Ok(())
    }
}

fn record(pdu: &[u8]) -> Result<(u8, &[u8], &[u8]), Error> {
    if pdu.len() < HEADER_LEN {
        return Err(Error::Invalid);
    }
    let segment = (pdu[0] >> 1) & 3;
    let size = usize::from(pdu[0] >> 3) | (usize::from(pdu[1] & 0x3f) << 5);
    if size == 0 || size > pdu.len() - HEADER_LEN {
        return Err(Error::Invalid);
    }
    let (data, tail) = pdu[HEADER_LEN..].split_at(size);
    Ok((segment, data, tail))
}

/// Emit one record, advancing `offset` only on success.
pub fn fragment(sdu: &[u8], offset: &mut usize, max_data: usize, out: &mut [u8]) -> usize {
    if sdu.is_empty() || sdu.len() > MAX || *offset >= sdu.len() || !(1..=0x7ff).contains(&max_data)
    {
        return 0;
    }
    let left = sdu.len() - *offset;
    let size = left.min(max_data);
    if out.len() < size + HEADER_LEN {
        return 0;
    }
    let segment = match (*offset == 0, size == left) {
        (true, true) => 0,
        (true, false) => 1,
        (false, false) => 2,
        (false, true) => 3,
    };
    out[0] = ((size & 31) << 3) as u8 | segment << 1;
    out[1] = (size >> 5) as u8;
    out[HEADER_LEN..HEADER_LEN + size].copy_from_slice(&sdu[*offset..*offset + size]);
    *offset += size;
    size + HEADER_LEN
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn connections_keep_independent_partial_sd_us() {
        let mut a = Receiver::new(MAX);
        let mut b = Receiver::new(MAX);
        a.feed(&[10, 0, b'A'], |_, _| panic!("incomplete")).unwrap();
        b.feed(&[10, 0, b'B'], |_, _| panic!("incomplete")).unwrap();
        a.feed(&[14, 0, b'1'], |data, parts| {
            assert_eq!(data, b"A1");
            assert_eq!(parts, 2);
        })
        .unwrap();
        b.feed(&[14, 0, b'Z'], |data, parts| {
            assert_eq!(data, b"BZ");
            assert_eq!(parts, 2);
        })
        .unwrap();
    }
}
