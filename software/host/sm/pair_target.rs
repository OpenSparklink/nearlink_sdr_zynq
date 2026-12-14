// SPDX-License-Identifier: AGPL-3.0-only

//! T-side Just Works pairing on the connection owner; entropy/work are explicit.
use crate::cmtc;
pub use crate::pair_crypto::{Frame, Received};
use crate::pair_crypto::{crypto_error, mac, reverse};
use sle_crypto::{
    crypto::{self, Random, Secret, equal, wipe},
    pairing_abi::*,
};
pub type Target = terminal_pair_t;
pub type Config = sle_pair_config_t;
pub type Work = sle_pair_work_t;
pub type WorkResult = sle_pair_work_result_t;
pub type Pdu = sle_pair_pdu_t;
pub type Material = sle_pair_material_t;
pub type Result<T> = core::result::Result<T, i32>;
pub trait PairingSecurity {
    fn public_key_confirm(&self, peer: &[u8; 64], transcript: &[u8; 144]) -> Result<[u8; 16]>;
    fn derive_ltk(&self, context: &[u8; 44]) -> Result<()>;
    fn auth_confirm(&self, transcript: &[u8; 53]) -> Result<[u8; 16]>;
    fn auth_check(&self, transcript: &[u8; 53], expected: &[u8; 16]) -> Result<()>;
}
const IDLE: u32 = terminal_pair_t_state_TERMINAL_T_IDLE;
const READY: u32 = terminal_pair_t_state_TERMINAL_T_READY;
const WAIT_PUBLIC: u32 = terminal_pair_t_state_TERMINAL_T_WAIT_PUBLIC;
const WAIT_WORK: u32 = terminal_pair_t_state_TERMINAL_T_WAIT_WORK;
const WAIT_RA: u32 = terminal_pair_t_state_TERMINAL_T_WAIT_RA;
const WAIT_DH: u32 = terminal_pair_t_state_TERMINAL_T_WAIT_DH;
const WAIT_SECURITY: u32 = terminal_pair_t_state_TERMINAL_T_WAIT_SECURITY;
const WAIT_START: u32 = terminal_pair_t_state_TERMINAL_T_WAIT_START;
const WAIT_START_TX: u32 = terminal_pair_t_state_TERMINAL_T_WAIT_START_TX;
const ENCRYPTED: u32 = terminal_pair_t_state_TERMINAL_T_ENCRYPTED;
const FAILED: u32 = terminal_pair_t_state_TERMINAL_T_FAILED;
const LIMIT: u64 = 1 << 39;
const PLAIN_MAX: usize = SLE_PAIR_PLAIN_MAX as usize;
const WIRE_MAX: usize = SLE_PAIR_WIRE_MAX as usize;
fn secrets(p: &mut Target) {
    wipe(&mut p.private_be);
    wipe(&mut p.dh);
    wipe(&mut p.ra);
    wipe(&mut p.rb);
    wipe(&mut p.lk);
    wipe(&mut p.expected_g);
    wipe(&mut p.t_check);
    wipe(&mut p.cookie);
}
fn session_inputs(p: &mut Target) {
    wipe(&mut p.giv);
    wipe(&mut p.tiv);
}
fn fail(p: &mut Target, error: i32) -> i32 {
    if p.state == FAILED {
        return p.error;
    }
    secrets(p);
    session_inputs(p);
    wipe(&mut p.key);
    wipe(&mut p.iv);
    for q in &mut p.queue {
        crypto::clear_pdu(q);
    }
    p.count = 0;
    wipe(&mut p.tx_plain);
    wipe(&mut p.tx_wire);
    wipe(&mut p.rx_wire);
    p.tx_valid = 0;
    p.rx_valid = 0;
    p.state = FAILED;
    p.active = 0;
    p.rx_secure = 0;
    p.tx_secure = 0;
    p.error = error;
    error
}
fn state(p: &mut Target, s: u32) {
    p.state = s;
    p.step_ms = p.now_ms;
}
fn queue(p: &mut Target, op: u16, data: &[u8]) -> Result<()> {
    if p.count == 4 || data.len() + 3 > SLE_PAIR_CTRL_MAX as usize {
        return Err(fail(p, SLE_PAIR_ERR_QUEUE));
    }
    let q = &mut p.queue[((p.head + p.count) % 4) as usize];
    crypto::clear_pdu(q);
    q.data[..2].copy_from_slice(&op.to_le_bytes());
    q.data[2] = data.len() as u8;
    q.data[3..3 + data.len()].copy_from_slice(data);
    q.len = data.len() + 3;
    q.encrypted = p.tx_secure;
    p.count += 1;
    Ok(())
}
pub fn init(p: &mut Target, cfg: Config) -> Result<()> {
    crypto::clear_target(p);
    if cfg.rng.is_none()
        || !matches!(cfg.variant, SLE_PAIR_PROFILE_WS63 | SLE_PAIR_V_COUNT_PLAIN)
        || equal(&cfg.g_addr, &cfg.t_addr)
    {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    p.cfg = cfg;
    if p.cfg.step_timeout_ms == 0 {
        p.cfg.step_timeout_ms = 5000;
    }
    if p.cfg.total_timeout_ms == 0 {
        p.cfg.total_timeout_ms = 30000;
    }
    Ok(())
}
pub fn prepare(p: &mut Target, rng: &mut dyn Random) -> Result<()> {
    prepare_inner(p, rng, false)
}
pub fn prepare_external(p: &mut Target, rng: &mut dyn Random) -> Result<()> {
    prepare_inner(p, rng, true)
}
fn prepare_inner(p: &mut Target, rng: &mut dyn Random, external: bool) -> Result<()> {
    if p.state != IDLE
        || p.cfg.rng.is_none()
        || !matches!(
            p.cfg.variant,
            SLE_PAIR_PROFILE_WS63 | SLE_PAIR_V_COUNT_PLAIN
        )
    {
        return Err(SLE_PAIR_ERR_STATE);
    }
    let result = (|| {
        if !external {
            let (private, public) = crypto::keygen(rng)?;
            p.private_be.copy_from_slice(&private.0);
            p.public_le[..32].copy_from_slice(&reverse::<32>(&public[..32]));
            p.public_le[32..].copy_from_slice(&reverse::<32>(&public[32..]));
        }
        rng.fill(&mut p.rb)?;
        rng.fill(&mut p.tiv)?;
        rng.fill(&mut p.cookie)?;
        Ok(())
    })();
    if let Err(error) = result {
        return Err(fail(p, crypto_error(error)));
    }
    state(p, READY);
    Ok(())
}
pub fn tick(p: &mut Target, now: u64) -> Result<()> {
    if p.state == FAILED {
        return Err(p.error);
    }
    if p.active != 0 && now < p.now_ms {
        return Err(fail(p, SLE_PAIR_ERR_CLOCK));
    }
    p.now_ms = now;
    if p.active != 0
        && (now - p.step_ms >= p.cfg.step_timeout_ms || now - p.start_ms >= p.cfg.total_timeout_ms)
    {
        return Err(fail(p, SLE_PAIR_ERR_TIMEOUT));
    }
    Ok(())
}
pub fn pop(p: &mut Target, out: &mut Pdu) -> bool {
    crypto::clear_pdu(out);
    if p.count == 0 {
        return false;
    }
    let q = &mut p.queue[p.head as usize];
    out.data.copy_from_slice(&q.data);
    out.len = q.len;
    out.encrypted = q.encrypted;
    crypto::clear_pdu(q);
    p.head = (p.head + 1) % 4;
    p.count -= 1;
    true
}
pub fn take_work(p: &mut Target, out: &mut Work) -> Result<()> {
    if p.state != WAIT_WORK || p.work_taken != 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    crypto::clear_work(out);
    out.cookie = p.cookie;
    out.private_be = p.private_be;
    out.peer_le = p.g_public;
    out.rng = p.cfg.rng;
    out.rng_ctx = p.cfg.rng_ctx;
    out.valid = 1;
    wipe(&mut p.private_be);
    p.work_taken = 1;
    Ok(())
}
pub fn finish_work(p: &mut Target, result: &mut WorkResult, now: u64) -> Result<()> {
    let outcome = (|| {
        tick(p, now)?;
        if p.state != WAIT_WORK
            || p.work_taken == 0
            || result.valid == 0
            || !equal(&result.cookie, &p.cookie)
        {
            return Err(SLE_PAIR_ERR_STATE);
        }
        if result.error != 0 {
            return Err(fail(p, result.error));
        }
        p.dh = result.shared_le;
        let mut msg = Secret([0; 128]);
        msg.0[..64].copy_from_slice(&p.g_public);
        msg.0[64..].copy_from_slice(&p.public_le);
        let confirm = Secret(mac(&p.rb, &msg.0)?);
        state(p, WAIT_RA);
        let result = queue(p, 0x138, &confirm.0);
        wipe(&mut p.cookie);
        result
    })();
    crypto::clear_result(result);
    outcome
}
pub fn finish_external_work(p: &mut Target, security: &dyn PairingSecurity) -> Result<()> {
    if p.state != WAIT_WORK || p.work_taken != 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    let mut transcript = Secret([0; 144]);
    transcript.0[..64].copy_from_slice(&p.g_public);
    transcript.0[64..128].copy_from_slice(&p.public_le);
    transcript.0[128..].copy_from_slice(&p.rb);
    let confirm = Secret(
        security
            .public_key_confirm(&p.g_public, &transcript.0)
            .map_err(|e| fail(p, e))?,
    );
    state(p, WAIT_RA);
    wipe(&mut p.cookie);
    queue(p, 0x138, &confirm.0)
}
fn ltk_context(p: &Target) -> Secret<44> {
    let mut context = Secret([0; 44]);
    context.0[..16].copy_from_slice(&p.ra);
    context.0[16..32].copy_from_slice(&p.rb);
    context.0[32..38].copy_from_slice(&p.cfg.g_addr);
    context.0[38..].copy_from_slice(&p.cfg.t_addr);
    context
}
fn auth_message(p: &Target, random: &[u8; 16]) -> Secret<53> {
    let mut msg = Secret([0; 53]);
    msg.0[..16].copy_from_slice(random);
    msg.0[32..41].copy_from_slice(&[p.g_io, 3, 1, 2, 2, 2, 2, 0, 0]);
    msg.0[41..47].copy_from_slice(&p.cfg.g_addr);
    msg.0[47..].copy_from_slice(&p.cfg.t_addr);
    msg
}
fn derive(p: &mut Target) -> Result<()> {
    let mut m = Secret([0; 46]);
    m.0[..2].copy_from_slice(b"kl");
    m.0[2..].copy_from_slice(&ltk_context(p).0);
    let result = (|| {
        p.lk = mac(&p.dh, &m.0)?;
        m.0[1] = b'd';
        let dk = Secret(mac(&p.dh, &m.0)?);
        p.expected_g = mac(&dk.0, &auth_message(p, &p.ra).0)?;
        p.t_check = mac(&dk.0, &auth_message(p, &p.rb).0)?;
        Ok(())
    })();
    wipe(&mut p.dh);
    result
}
fn session(p: &mut Target) -> Result<()> {
    let mut skd = Secret([0; 16]);
    skd.0[..8].copy_from_slice(&p.giv[4..]);
    skd.0[8..].copy_from_slice(&p.tiv[4..]);
    let key = Secret(reverse::<16>(&p.lk));
    let input = Secret(reverse::<16>(&skd.0));
    p.key = if p.cfg.variant & SLE_PAIR_V_KDF_ECB != 0 {
        crypto::aes_block(&key.0, &input.0)
    } else {
        crypto::cmac(&key.0, &input.0)
    }
    .map_err(crypto_error)?;
    p.iv[..4].copy_from_slice(&p.giv[..4]);
    p.iv[4..].copy_from_slice(&p.tiv[..4]);
    for (a, b) in p.iv[..4].iter_mut().zip(p.cfg.sync_low32.to_le_bytes()) {
        *a ^= b;
    }
    Ok(())
}
fn pair_op(op: u16) -> bool {
    matches!(op,4..=9|0x133..=0x149|0x1ff)
}
fn expect(p: &Target, s: u32, data: &[u8], len: usize) -> Result<()> {
    if p.state != s {
        Err(SLE_PAIR_ERR_STATE)
    } else if data.len() != len {
        Err(SLE_PAIR_ERR_LENGTH)
    } else {
        Ok(())
    }
}
fn dispatch_inner(
    p: &mut Target,
    op: u16,
    d: &[u8],
    security: Option<&dyn PairingSecurity>,
) -> Result<()> {
    match op {
        0x1ff | 0x147 => Err(SLE_PAIR_ERR_REMOTE),
        0x134 => {
            expect(p, READY, d, 10)?;
            if d[0] > 4
                || d[1] != 0
                || d[2] != 5
                || d[3] != 16
                || d[4] != 0
                || d[9] != 0
                || d[5..9].iter().any(|v| v & 2 == 0)
            {
                return Err(SLE_PAIR_ERR_UNSUPPORTED);
            }
            if d[5] & 0xf0 != 0 || d[6] & 0xf0 != 0 || d[7] & 0xfc != 0 || d[8] & 0xfc != 0 {
                return Err(SLE_PAIR_ERR_PARAMETER);
            }
            p.g_io = d[0];
            p.active = 1;
            p.start_ms = p.now_ms;
            state(p, WAIT_PUBLIC);
            queue(p, 0x135, &[3, 0, 5, 16, 0, 2, 2, 2, 2, 0])
        }
        0x136 => {
            expect(p, WAIT_PUBLIC, d, 70)?;
            if d[..6] != [16, 1, 2, 2, 2, 2] {
                return Err(SLE_PAIR_ERR_UNSUPPORTED);
            }
            if equal(&d[6..], &p.public_le) {
                return Err(SLE_PAIR_ERR_PUBLIC_KEY);
            }
            p.g_public.copy_from_slice(&d[6..]);
            state(p, WAIT_WORK);
            let public = p.public_le;
            queue(p, 0x137, &public)
        }
        0x139 => {
            expect(p, WAIT_RA, d, 16)?;
            p.ra.copy_from_slice(d);
            if let Some(security) = security {
                security.derive_ltk(&ltk_context(p).0)?;
                p.t_check = security.auth_confirm(&auth_message(p, &p.rb).0)?;
            } else {
                derive(p)?;
            }
            state(p, WAIT_DH);
            let rb = Secret(p.rb);
            queue(p, 0x13a, &rb.0)
        }
        0x141 => {
            expect(p, WAIT_DH, d, 16)?;
            if let Some(security) = security {
                security
                    .auth_check(&auth_message(p, &p.ra).0, d.try_into().unwrap())
                    .map_err(|_| SLE_PAIR_ERR_DHKEY)?;
            } else if !equal(d, &p.expected_g) {
                return Err(SLE_PAIR_ERR_DHKEY);
            }
            state(p, WAIT_SECURITY);
            let check = Secret(p.t_check);
            queue(p, 0x142, &check.0)
        }
        4 => {
            if p.state != WAIT_SECURITY {
                return Err(SLE_PAIR_ERR_STATE);
            }
            if d.len() != 13 || d[12] != 0 {
                return Err(SLE_PAIR_ERR_PARAMETER);
            }
            p.giv.copy_from_slice(&d[..12]);
            if security.is_none() {
                session(p)?;
            }
            let tiv = Secret(p.tiv);
            queue(p, 5, &tiv.0)?;
            queue(p, 6, &[])?;
            secrets(p);
            if security.is_none() {
                session_inputs(p);
            }
            state(p, WAIT_START);
            Ok(())
        }
        7 => {
            if p.state != WAIT_START || p.rx_secure == 0 {
                return Err(SLE_PAIR_ERR_STATE);
            }
            if !d.is_empty() {
                return Err(SLE_PAIR_ERR_LENGTH);
            }
            p.tx_secure = 1;
            state(p, WAIT_START_TX);
            queue(p, 7, &[])
        }
        _ => Err(SLE_PAIR_ERR_UNSUPPORTED),
    }
}
fn dispatch(
    p: &mut Target,
    op: u16,
    d: &[u8],
    security: Option<&dyn PairingSecurity>,
) -> Result<()> {
    dispatch_inner(p, op, d, security).map_err(|e| fail(p, e))
}
fn nonce(p: &Target, count: u64, tx: bool) -> [u8; 13] {
    let mut n = [0; 13];
    n[..5].copy_from_slice(&count.to_le_bytes()[..5]);
    if tx == (p.cfg.t_first != 0) {
        n[4] |= 0x80;
    }
    n[5..].copy_from_slice(&p.iv);
    n
}

pub fn receive(
    p: &mut Target,
    peer: &[u8; 6],
    frame: Frame<'_>,
    now: u64,
    out: &mut [u8],
) -> Result<Received> {
    receive_with_security(p, peer, frame, now, out, None)
}
pub fn receive_with_security(
    p: &mut Target,
    peer: &[u8; 6],
    frame: Frame<'_>,
    now: u64,
    out: &mut [u8],
    security: Option<&dyn PairingSecurity>,
) -> Result<Received> {
    let Frame {
        kind,
        data: wire,
        sn,
        duplicate,
    } = frame;
    if sn > 1 || !matches!(kind, 0 | 2 | 3) {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    tick(p, now)?;
    if !equal(peer, &p.cfg.g_addr) {
        return Err(fail(p, SLE_PAIR_ERR_IDENTITY));
    }
    if wire.is_empty() || wire.len() > WIRE_MAX {
        return Err(fail(p, SLE_PAIR_ERR_LENGTH));
    }
    if duplicate {
        if p.rx_valid == 0
            || sn != p.rx_sn
            || kind != p.rx_type
            || wire.len() != p.rx_len
            || !equal(wire, &p.rx_wire[..wire.len()])
        {
            return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
        }
        return Ok(Received {
            length: 0,
            pairing: p.rx_pair != 0,
            duplicate: true,
        });
    }
    if p.rx_valid != 0 && sn == p.rx_sn {
        return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
    }
    if p.rx_next >= LIMIT {
        return Err(fail(p, SLE_PAIR_ERR_COUNTER));
    }
    if p.external_cipher != 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    let secure = p.rx_secure != 0;
    if secure && wire.len() < 5 {
        return Err(fail(p, SLE_PAIR_ERR_LENGTH));
    }
    let n = wire.len() - if secure { 4 } else { 0 };
    if out.len() < n {
        return Err(SLE_PAIR_ERR_BUFFER);
    }
    if n > PLAIN_MAX {
        return Err(fail(p, SLE_PAIR_ERR_LENGTH));
    }
    let mut plain = Secret([0; PLAIN_MAX]);
    if secure {
        let tag: &[u8; 4] = wire[n..].try_into().unwrap();
        if crypto::ccm_decrypt(
            &p.key,
            &nonce(p, p.rx_next, false),
            &[0],
            &wire[..n],
            tag,
            &mut plain.0[..n],
        )
        .is_err()
        {
            return Err(fail(p, SLE_PAIR_ERR_MIC));
        }
    } else {
        plain.0[..n].copy_from_slice(wire);
    }
    let pairing = if kind == 3 {
        if n < 3 || n != plain.0[2] as usize + 3 {
            return Err(fail(p, SLE_PAIR_ERR_LENGTH));
        }
        let op = u16::from_le_bytes([plain.0[0], plain.0[1]]);
        let pairing = pair_op(op);
        if pairing {
            dispatch(p, op, &plain.0[3..n], security)?;
        }
        pairing
    } else {
        if p.state != ENCRYPTED
            && !(kind == 0
                && !secure
                && (cmtc::request_pdu(&plain.0[..n]) || cmtc::response_pdu(&plain.0[..n])))
        {
            return Err(fail(p, SLE_PAIR_ERR_STATE));
        }
        false
    };
    out[..n].copy_from_slice(&plain.0[..n]);
    p.rx_wire[..wire.len()].copy_from_slice(wire);
    p.rx_len = wire.len();
    p.rx_sn = sn;
    p.rx_type = kind;
    p.rx_valid = 1;
    p.rx_cached_secure = i32::from(secure);
    p.rx_pair = i32::from(pairing);
    p.rx_next += 1;
    Ok(Received {
        length: n,
        pairing,
        duplicate: false,
    })
}
pub fn transmit(p: &mut Target, frame: Frame<'_>, out: &mut [u8]) -> Result<usize> {
    let Frame {
        kind,
        data,
        sn,
        duplicate: retx,
    } = frame;
    if data.is_empty() || sn > 1 || !matches!(kind, 0 | 2 | 3) {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    if p.state == FAILED {
        return Err(p.error);
    }
    if data.len() > PLAIN_MAX {
        return Err(SLE_PAIR_ERR_LENGTH);
    }
    if retx {
        if p.tx_valid == 0
            || sn != p.tx_sn
            || kind != p.tx_type
            || data.len() != p.tx_len
            || !equal(data, &p.tx_plain[..data.len()])
        {
            return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
        }
        if out.len() < p.tx_wire_len {
            return Err(SLE_PAIR_ERR_BUFFER);
        }
    } else {
        if p.tx_valid != 0 && (p.tx_submitted == 0 || sn == p.tx_sn) {
            return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
        }
        if kind != 3
            && p.state != ENCRYPTED
            && !(kind == 0
                && p.tx_secure == 0
                && (cmtc::response_pdu(data) || cmtc::request_pdu(data)))
        {
            return Err(fail(p, SLE_PAIR_ERR_STATE));
        }
        if p.tx_secure != 0
            && p.state != ENCRYPTED
            && (p.state != WAIT_START_TX || kind != 3 || data != [7, 0, 0])
        {
            return Err(fail(p, SLE_PAIR_ERR_STATE));
        }
        let cipher = p.tx_secure != 0 && p.external_cipher == 0;
        let n = data.len() + if cipher { 4 } else { 0 };
        if out.len() < n {
            return Err(SLE_PAIR_ERR_BUFFER);
        }
        if p.tx_next >= LIMIT {
            return Err(fail(p, SLE_PAIR_ERR_COUNTER));
        }
        if p.external_cipher != 0 && p.tx_secure == 0 {
            return Err(fail(p, SLE_PAIR_ERR_STATE));
        }
        if cipher {
            let nc = nonce(p, p.tx_next, true);
            let mut tag = [0; 4];
            if crypto::ccm_encrypt(
                &p.key,
                &nc,
                &[0],
                data,
                &mut p.tx_wire[..data.len()],
                &mut tag,
            )
            .is_err()
            {
                return Err(fail(p, SLE_PAIR_ERR_CRYPTO));
            }
            p.tx_wire[data.len()..n].copy_from_slice(&tag);
            p.tx_next += 1;
        } else {
            p.tx_wire[..data.len()].copy_from_slice(data);
        }
        p.tx_plain[..data.len()].copy_from_slice(data);
        p.tx_len = data.len();
        p.tx_wire_len = n;
        p.tx_sn = sn;
        p.tx_type = kind;
        p.tx_valid = 1;
        p.tx_submitted = 0;
        p.tx_cached_secure = p.tx_secure;
    }
    out[..p.tx_wire_len].copy_from_slice(&p.tx_wire[..p.tx_wire_len]);
    Ok(p.tx_wire_len)
}
pub fn submitted(p: &mut Target, sn: u8) -> Result<()> {
    if sn > 1 {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    if p.state == FAILED {
        return Err(p.error);
    }
    if p.tx_valid == 0 || p.tx_sn != sn {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if p.tx_submitted != 0 {
        return Ok(());
    }
    if p.tx_cached_secure == 0 {
        if p.tx_next >= LIMIT {
            return Err(fail(p, SLE_PAIR_ERR_COUNTER));
        }
        p.tx_next += 1;
        if p.tx_type == 3 && p.tx_len == 3 && p.tx_plain[..3] == [6, 0, 0] {
            if p.state != WAIT_START {
                return Err(fail(p, SLE_PAIR_ERR_STATE));
            }
            p.rx_secure = 1;
        }
    } else if p.state == WAIT_START_TX {
        state(p, ENCRYPTED);
        p.active = 0;
    }
    p.tx_submitted = 1;
    Ok(())
}
fn handoff_ready(p: &Target) -> Result<()> {
    if p.state != WAIT_START
        || p.rx_secure == 0
        || p.tx_secure != 0
        || p.external_cipher != 0
        || p.tx_submitted == 0
        || p.tx_type != 3
        || p.tx_len != 3
        || p.tx_plain[..3] != [6, 0, 0]
    {
        return Err(SLE_PAIR_ERR_STATE);
    }
    Ok(())
}
pub fn handoff(p: &mut Target, out: &mut Material) -> Result<()> {
    crypto::clear_material(out);
    handoff_ready(p)?;
    out.key = p.key;
    out.iv = p.iv;
    out.tx_next = p.tx_next;
    out.rx_next = p.rx_next;
    out.tx_direction = u8::from(p.cfg.t_first != 0);
    out.rx_direction = out.tx_direction ^ 1;
    wipe(&mut p.key);
    wipe(&mut p.iv);
    p.external_cipher = 1;
    Ok(())
}
pub fn handoff_external(
    p: &mut Target,
    activate: impl FnOnce(&[u8; 28]) -> Result<()>,
) -> Result<()> {
    handoff_ready(p)?;
    let mut context = Secret([0; 28]);
    context.0[..12].copy_from_slice(&p.giv);
    context.0[12..24].copy_from_slice(&p.tiv);
    context.0[24..].copy_from_slice(&p.cfg.sync_low32.to_le_bytes());
    activate(&context.0).map_err(|e| fail(p, e))?;
    session_inputs(p);
    p.external_cipher = 1;
    Ok(())
}
pub fn authenticated_control(
    p: &mut Target,
    peer: &[u8; 6],
    data: &[u8],
    now: u64,
) -> Result<bool> {
    tick(p, now)?;
    if p.external_cipher == 0 || p.rx_secure == 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if !equal(peer, &p.cfg.g_addr) {
        return Err(fail(p, SLE_PAIR_ERR_IDENTITY));
    }
    if data.len() < 3 || data.len() != data[2] as usize + 3 {
        return Err(fail(p, SLE_PAIR_ERR_LENGTH));
    }
    let op = u16::from_le_bytes([data[0], data[1]]);
    let pair = pair_op(op);
    if pair {
        dispatch(p, op, &data[3..], None)?;
    }
    Ok(pair)
}
pub fn observe_counters(p: &mut Target, tx: u64, rx: u64) -> Result<()> {
    if p.external_cipher == 0 || p.rx_secure == 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if tx < p.tx_next || rx < p.rx_next || tx > LIMIT || rx > LIMIT {
        return Err(fail(p, SLE_PAIR_ERR_COUNTER));
    }
    p.tx_next = tx;
    p.rx_next = rx;
    Ok(())
}
