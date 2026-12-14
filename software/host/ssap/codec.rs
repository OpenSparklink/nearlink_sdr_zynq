// SPDX-License-Identifier: AGPL-3.0-only

//! SSAP wire codecs. Layout and protocol policies follow sle_ssap.h.
//!
//! C-layout views with pointer fields borrow the input PDU on decode. Encoders
//! take the borrowed bytes as a separate slice; core code never dereferences a
//! raw pointer. The compatibility crate enforces that boundary for C callers.
pub mod client;
mod types;
mod wire;
pub use types::*;
use wire::{Reader, Writer};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum Error {
    Truncated = -1,
    Trailing = -2,
    Range = -3,
    Capacity = -4,
    BadLength = -5,
    BadOpcode = -6,
}
pub type Result<T> = core::result::Result<T, Error>;

pub const VENDOR_UUID: [u8; 16] = [
    0x37, 0xbe, 0xa8, 0x80, 0xfc, 0x70, 0x11, 0xea, 0xb7, 0x20, 0, 0, 0, 0, 0, 0,
];
impl Uuid {
    pub fn standard(value: u16) -> Self {
        let mut u = Self {
            len: 2,
            ..Self::default()
        };
        u.bytes[..2].copy_from_slice(&value.to_le_bytes());
        u
    }
    pub fn custom(base: &[u8; 16], value: u16) -> Self {
        let mut u = Self {
            len: 16,
            bytes: *base,
        };
        u.bytes[14..].copy_from_slice(&value.to_be_bytes());
        u
    }
    pub fn standard_part(&self) -> u16 {
        if self.len == 2 {
            u16::from_le_bytes(self.bytes[..2].try_into().unwrap())
        } else {
            u16::from_be_bytes(self.bytes[14..].try_into().unwrap())
        }
    }
    pub fn equals(&self, other: &Self) -> bool {
        self.len == other.len
            && self
                .bytes
                .get(..self.len as usize)
                .is_some_and(|v| Some(v) == other.bytes.get(..other.len as usize))
    }
}
pub fn frag_capable(op: u8) -> bool {
    matches!(op, 5 | 7..=9 | 11..=20)
}
pub fn is_fragment(pdu: &[u8]) -> bool {
    pdu.len() >= 2 && frag_capable(pdu[0]) && pdu[1] & 3 != 3
}
fn opcode(mode: u8, choices: &[u8]) -> Result<()> {
    if choices.contains(&mode) {
        Ok(())
    } else {
        Err(Error::BadOpcode)
    }
}
fn uuid_len(custom: bool) -> usize {
    if custom { 16 } else { 2 }
}
fn uuid(r: &mut Reader<'_>, n: usize) -> Result<Uuid> {
    let mut u = Uuid {
        len: n as u8,
        ..Uuid::default()
    };
    u.bytes[..n].copy_from_slice(r.take(n)?);
    Ok(u)
}
fn copy_value(dst: &mut [u8], src: &[u8]) -> Result<()> {
    if src.len() > dst.len() {
        return Err(Error::Capacity);
    }
    dst[..src.len()].copy_from_slice(src);
    Ok(())
}
fn value(src: &[u8], n: usize) -> Result<&[u8]> {
    src.get(..n).ok_or(Error::Capacity)
}
fn payload_len(len: usize) -> Result<u16> {
    len.try_into().map_err(|_| Error::Capacity)
}

pub trait Codec: Default {
    fn encode(&self, mode: u8, payload: &[u8], out: &mut [u8]) -> Result<usize>;
    fn decode(mode: u8, pdu: &[u8]) -> Result<(Self, usize)>;
    fn payload(&self) -> (*const u8, usize) {
        (core::ptr::null(), 0)
    }
}
macro_rules! codec {
    ($ty:ty, |$v:ident,$mode:ident,$data:ident,$w:ident| $encode:block,
     |$r:ident,$dm:ident| $decode:block $(, |$pv:ident| $payload:expr)?) => {
        impl Codec for $ty {
            fn encode(&self, $mode: u8, $data: &[u8], out: &mut [u8]) -> Result<usize> {
                let $v = self; let mut $w = Writer::new(out);
                if $data.len() != self.payload().1 { return Err(Error::BadLength); }
                $encode; Ok($w.pos)
            }
            fn decode($dm: u8, pdu: &[u8]) -> Result<(Self, usize)> {
                let mut $r = Reader::new(pdu); let result: Self = $decode;
                Ok((result, $r.pos))
            }
            $(fn payload(&self) -> (*const u8, usize) { let $pv = self; $payload })?
        }
    }
}

