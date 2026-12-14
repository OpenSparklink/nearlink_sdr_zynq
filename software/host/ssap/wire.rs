// SPDX-License-Identifier: AGPL-3.0-only

use super::{Error, Result};

pub struct Reader<'a> {
    pub bytes: &'a [u8],
    pub pos: usize,
}
impl<'a> Reader<'a> {
    pub fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }
    pub fn take(&mut self, len: usize) -> Result<&'a [u8]> {
        if len > self.bytes.len() - self.pos {
            return Err(Error::Truncated);
        }
        let value = &self.bytes[self.pos..self.pos + len];
        self.pos += len;
        Ok(value)
    }
    pub fn byte(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }
    pub fn u16(&mut self) -> Result<u16> {
        Ok(u16::from_le_bytes(self.take(2)?.try_into().unwrap()))
    }
    pub fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    pub fn rest(&mut self) -> &'a [u8] {
        let p = &self.bytes[self.pos..];
        self.pos = self.bytes.len();
        p
    }
    pub fn end(&self) -> Result<()> {
        if self.pos == self.bytes.len() {
            Ok(())
        } else {
            Err(Error::Trailing)
        }
    }
    pub fn header(&mut self, opcode: u8, minimum: usize) -> Result<u8> {
        if self.bytes.len() < minimum {
            return Err(Error::Truncated);
        }
        if self.byte()? != opcode {
            return Err(Error::BadOpcode);
        }
        self.byte()
    }
}

pub struct Writer<'a> {
    pub bytes: &'a mut [u8],
    pub pos: usize,
}
impl<'a> Writer<'a> {
    pub fn new(bytes: &'a mut [u8]) -> Self {
        Self { bytes, pos: 0 }
    }
    pub fn put(&mut self, data: &[u8]) -> Result<()> {
        if data.len() > self.bytes.len() - self.pos {
            return Err(Error::Capacity);
        }
        self.bytes[self.pos..self.pos + data.len()].copy_from_slice(data);
        self.pos += data.len();
        Ok(())
    }
    pub fn byte(&mut self, value: u8) -> Result<()> {
        self.put(&[value])
    }
    pub fn u16(&mut self, value: u16) -> Result<()> {
        self.put(&value.to_le_bytes())
    }
    pub fn u32(&mut self, value: u32) -> Result<()> {
        self.put(&value.to_le_bytes())
    }
}
