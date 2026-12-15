// SPDX-License-Identifier: AGPL-3.0-only

//! Frame-type-1 GFSK bit codec. Bit arrays are in air order, one byte per bit.
//! CRC and wire conventions are those of sle_phy.h and retained PHY vectors.
pub const BROADCAST_SYNC: u32 = 0x5a2bda62;
const CRC12_POLY: u32 = 0x80f;
const CRC24_POLY: u32 = 0x65b;
const BROADCAST_CRC_INIT: u32 = 0x555555;
pub const MAX_PAYLOAD: usize = 2047;
pub const MAX_FRAME_BITS: usize = 32 + 32 + MAX_PAYLOAD * 8 + 24;
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub enum Status {
    Ok = 0,
    NeedMore = 1,
    SyncMismatch = 2,
    Crc12 = 3,
    Crc24 = 4,
    BadLength = 5,
    NeedConfig = 6,
    UnsupportedCrc = 7,
    BadConfig = 8,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Config {
    pub lid: u32,
    pub white_seed: u8,
    pub crc_type: u32,
    pub crc_init: u32,
    pub max_payload_bytes: u16,
}
impl Config {
    fn valid(&self) -> bool {
        self.lid <= 0xffffff
            && self.white_seed <= 127
            && matches!(self.crc_type, 24 | 32)
            && self.max_payload_bytes <= MAX_PAYLOAD as u16
    }
    pub fn validate(&self) -> Status {
        if !self.valid() {
            Status::BadConfig
        } else if self.crc_type == 32 {
            Status::UnsupportedCrc
        } else {
            Status::Ok
        }
    }
    fn limit(&self) -> usize {
        if self.max_payload_bytes == 0 {
            MAX_PAYLOAD
        } else {
            self.max_payload_bytes as usize
        }
    }
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Frame {
    pub kind: u32,
    pub seed: u8,
    pub crc12_init: u16,
    pub broadcast_type: u8,
    pub packet_type: u8,
    pub reserved: u8,
    pub conn_pkt_type: u8,
    pub conn_empty: u8,
    pub conn_sn: u8,
    pub conn_nesn: u8,
    pub conn_flow: u8,
    pub conn_mgmt_rx: u8,
    pub conn_reserved: u8,
    pub length: u16,
    pub crc12_ok: i32,
    pub crc24_ok: i32,
    pub has_crc24: i32,
    pub total_bits_from_sync: u16,
    pub payload: [u8; MAX_PAYLOAD],
    pub payload_len: u16,
}

/// A decoded PHY frame together with its observation and bound PL facts.
#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct FoundFrame {
    pub sample_index: u64,
    pub channel_mhz: i32,
    pub phase: i32,
    pub frame: Frame,
    pub lmac_valid: u8,
    pub lmac_bits: u8,
    pub lmac_acked: u8,
    pub security_valid: u8,
    pub mic_pass: u8,
    pub tx_counter: u64,
    pub rx_counter: u64,
}
impl Default for Frame {
    fn default() -> Self {
        Self {
            kind: 0,
            seed: 0,
            crc12_init: 0,
            broadcast_type: 0,
            packet_type: 0,
            reserved: 0,
            conn_pkt_type: 0,
            conn_empty: 0,
            conn_sn: 0,
            conn_nesn: 0,
            conn_flow: 0,
            conn_mgmt_rx: 0,
            conn_reserved: 0,
            length: 0,
            crc12_ok: 0,
            crc24_ok: 0,
            has_crc24: 0,
            total_bits_from_sync: 0,
            payload: [0; MAX_PAYLOAD],
            payload_len: 0,
        }
    }
}

struct Crc {
    state: u32,
    mask: u32,
    poly: u32,
    width: u32,
}
impl Crc {
    fn new(width: u32, poly: u32, init: u32) -> Self {
        let mask = if width == 32 {
            u32::MAX
        } else {
            (1 << width) - 1
        };
        Self {
            state: init & mask,
            mask,
            poly: poly & mask,
            width,
        }
    }
    fn bit(&mut self, bit: u8) {
        let feedback = ((self.state >> (self.width - 1)) & 1) ^ u32::from(bit & 1);
        self.state = (self.state << 1) & self.mask;
        if feedback != 0 {
            self.state ^= self.poly;
        }
    }
}
pub fn crc(bits: &[u8], width: u32, poly: u32, init: u32) -> u32 {
    if !(1..=32).contains(&width) {
        return 0;
    }
    let mut c = Crc::new(width, poly, init);
    for &b in bits {
        c.bit(b);
    }
    c.state
}
pub fn crc_bits(state: u32, out: &mut [u8]) {
    u32_to_bits(state, out);
    out.reverse();
}
pub fn bits_to_u32(bits: &[u8]) -> u32 {
    bits.iter()
        .take(32)
        .enumerate()
        .fold(0, |v, (i, b)| v | (u32::from(b & 1) << i))
}
pub fn u32_to_bits(value: u32, out: &mut [u8]) {
    for (i, b) in out.iter_mut().enumerate() {
        *b = (value.checked_shr(i as u32).unwrap_or(0) & 1) as u8;
    }
}
pub fn bytes_to_bits(bytes: &[u8], out: &mut [u8]) {
    for (byte, bits) in bytes.iter().zip(out.as_chunks_mut::<8>().0.iter_mut()) {
        u32_to_bits(u32::from(*byte), bits);
    }
}
pub fn bits_to_bytes(bits: &[u8], out: &mut [u8]) {
    for (bits, byte) in bits.as_chunks::<8>().0.iter().zip(out) {
        *byte = bits_to_u32(bits) as u8;
    }
}
struct White(u8);
impl White {
    fn new(seed: u8) -> Self {
        Self(seed & 127)
    }
    fn bit(&mut self) -> u8 {
        let bit = (self.0 >> 6) & 1;
        self.0 = ((self.0 << 1) & 127) ^ if bit != 0 { 0x11 } else { 0 };
        bit
    }
}
pub fn whitening(out: &mut [u8], seed: u8) {
    let mut w = White::new(seed);
    for b in out {
        *b = w.bit();
    }
}
fn sequence() -> [u8; 31] {
    let mut out = [0; 31];
    let mut r = [1; 5];
    for b in &mut out {
        *b = r[4];
        let fb = r[1] ^ r[4];
        r.copy_within(0..4, 1);
        r[0] = fb;
    }
    out
}
fn parity(message: &[u8]) -> [u8; 5] {
    let mut p = [0; 31];
    p[5..].copy_from_slice(message);
    for i in (5..31).rev() {
        if p[i] != 0 {
            for j in [0, 2, 5] {
                p[i - 5 + j] ^= 1;
            }
        }
    }
    p[..5].try_into().unwrap()
}
pub fn sync(lid: u32) -> [u8; 32] {
    let mut code = [0; 32];
    code[0] = 1;
    u32_to_bits(lid, &mut code[2..26]);
    let parity = parity(&code[..26]);
    code[26..31].copy_from_slice(&parity);
    for (a, b) in code[..31].iter_mut().zip(sequence()) {
        *a ^= b;
    }
    code
}
pub fn check_sync(w: &[u8; 32]) -> Option<u32> {
    if w[31] != 0 {
        return None;
    }
    let mut s = [0; 31];
    for ((d, a), b) in s.iter_mut().zip(w).zip(sequence()) {
        *d = a ^ b;
    }
    if s[..2] != [1, 0] || s[26..] != parity(&s[..26]) {
        return None;
    }
    Some(
        s[2..26]
            .iter()
            .enumerate()
            .fold(0, |v, (i, b)| v | (u32::from(*b) << i)),
    )
}

#[derive(Default)]
pub struct ConnectHeader {
    pub packet: u8,
    pub empty: u8,
    pub sn: u8,
    pub nesn: u8,
    pub flow: u8,
    pub management: u8,
    pub reserved: u8,
}
impl ConnectHeader {
    fn valid(&self) -> bool {
        self.packet <= 3
            && self.empty <= 1
            && self.sn <= 1
            && self.nesn <= 1
            && self.flow <= 1
            && self.management <= 1
            && self.reserved <= 3
    }
    fn bits(&self, len: usize) -> [u8; 20] {
        let mut out = [0; 20];
        u32_to_bits(self.packet as u32, &mut out[..2]);
        out[2] = self.empty;
        out[3] = self.sn;
        out[4] = self.nesn;
        out[5] = self.flow;
        out[6] = self.management;
        u32_to_bits(self.reserved as u32, &mut out[7..9]);
        u32_to_bits(len as u32, &mut out[9..]);
        out
    }
}
fn crc12_init(sync: &[u8; 32]) -> u16 {
    bits_to_u32(&sync[..12]) as u16
}
fn header_crc(info: &[u8], init: u16) -> [u8; 12] {
    let mut checksum = [0; 12];
    crc_bits(crc(info, 12, CRC12_POLY, init.into()), &mut checksum);
    checksum
}
fn emit(
    out: &mut [u8],
    sync: &[u8; 32],
    info: &[u8; 20],
    payload: &[u8],
    seed: u8,
    body: bool,
    init: u32,
) -> usize {
    out[..32].copy_from_slice(sync);
    let checksum = header_crc(info, crc12_init(sync));
    let mut white = White::new(seed);
    let mut pos = 32;
    for &b in info.iter().chain(&checksum) {
        out[pos] = b ^ white.bit();
        pos += 1;
    }
    if body {
        let mut c = Crc::new(24, CRC24_POLY, init);
        let end = pos + payload.len() * 8;
        bytes_to_bits(payload, &mut out[pos..end]);
        for bit in &mut out[pos..end] {
            c.bit(*bit);
            *bit ^= white.bit();
        }
        pos = end;
        let mut tail = [0; 24];
        crc_bits(c.state, &mut tail);
        for b in tail {
            out[pos] = b ^ white.bit();
            pos += 1;
        }
    }
    pos
}
pub fn encode_broadcast(
    payload: &[u8],
    seed: u8,
    btype: u8,
    ptype: u8,
    reserved: u8,
    out: &mut [u8],
) -> usize {
    if payload.len() > 255 || out.len() < 88 + 8 * payload.len() {
        return 0;
    }
    let mut info = [0; 20];
    u32_to_bits(btype as u32, &mut info[..3]);
    u32_to_bits(ptype as u32, &mut info[3..6]);
    u32_to_bits(reserved as u32, &mut info[6..12]);
    u32_to_bits(payload.len() as u32, &mut info[12..]);
    let mut sync = [0; 32];
    u32_to_bits(BROADCAST_SYNC, &mut sync);
    emit(out, &sync, &info, payload, seed, true, BROADCAST_CRC_INIT)
}
pub fn connect_length(len: usize, config: &Config, header: &ConnectHeader) -> Option<usize> {
    if config.validate() != Status::Ok
        || !header.valid()
        || len > config.limit()
        || (header.empty != 0 && len != 0)
        || (header.empty == 0 && len == 0)
    {
        return None;
    }
    Some(64 + if header.empty != 0 { 0 } else { len * 8 + 24 })
}
pub fn encode_connect(
    payload: &[u8],
    config: &Config,
    header: &ConnectHeader,
    out: &mut [u8],
) -> usize {
    let Some(needed) = connect_length(payload.len(), config, header) else {
        return 0;
    };
    if out.len() < needed {
        return 0;
    }
    emit(
        out,
        &sync(config.lid),
        &header.bits(payload.len()),
        payload,
        config.white_seed,
        header.empty == 0,
        config.crc_init,
    )
}
fn header(bits: &[u8], white: &mut White) -> [u8; 32] {
    let mut out = [0; 32];
    for (d, b) in out.iter_mut().zip(bits) {
        *d = (b & 1) ^ white.bit();
    }
    out
}
fn header_ok(header: &[u8; 32], init: u16) -> bool {
    header[20..] == header_crc(&header[..20], init)
}
fn parse_connect(header: &[u8; 32], out: &mut Frame) {
    out.conn_pkt_type = bits_to_u32(&header[..2]) as u8;
    out.conn_empty = header[2];
    out.conn_sn = header[3];
    out.conn_nesn = header[4];
    out.conn_flow = header[5];
    out.conn_mgmt_rx = header[6];
    out.conn_reserved = bits_to_u32(&header[7..9]) as u8;
    out.length = bits_to_u32(&header[9..20]) as u16;
}
fn body(bits: &[u8], white: &mut White, init: u32, out: &mut Frame) -> Status {
    let n = out.length as usize;
    let mut c = Crc::new(24, CRC24_POLY, init);
    for (byte, channel) in out.payload[..n]
        .iter_mut()
        .zip(bits[..n * 8].as_chunks::<8>().0.iter())
    {
        let plain = channel.map(|bit| {
            let value = (bit & 1) ^ white.bit();
            c.bit(value);
            value
        });
        *byte = bits_to_u32(&plain) as u8;
    }
    let mut check = [0; 24];
    crc_bits(c.state, &mut check);
    let mut valid = true;
    for (expected, b) in check.into_iter().zip(&bits[n * 8..n * 8 + 24]) {
        valid &= expected == ((b & 1) ^ white.bit());
    }
    out.crc24_ok = i32::from(valid);
    out.payload_len = out.length;
    if valid { Status::Ok } else { Status::Crc24 }
}
pub fn decode_broadcast(bits: &[u8], seed: u8, sync: &[u8; 32], out: &mut Frame) -> Status {
    *out = Frame {
        seed,
        ..Frame::default()
    };
    if bits.len() < 64 {
        return Status::NeedMore;
    }
    if !bits[..32].iter().zip(sync).all(|(a, b)| a & 1 == b & 1) {
        return Status::SyncMismatch;
    }
    out.crc12_init = crc12_init(sync);
    let mut white = White::new(seed);
    let h = header(&bits[32..64], &mut white);
    out.broadcast_type = bits_to_u32(&h[..3]) as u8;
    out.packet_type = bits_to_u32(&h[3..6]) as u8;
    out.reserved = bits_to_u32(&h[6..12]) as u8;
    out.length = bits_to_u32(&h[12..20]) as u16;
    out.crc12_ok = i32::from(header_ok(&h, out.crc12_init));
    out.has_crc24 = 1;
    let needed = 88 + out.length as usize * 8;
    out.total_bits_from_sync = needed as u16;
    if out.crc12_ok == 0 {
        return Status::Crc12;
    }
    if bits.len() < needed {
        return Status::NeedMore;
    }
    body(&bits[64..needed], &mut white, BROADCAST_CRC_INIT, out)
}
pub fn decode_connect_config(bits: &[u8], config: &Config, out: &mut Frame) -> Status {
    if !config.valid() {
        return Status::BadConfig;
    }
    *out = Frame {
        kind: 1,
        seed: config.white_seed,
        ..Frame::default()
    };
    if config.crc_type != 24 {
        return Status::UnsupportedCrc;
    }
    if bits.len() < 64 {
        return Status::NeedMore;
    }
    let sync = sync(config.lid);
    if bits[..32] != sync {
        return Status::SyncMismatch;
    }
    out.crc12_init = crc12_init(&sync);
    let mut white = White::new(config.white_seed);
    let h = header(&bits[32..64], &mut white);
    if !header_ok(&h, out.crc12_init) {
        return Status::Crc12;
    }
    out.crc12_ok = 1;
    parse_connect(&h, out);
    if (out.conn_empty != 0 && out.length != 0)
        || (out.conn_empty == 0 && out.length == 0)
        || out.length as usize > config.limit()
    {
        return Status::BadLength;
    }
    if out.conn_empty != 0 {
        out.total_bits_from_sync = 64;
        out.crc24_ok = 1;
        return Status::Ok;
    }
    out.has_crc24 = 1;
    let needed = 88 + out.length as usize * 8;
    out.total_bits_from_sync = needed as u16;
    if bits.len() < needed {
        return Status::NeedMore;
    }
    body(&bits[64..needed], &mut white, config.crc_init, out)
}
pub fn decode_connect(bits: &[u8], sync: &[u8; 32], out: &mut Frame) -> Status {
    *out = Frame {
        kind: 1,
        ..Frame::default()
    };
    if bits.len() < 64 {
        return Status::NeedMore;
    }
    if !bits[..32].iter().zip(sync).all(|(a, b)| a & 1 == b & 1) {
        return Status::SyncMismatch;
    }
    out.crc12_init = crc12_init(sync);
    let found = (0..128).find_map(|seed| {
        let h = header(&bits[32..64], &mut White::new(seed));
        header_ok(&h, out.crc12_init).then_some((seed, h))
    });
    let Some((seed, h)) = found else {
        return Status::Crc12;
    };
    out.seed = seed;
    out.crc12_ok = 1;
    parse_connect(&h, out);
    if out.conn_empty != 0 && out.length == 0 {
        out.crc24_ok = 1;
        out.total_bits_from_sync = 64;
        return Status::Ok;
    }
    if out.conn_empty != 0 || out.length == 0 {
        return Status::BadLength;
    }
    Status::NeedConfig
}