codec!(
    ErrorRsp,
    |v, _mode, _data, w| {
        w.put(&[1, 0, v.req_msg_code])?;
        w.u16(v.err_handle)?;
        w.byte(v.error_code)?;
    },
    |r, _mode| {
        r.header(1, 6)?;
        let v = Self {
            req_msg_code: r.byte()?,
            err_handle: r.u16()?,
            error_code: r.byte()?,
        };
        r.end()?;
        v
    }
);
codec!(
    ExchangeInfo,
    |v, mode, _data, w| {
        opcode(mode, &[2, 3])?;
        let ctrl = (v.mtu_present & 1)
            | ((v.version_present & 1) << 1)
            | ((v.ext_msg_ctrl & 1) << 2)
            | ((v.reliable & 1) << 3)
            | ((v.fragment_capable & 1) << 4)
            | ((v.multi_processing & 1) << 5);
        w.put(&[mode, ctrl])?;
        if v.mtu_present & 1 != 0 {
            w.u16(v.mtu)?;
        }
        if v.version_present & 1 != 0 {
            w.u16(v.version)?;
        }
        if v.ext_msg_ctrl & 1 != 0 {
            w.put(&v.ext)?;
        }
    },
    |r, _mode| {
        if r.bytes.len() < 2 {
            return Err(Error::Truncated);
        }
        opcode(r.byte()?, &[2, 3])?;
        let c = r.byte()?;
        let mut v = Self {
            mtu_present: c & 1,
            version_present: (c >> 1) & 1,
            ext_msg_ctrl: (c >> 2) & 1,
            reliable: (c >> 3) & 1,
            fragment_capable: (c >> 4) & 1,
            multi_processing: (c >> 5) & 1,
            ..Self::default()
        };
        if v.mtu_present != 0 {
            v.mtu = r.u16()?;
        }
        if v.version_present != 0 {
            v.version = r.u16()?;
        }
        if v.ext_msg_ctrl != 0 {
            v.ext.copy_from_slice(r.take(4)?);
        }
        r.end()?;
        v
    }
);
codec!(
    FindStructureReq,
    |v, mode, _data, w| {
        opcode(mode, &[4, 6])?;
        w.put(&[
            mode,
            (v.find_type as u8 & 7) | ((v.item_type as u8 & 3) << 3) | ((v.rsp_mode & 1) << 5),
        ])?;
        w.u16(v.start_handle)?;
        w.u16(v.end_handle)?;
        if mode == 6 {
            w.put(&v.uuid.bytes[..uuid_len(v.item_type == 1)])?;
        }
    },
    |r, mode| {
        opcode(mode, &[4, 6])?;
        let c = r.header(mode, 6)?;
        let mut v = Self {
            find_type: (c & 7) as u32,
            item_type: ((c >> 3) & 3) as u32,
            rsp_mode: (c >> 5) & 1,
            start_handle: r.u16()?,
            end_handle: r.u16()?,
            ..Self::default()
        };
        if mode == 6 {
            v.uuid = uuid(&mut r, uuid_len(v.item_type == 1))?;
        }
        r.end()?;
        v
    }
);
codec!(
    FindStructureRsp,
    |v, mode, data, w| {
        opcode(mode, &[5, 7])?;
        w.put(&[mode, (v.fragment & 3) | ((v.item_type as u8 & 3) << 2)])?;
        w.put(data)?;
    },
    |r, mode| {
        opcode(mode, &[5, 7])?;
        let c = r.header(mode, 2)?;
        let data = r.rest();
        Self {
            fragment: c & 3,
            item_type: ((c >> 2) & 3) as u32,
            data: data.as_ptr(),
            data_len: data.len(),
        }
    },
    |v| (v.data, v.data_len)
);
fn category(kind: u8, standard: bool) -> Result<u8> {
    if kind > 13 || kind & 7 > 5 || standard != (kind < 8) {
        Err(Error::Range)
    } else {
        Ok(kind & 7)
    }
}
codec!(
    FindStructureItem,
    |v, mode, data, w| {
        let cat = category(v.item_type, mode != 0)?;
        w.u16(v.handle)?;
        w.byte(v.item_type)?;
        w.put(&v.uuid.bytes[..uuid_len(mode == 0)])?;
        if cat == 5 {
            w.u16(v.reference_start_handle)?;
            w.u16(v.reference_end_handle)?;
        } else {
            if (2..=4).contains(&cat) {
                w.u32(v.operation)?;
            }
            w.byte(v.descriptor_count)?;
            w.put(data)?;
        }
    },
    |r, mode| {
        let handle = r.u16()?;
        let item_type = r.byte()?;
        let cat = category(item_type, mode != 0)?;
        let mut v = Self {
            handle,
            item_type,
            uuid: uuid(&mut r, uuid_len(mode == 0))?,
            ..Self::default()
        };
        if cat == 5 {
            v.reference_start_handle = r.u16()?;
            v.reference_end_handle = r.u16()?;
        } else {
            if (2..=4).contains(&cat) {
                v.operation = r.u32()?;
            }
            v.descriptor_count = r.byte()?;
            v.descriptor_types = r.take(v.descriptor_count as usize)?.as_ptr();
        }
        v
    },
    |v| (v.descriptor_types, v.descriptor_count as usize)
);
codec!(
    FindPropertyItem,
    |v, mode, data, w| {
        w.u16(v.handle)?;
        w.put(&v.uuid.bytes[..uuid_len(mode == 0)])?;
        w.u32(v.operation)?;
        w.byte(v.descriptor_count)?;
        w.put(data)?;
    },
    |r, mode| {
        let mut v = Self {
            handle: r.u16()?,
            uuid: uuid(&mut r, uuid_len(mode == 0))?,
            operation: r.u32()?,
            descriptor_count: r.byte()?,
            ..Self::default()
        };
        v.descriptor_types = r.take(v.descriptor_count as usize)?.as_ptr();
        v
    },
    |v| (v.descriptor_types, v.descriptor_count as usize)
);
codec!(
    ReadReq,
    |v, _mode, _data, w| {
        let items = v.item.get(..v.n_item).ok_or(Error::Capacity)?;
        w.put(&[8, v.fragment & 3])?;
        for it in items {
            w.u16(it.handle)?;
            w.byte(it.r#type)?;
        }
    },
    |r, _mode| {
        let fragment = r.header(8, 2)? & 3;
        let left = r.bytes.len() - r.pos;
        if !left.is_multiple_of(3) {
            return Err(Error::BadLength);
        }
        if left / 3 > 32 {
            return Err(Error::Capacity);
        }
        let mut v = Self {
            fragment,
            n_item: left / 3,
            ..Self::default()
        };
        for it in &mut v.item[..v.n_item] {
            it.handle = r.u16()?;
            it.r#type = r.byte()?;
        }
        v
    }
);
codec!(
    ReadRsp,
    |v, _mode, _data, w| {
        w.put(&[
            9,
            (v.fragment & 3) | ((v.multi & 1) << 2) | ((v.error & 1) << 3),
        ])?;
        if v.multi == 0 {
            w.put(value(&v.single_value, v.single_len as usize)?)?;
        } else {
            for it in v.item.get(..v.n_item).ok_or(Error::Capacity)? {
                let raw = if it.success != 0 {
                    if it.length > 0x7fff {
                        return Err(Error::Range);
                    }
                    0x8000 | it.length
                } else {
                    if it.error_code > 0x7fff {
                        return Err(Error::Range);
                    }
                    it.error_code
                };
                w.u16(raw)?;
                if it.success != 0 {
                    w.put(value(&it.value, it.length as usize)?)?;
                }
            }
        }
    },
    |r, _mode| {
        let c = r.header(9, 2)?;
        let mut v = Self {
            fragment: c & 3,
            multi: (c >> 2) & 1,
            error: (c >> 3) & 1,
            ..Self::default()
        };
        if v.multi == 0 {
            let data = r.rest();
            copy_value(&mut v.single_value, data)?;
            v.single_len = data.len() as u16;
            if v.error != 0 {
                if data.len() != 2 {
                    return Err(Error::BadLength);
                }
                let raw = u16::from_le_bytes(data.try_into().unwrap());
                if raw & 0x8000 != 0 {
                    return Err(Error::BadLength);
                }
                v.single_error_code = raw;
            }
        } else {
            while r.pos < r.bytes.len() {
                let raw = r.u16()?;
                let success = (raw >> 15) as u8;
                let len = if success != 0 { raw & 0x7fff } else { 0 };
                let data = r.take(len as usize)?;
                let it = v.item.get_mut(v.n_item).ok_or(Error::Capacity)?;
                it.success = success;
                it.length = len;
                it.error_code = if success != 0 { 0 } else { raw };
                copy_value(&mut it.value, data)?;
                v.n_item += 1;
            }
        }
        v
    }
);
codec!(
    ReadByUuidReq,
    |v, _mode, _data, w| {
        w.put(&[10, v.uuid_type & 1])?;
        w.u16(v.handle_start)?;
        w.u16(v.handle_end)?;
        w.byte(v.data_type)?;
        w.put(&v.uuid.bytes[..uuid_len(v.uuid_type != 0)])?;
    },
    |r, _mode| {
        let uuid_type = r.header(10, 7)? & 1;
        let v = Self {
            uuid_type,
            handle_start: r.u16()?,
            handle_end: r.u16()?,
            data_type: r.byte()?,
            uuid: uuid(&mut r, uuid_len(uuid_type != 0))?,
        };
        r.end()?;
        v
    }
);
codec!(
    ReadByUuidRsp,
    |v, _mode, _data, w| {
        w.put(&[
            11,
            (v.fragment & 3) | ((v.multi & 1) << 2) | ((v.error & 1) << 3),
        ])?;
        if v.multi == 0 && v.n_item != 1 {
            return Err(Error::BadLength);
        }
        for it in v.item.get(..v.n_item).ok_or(Error::Capacity)? {
            w.u16(it.handle)?;
            if v.multi != 0 {
                w.u16((it.length & 0x7fff) | ((it.success as u16 & 1) << 15))?;
            }
            w.put(value(&it.value, it.length as usize)?)?;
        }
    },
    |r, _mode| {
        let c = r.header(11, 2)?;
        let mut v = Self {
            fragment: c & 3,
            multi: (c >> 2) & 1,
            error: (c >> 3) & 1,
            ..Self::default()
        };
        if v.multi == 0 {
            let it = &mut v.item[0];
            it.handle = r.u16()?;
            let data = r.rest();
            copy_value(&mut it.value, data)?;
            it.length = data.len() as u16;
            it.success = 1;
            v.n_item = 1;
        } else {
            while r.pos < r.bytes.len() {
                if r.bytes.len() - r.pos < 4 {
                    return Err(Error::Truncated);
                }
                let it = v.item.get_mut(v.n_item).ok_or(Error::Capacity)?;
                it.handle = r.u16()?;
                let raw = r.u16()?;
                it.length = raw & 0x7fff;
                it.success = (raw >> 15) as u8;
                copy_value(&mut it.value, r.take(it.length as usize)?)?;
                v.n_item += 1;
            }
        }
        v
    }
);
codec!(
    Write,
    |v, mode, data, w| {
        opcode(mode, &[12, 13])?;
        let top = if mode == 12 { v.recv & 7 } else { v.verify & 1 };
        w.put(&[
            mode,
            (v.fragment & 3) | ((v.multi & 1) << 2) | ((v.oper & 3) << 3) | (top << 5),
        ])?;
        w.u16(v.item.handle)?;
        w.byte(v.item.r#type)?;
        w.put(data)?;
    },
    |r, mode| {
        opcode(mode, &[12, 13])?;
        let c = r.header(mode, 5)?;
        let mut v = Self {
            fragment: c & 3,
            multi: (c >> 2) & 1,
            oper: (c >> 3) & 3,
            ..Self::default()
        };
        if mode == 12 {
            v.recv = (c >> 5) & 7;
        } else {
            v.verify = (c >> 5) & 1;
        }
        if v.multi != 0 {
            return Err(Error::BadLength);
        }
        v.item.handle = r.u16()?;
        v.item.r#type = r.byte()?;
        let data = r.rest();
        v.item.value = data.as_ptr();
        v.item.value_len = payload_len(data.len())?;
        v
    },
    |v| (v.item.value, v.item.value_len as usize)
);
codec!(
    WriteRsp,
    |v, _mode, data, w| {
        if v.result > 2
            || (v.result == 1) != (v.has_error_list != 0)
            || (v.result == 2 && v.has_echo != 0)
        {
            return Err(Error::BadLength);
        }
        w.put(&[14, (v.fragment & 3) | ((v.result & 3) << 2)])?;
        if v.result == 1 {
            if v.error_count == 0 || v.error_count > 8 {
                return Err(Error::BadLength);
            }
            w.byte(v.error_count)?;
            for k in 0..v.error_count as usize {
                w.u16(v.error_handle[k])?;
                w.byte(v.error_code[k])?;
            }
        }
        if v.has_echo != 0 {
            w.u16(v.echo.handle)?;
            w.byte(v.echo.r#type)?;
            w.put(data)?;
        }
    },
    |r, _mode| {
        let c = r.header(14, 2)?;
        let mut v = Self {
            fragment: c & 3,
            result: (c >> 2) & 3,
            ..Self::default()
        };
        if v.result > 2 {
            return Err(Error::Range);
        }
        if v.result == 1 {
            v.error_count = r.byte()?;
            if v.error_count == 0 {
                return Err(Error::BadLength);
            }
            if v.error_count > 8 {
                return Err(Error::Capacity);
            }
            v.has_error_list = 1;
            for k in 0..v.error_count as usize {
                v.error_handle[k] = r.u16()?;
                v.error_code[k] = r.byte()?;
            }
        }
        if r.pos < r.bytes.len() {
            if v.result == 2 {
                return Err(Error::BadLength);
            }
            v.has_echo = 1;
            v.echo.handle = r.u16()?;
            v.echo.r#type = r.byte()?;
            let data = r.rest();
            v.echo.value = data.as_ptr();
            v.echo.value_len = payload_len(data.len())?;
        }
        v
    },
    |v| if v.has_echo != 0 {
        (v.echo.value, v.echo.value_len as usize)
    } else {
        (core::ptr::null(), 0)
    }
);
codec!(
    Value,
    |v, mode, data, w| {
        opcode(mode, &[15, 16])?;
        w.put(&[mode, (v.fragment & 3) | ((v.is_event & 1) << 2)])?;
        w.u16(v.item.handle)?;
        w.u16(v.item.length)?;
        w.put(data)?;
    },
    |r, mode| {
        opcode(mode, &[15, 16])?;
        let c = r.header(mode, 6)?;
        let mut v = Self {
            fragment: c & 3,
            is_event: (c >> 2) & 1,
            ..Self::default()
        };
        v.item.handle = r.u16()?;
        v.item.length = r.u16()?;
        v.item.value = r.take(v.item.length as usize)?.as_ptr();
        r.end()?;
        v
    },
    |v| (v.item.value, v.item.length as usize)
);
codec!(
    ValueAck,
    |v, _mode, _data, w| {
        w.put(&[17, (v.fragment & 3) | ((v.is_event & 1) << 2), v.result])?;
    },
    |r, _mode| {
        let c = r.header(17, 3)?;
        let v = Self {
            fragment: c & 3,
            is_event: (c >> 2) & 1,
            result: r.byte()?,
        };
        r.end()?;
        v
    }
);
codec!(
    CallMethod,
    |v, mode, _data, w| {
        opcode(mode, &[18, 19])?;
        w.put(&[mode, v.fragment & 3])?;
        w.u16(v.handle)?;
        w.put(value(&v.param, v.param_len as usize)?)?;
    },
    |r, mode| {
        opcode(mode, &[18, 19])?;
        let fragment = r.header(mode, 4)? & 3;
        let mut v = Self {
            fragment,
            handle: r.u16()?,
            ..Self::default()
        };
        let data = r.rest();
        copy_value(&mut v.param, data)?;
        v.param_len = data.len() as u16;
        v
    }
);
codec!(
    CallMethodRsp,
    |v, _mode, _data, w| {
        w.put(&[20, v.fragment & 3])?;
        w.put(value(&v.result, v.result_len as usize)?)?;
    },
    |r, _mode| {
        let fragment = r.header(20, 2)? & 3;
        let mut v = Self {
            fragment,
            ..Self::default()
        };
        let data = r.rest();
        copy_value(&mut v.result, data)?;
        v.result_len = data.len() as u16;
        v
    }
);

impl ReassemCtx {
    pub fn reset(&mut self) {
        self.len = 0;
        self.op = 0;
        self.active = 0;
    }
    /// 0 wait, 1 complete, 2 drop, 3 write cancel. Buffer is supplied by the ABI.
    pub fn feed(&mut self, buf: &mut [u8], pdu: &[u8]) -> u32 {
        if pdu.len() < 2 {
            return 2;
        }
        let op = pdu[0];
        let ctrl = pdu[1];
        if matches!(op, 12 | 13) && ctrl & 0x18 == 0x10 {
            self.reset();
            return 3;
        }
        if self.mtu != 0 && pdu.len() > self.mtu as usize {
            self.reset();
            return 2;
        }
        match ctrl & 3 {
            0 => {
                self.reset();
                if pdu.len() > buf.len() {
                    return 2;
                }
                buf[..pdu.len()].copy_from_slice(pdu);
                buf[1] = ctrl | 3;
                if matches!(op, 12 | 13) {
                    buf[1] &= !0x18;
                }
                self.len = pdu.len();
                self.op = op;
                self.active = 1;
                0
            }
            1 | 2 => {
                let n = pdu.len() - 2;
                if self.active == 0
                    || self.op != op
                    || self.len > buf.len()
                    || n > buf.len() - self.len
                {
                    self.reset();
                    return 2;
                }
                buf[self.len..self.len + n].copy_from_slice(&pdu[2..]);
                self.len += n;
                if ctrl & 3 == 1 {
                    0
                } else {
                    self.active = 0;
                    1
                }
            }
            _ => 2,
        }
    }
}
pub fn frag_count(payload_len: usize, mtu: usize) -> usize {
    if mtu <= 2 {
        0
    } else {
        payload_len.div_ceil(mtu - 2).max(1)
    }
}
pub fn frag_build(
    op: u8,
    ctrl: u8,
    payload: &[u8],
    mtu: usize,
    index: usize,
    out: &mut [u8],
) -> Result<usize> {
    if mtu <= 2 {
        return Err(Error::Range);
    }
    let count = frag_count(payload.len(), mtu);
    if index >= count {
        return Err(Error::Range);
    }
    let fragment = if count == 1 {
        3
    } else if index == 0 {
        0
    } else if index == count - 1 {
        2
    } else {
        1
    };
    let offset = index * (mtu - 2);
    let n = (payload.len() - offset).min(mtu - 2);
    let mut w = Writer::new(out);
    w.put(&[op, (ctrl & !3) | fragment])?;
    w.put(&payload[offset..offset + n])?;
    Ok(w.pos)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builders_reject_short_outputs_and_oversized_owned_values() {
        let reply = ReadRsp::default();
        assert_eq!(reply.encode(0, &[], &mut []), Err(Error::Capacity));
        let reply = ReadRsp {
            single_len: 257,
            ..ReadRsp::default()
        };
        assert_eq!(reply.encode(0, &[], &mut [0; 300]), Err(Error::Capacity));
        let reply = ReadByUuidRsp {
            multi: 1,
            n_item: 9,
            ..ReadByUuidRsp::default()
        };
        assert_eq!(reply.encode(0, &[], &mut [0; 300]), Err(Error::Capacity));
    }

    #[test]
    fn borrowed_payload_must_match_its_declared_length() {
        let pdu = Value {
            item: ValueItem {
                length: 2,
                ..ValueItem::default()
            },
            ..Value::default()
        };
        assert_eq!(pdu.encode(15, &[1], &mut [0; 8]), Err(Error::BadLength));
        let mut out = [0; 8];
        assert_eq!(pdu.encode(15, &[1, 2], &mut out), Ok(8));
        assert_eq!(&out[4..], &[2, 0, 1, 2]);
    }
}
