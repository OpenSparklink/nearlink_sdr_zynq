// SPDX-License-Identifier: AGPL-3.0-only

//! G-side Just Works profile and shared ECDH work. State transitions are
//! serialized on the connection owner; worker inputs contain no live state.
pub use crate::pair_crypto::{Frame, Received};
use crate::pair_crypto::{crypto_error, mac, reverse};
use sle_crypto::{
    crypto::{self, Random, Secret, equal, wipe},
    pairing_abi::*,
};
pub type Pair = sle_pair_t;
pub type Config = sle_pair_config_t;
pub type Work = sle_pair_work_t;
pub type WorkResult = sle_pair_work_result_t;
pub type Pdu = sle_pair_pdu_t;
pub type Material = sle_pair_material_t;
pub type Status = sle_pair_status_t;
pub type Result<T> = core::result::Result<T, i32>;
const IDLE: u32 = sle_pair_state_t_SLE_PAIR_IDLE;
const READY: u32 = sle_pair_state_t_SLE_PAIR_READY;
const WAIT_RESPONSE: u32 = sle_pair_state_t_SLE_PAIR_WAIT_RESPONSE;
const WAIT_PUBLIC: u32 = sle_pair_state_t_SLE_PAIR_WAIT_PUBLIC_KEY;
const WAIT_ECDH: u32 = sle_pair_state_t_SLE_PAIR_WAIT_ECDH;
const WAIT_CONFIRM: u32 = sle_pair_state_t_SLE_PAIR_WAIT_CONFIRM;
const WAIT_RB: u32 = sle_pair_state_t_SLE_PAIR_WAIT_RB;
const WAIT_DH: u32 = sle_pair_state_t_SLE_PAIR_WAIT_DHKEY;
const WAIT_SECURITY_RESPONSE: u32 = sle_pair_state_t_SLE_PAIR_WAIT_SECURITY_RESPONSE;
const WAIT_SECURITY_START: u32 = sle_pair_state_t_SLE_PAIR_WAIT_SECURITY_START;
const WAIT_ACK: u32 = sle_pair_state_t_SLE_PAIR_WAIT_SECURITY_ACK;
const ENCRYPTED: u32 = sle_pair_state_t_SLE_PAIR_ENCRYPTED;
const FAILED: u32 = sle_pair_state_t_SLE_PAIR_FAILED;
const LIMIT: u64 = 1 << 39;
const PLAIN_MAX: usize = SLE_PAIR_PLAIN_MAX as usize;
const WIRE_MAX: usize = SLE_PAIR_WIRE_MAX as usize;
const CTRL_MAX: usize = SLE_PAIR_CTRL_INPUT_MAX as usize;
fn erase_keys(p: &mut Pair) {
    wipe(&mut p.private_be);
    wipe(&mut p.dh_le);
    wipe(&mut p.link_key);
    wipe(&mut p.expected_dh);
    wipe(&mut p.ra);
    wipe(&mut p.rb);
    wipe(&mut p.giv_skd);
    wipe(&mut p.cookie);
    wipe(&mut p.t_confirm);
}
fn reason(error: i32) -> u8 {
    match error {
        SLE_PAIR_ERR_DHKEY => 8,
        SLE_PAIR_ERR_UNSUPPORTED => 2,
        SLE_PAIR_ERR_IDENTITY
        | SLE_PAIR_ERR_LENGTH
        | SLE_PAIR_ERR_PARAMETER
        | SLE_PAIR_ERR_PUBLIC_KEY => 9,
        _ => 10,
    }
}
fn fail(p: &mut Pair, error: i32) -> i32 {
    if p.state == FAILED {
        return p.error;
    }
    let notify = p.active != 0 && p.secure == 0 && error != SLE_PAIR_ERR_REMOTE;
    p.error = error;
    p.failure_reason = reason(error);
    p.state = FAILED;
    p.active = 0;
    p.secure = 0;
    p.pending = 0;
    p.start_sent = 0;
    erase_keys(p);
    crypto::clear_cipher(&mut p.cipher);
    crypto::clear_pdu(&mut p.outgoing);
    if notify {
        p.outgoing.data[..4].copy_from_slice(&[255, 1, 1, p.failure_reason]);
        p.outgoing.len = 4;
        p.pending = 1;
    }
    error
}
fn transition(p: &mut Pair, state: u32, now: u64) {
    p.state = state;
    p.step_ms = now;
}
fn queue(p: &mut Pair, op: u16, data: &[u8]) -> Result<()> {
    if p.pending != 0 {
        return Err(fail(p, SLE_PAIR_ERR_QUEUE));
    }
    if data.len() + 3 > p.outgoing.data.len() {
        return Err(fail(p, SLE_PAIR_ERR_LENGTH));
    }
    crypto::clear_pdu(&mut p.outgoing);
    p.outgoing.data[..2].copy_from_slice(&op.to_le_bytes());
    p.outgoing.data[2] = data.len() as u8;
    p.outgoing.data[3..3 + data.len()].copy_from_slice(data);
    p.outgoing.len = data.len() + 3;
    p.outgoing.encrypted = p.secure;
    p.pending = 1;
    Ok(())
}
pub fn init(p: &mut Pair, cfg: Config) -> Result<()> {
    crypto::clear_pair(p);
    if cfg.rng.is_none() || equal(&cfg.g_addr, &cfg.t_addr) || cfg.variant & !SLE_PAIR_V_MASK != 0 {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    p.cfg = cfg;
    if p.cfg.step_timeout_ms == 0 {
        p.cfg.step_timeout_ms = 5000;
    }
    if p.cfg.total_timeout_ms == 0 {
        p.cfg.total_timeout_ms = 30000;
    }
    p.state = IDLE;
    p.confirm_matches = -1;
    Ok(())
}
pub fn prepare(p: &mut Pair, rng: &mut dyn Random) -> Result<()> {
    if p.state != IDLE {
        return Err(SLE_PAIR_ERR_STATE);
    }
    let result = (|| {
        let (private, public) = crypto::keygen(rng)?;
        p.private_be = private.0;
        p.public_le[..32].copy_from_slice(&reverse::<32>(&public[..32]));
        p.public_le[32..].copy_from_slice(&reverse::<32>(&public[32..]));
        rng.fill(&mut p.ra)?;
        rng.fill(&mut p.giv_skd)?;
        rng.fill(&mut p.cookie)?;
        Ok(())
    })();
    if let Err(e) = result {
        return Err(fail(p, crypto_error(e)));
    }
    p.state = READY;
    Ok(())
}
pub fn start(p: &mut Pair, now: u64) -> Result<()> {
    if p.state != READY {
        return Err(SLE_PAIR_ERR_STATE);
    }
    p.active = 1;
    p.start_ms = now;
    p.last_ms = now;
    transition(p, WAIT_RESPONSE, now);
    queue(p, 0x134, &[3, 0, 5, 16, 0, 2, 2, 2, 2, 0])
}
pub fn tick(p: &mut Pair, now: u64) -> Result<()> {
    if p.state == FAILED {
        return Err(p.error);
    }
    if p.active == 0 {
        return Ok(());
    }
    if now < p.last_ms {
        return Err(fail(p, SLE_PAIR_ERR_CLOCK));
    }
    p.last_ms = now;
    if now - p.step_ms >= p.cfg.step_timeout_ms || now - p.start_ms >= p.cfg.total_timeout_ms {
        return Err(fail(p, SLE_PAIR_ERR_TIMEOUT));
    }
    Ok(())
}
pub fn pop(p: &mut Pair, out: &mut Pdu) -> bool {
    crypto::clear_pdu(out);
    if p.pending == 0 {
        return false;
    }
    out.data = p.outgoing.data;
    out.len = p.outgoing.len;
    out.encrypted = p.outgoing.encrypted;
    crypto::clear_pdu(&mut p.outgoing);
    p.pending = 0;
    true
}
pub fn status(p: &Pair) -> Status {
    Status {
        state: p.state,
        error: p.error,
        secure: p.secure,
        confirm_matches: p.confirm_matches,
        failure_reason: p.failure_reason,
        remote_reason: p.remote_reason,
        tx_next: p.cipher.tx_next,
        rx_next: p.cipher.rx_next,
    }
}
pub fn take_work(p: &mut Pair, out: &mut Work) -> Result<()> {
    if p.state != WAIT_ECDH || p.work_taken != 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    crypto::clear_work(out);
    out.cookie = p.cookie;
    out.private_be = p.private_be;
    out.peer_le = p.peer_le;
    out.rng = p.cfg.rng;
    out.rng_ctx = p.cfg.rng_ctx;
    out.valid = 1;
    wipe(&mut p.private_be);
    p.work_taken = 1;
    Ok(())
}
pub fn run_work(work: &mut Work, out: &mut WorkResult, rng: &mut dyn Random) -> Result<()> {
    crypto::clear_result(out);
    if work.valid == 0 || work.rng.is_none() {
        crypto::clear_work(work);
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    out.cookie = work.cookie;
    out.valid = 1;
    let mut public = [0; 64];
    public[..32].copy_from_slice(&reverse::<32>(&work.peer_le[..32]));
    public[32..].copy_from_slice(&reverse::<32>(&work.peer_le[32..]));
    let result = if !crypto::valid_point(&public) {
        Err(SLE_PAIR_ERR_PUBLIC_KEY)
    } else {
        crypto::ecdh(&work.private_be, &public, rng)
            .map_err(crypto_error)
            .map(|shared| {
                out.shared_le = reverse::<32>(&shared.0);
            })
    };
    if let Err(e) = result {
        out.error = e;
    }
    crypto::clear_work(work);
    result
}
fn send_ra(p: &mut Pair, now: u64) -> Result<()> {
    transition(p, WAIT_RB, now);
    let ra = Secret(p.ra);
    queue(p, 0x139, &ra.0)
}
pub fn finish_work(p: &mut Pair, r: &mut WorkResult, now: u64) -> Result<()> {
    let result = (|| {
        tick(p, now)?;
        if p.state != WAIT_ECDH || p.work_taken == 0 || r.valid == 0 || !equal(&r.cookie, &p.cookie)
        {
            return Err(SLE_PAIR_ERR_STATE);
        }
        if r.error != 0 {
            return Err(fail(p, r.error));
        }
        p.dh_le = r.shared_le;
        wipe(&mut p.cookie);
        if p.have_confirm != 0 {
            send_ra(p, now)
        } else {
            transition(p, WAIT_CONFIRM, now);
            Ok(())
        }
    })();
    crypto::clear_result(r);
    result
}
fn negotiate(p: &mut Pair, d: &[u8]) -> Result<()> {
    if d[0] > 4
        || d[1] > 1
        || d[2] & 0xf0 != 0
        || (d[2] & 3) > 1
        || d[4] & 0xfc != 0
        || d[5] & 0xf0 != 0
        || d[6] & 0xf0 != 0
        || d[7] & 0xfc != 0
        || d[8] & 0xfc != 0
        || d[9] > 1
        || d[3] < 16
    {
        return Err(SLE_PAIR_ERR_PARAMETER);
    }
    if d[1] != 0 || d[4] != 0 || d[9] != 0 || d[2] & 8 != 0 || d[5..9].iter().any(|b| b & 2 == 0) {
        return Err(SLE_PAIR_ERR_UNSUPPORTED);
    }
    p.peer_io = d[0];
    Ok(())
}
fn derive(p: &mut Pair) -> Result<[u8; 16]> {
    let mut msg = Secret([0; 128]);
    msg.0[..64].copy_from_slice(&p.public_le);
    msg.0[64..].copy_from_slice(&p.peer_le);
    let result = (|| {
        let confirm = Secret(mac(&p.rb, &msg.0)?);
        p.confirm_matches = i32::from(equal(&confirm.0, &p.t_confirm));
        msg.0[..2].copy_from_slice(b"kl");
        msg.0[2..18].copy_from_slice(&p.ra);
        msg.0[18..34].copy_from_slice(&p.rb);
        msg.0[34..40].copy_from_slice(&p.cfg.g_addr);
        msg.0[40..46].copy_from_slice(&p.cfg.t_addr);
        p.link_key = mac(&p.dh_le, &msg.0[..46])?;
        msg.0[1] = b'd';
        let dk = Secret(mac(&p.dh_le, &msg.0[..46])?);
        msg.0[..53].fill(0);
        msg.0[..16].copy_from_slice(&p.ra);
        msg.0[32] = 3;
        msg.0[33] = p.peer_io;
        msg.0[34] = 1;
        msg.0[35..39].fill(2);
        msg.0[41..47].copy_from_slice(&p.cfg.g_addr);
        msg.0[47..53].copy_from_slice(&p.cfg.t_addr);
        let g_check = mac(&dk.0, &msg.0[..53])?;
        msg.0[..16].copy_from_slice(&p.rb);
        p.expected_dh = mac(&dk.0, &msg.0[..53])?;
        Ok(g_check)
    })();
    wipe(&mut p.dh_le);
    result
}
fn session(p: &mut Pair, d: &[u8]) -> Result<()> {
    let v = p.cfg.variant;
    let mut skd = Secret([0; 16]);
    skd.0[..8].copy_from_slice(&p.giv_skd[4..]);
    skd.0[8..].copy_from_slice(&d[4..]);
    let result = (|| {
        let sk = Secret(if v & SLE_PAIR_V_KDF_ECB != 0 {
            let key = Secret(reverse::<16>(&p.link_key));
            let msg = Secret(reverse::<16>(&skd.0));
            let value = Secret(crypto::aes_block(&key.0, &msg.0).map_err(crypto_error)?);
            reverse::<16>(&value.0)
        } else {
            mac(&p.link_key, &skd.0)?
        });
        p.cipher.key = reverse::<16>(&sk.0);
        p.cipher.iv[..4].copy_from_slice(&p.giv_skd[..4]);
        p.cipher.iv[4..].copy_from_slice(&d[..4]);
        let sync = p.cfg.sync_low32.to_le_bytes();
        for (a, b) in p.cipher.iv[..4].iter_mut().zip(sync) {
            *a ^= b;
        }
        Ok(())
    })();
    erase_keys(p);
    result
}
fn nonce(p: &Pair, counter: u64, tx: bool) -> [u8; 13] {
    let mut n = [0; 13];
    n[..5].copy_from_slice(&counter.to_le_bytes()[..5]);
    if tx == (p.cfg.t_first == 0) {
        n[4] |= 0x80;
    }
    n[5..].copy_from_slice(&p.cipher.iv);
    n
}
pub fn seed_counters(p: &mut Pair, tx: u64, rx: u64) -> Result<()> {
    let c = &p.cipher;
    if p.cfg.variant & SLE_PAIR_V_COUNT_PLAIN == 0
        || p.state != WAIT_ACK
        || p.secure == 0
        || p.start_sent != 0
        || c.counters_seeded != 0
        || c.tx_valid != 0
        || c.rx_valid != 0
        || c.tx_next != 0
        || c.rx_next != 0
    {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if tx >= LIMIT || rx >= LIMIT {
        return Err(SLE_PAIR_ERR_COUNTER);
    }
    p.cipher.tx_next = tx;
    p.cipher.rx_next = rx;
    p.cipher.counters_seeded = 1;
    Ok(())
}
pub fn handoff(p: &mut Pair, out: &mut Material) -> Result<()> {
    crypto::clear_material(out);
    if p.state != WAIT_ACK
        || p.secure == 0
        || p.start_sent != 0
        || p.external_cipher != 0
        || p.cipher.tx_valid != 0
        || p.cipher.rx_valid != 0
        || (p.cfg.variant & SLE_PAIR_V_COUNT_PLAIN != 0 && p.cipher.counters_seeded == 0)
    {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if p.cfg.variant & !(SLE_PAIR_V_COUNT_PLAIN | SLE_PAIR_V_KDF_ECB) != 0 {
        return Err(SLE_PAIR_ERR_UNSUPPORTED);
    }
    out.key = p.cipher.key;
    out.iv = p.cipher.iv;
    out.tx_next = p.cipher.tx_next;
    out.rx_next = p.cipher.rx_next;
    out.tx_direction = u8::from(p.cfg.t_first == 0);
    out.rx_direction = out.tx_direction ^ 1;
    wipe(&mut p.cipher.key);
    wipe(&mut p.cipher.iv);
    p.external_cipher = 1;
    Ok(())
}
pub fn external_start_sent(p: &mut Pair) -> Result<()> {
    if p.external_cipher == 0
        || p.secure == 0
        || p.pending != 0
        || (p.state != WAIT_ACK && !(p.state == ENCRYPTED && p.start_sent != 0))
    {
        return Err(SLE_PAIR_ERR_STATE);
    }
    p.start_sent = 1;
    Ok(())
}
pub fn observe_counters(p: &mut Pair, tx: u64, rx: u64) -> Result<()> {
    if p.external_cipher == 0 || p.secure == 0 || !matches!(p.state, WAIT_ACK | ENCRYPTED) {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if tx < p.cipher.tx_next || rx < p.cipher.rx_next || tx > LIMIT || rx > LIMIT {
        return Err(fail(p, SLE_PAIR_ERR_COUNTER));
    }
    p.cipher.tx_next = tx;
    p.cipher.rx_next = rx;
    Ok(())
}
pub fn protect(p: &mut Pair, frame: Frame<'_>, out: &mut [u8]) -> Result<usize> {
    let Frame {
        data,
        sn,
        duplicate: retx,
        ..
    } = frame;
    if sn > 1 {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    if p.state == FAILED {
        return Err(p.error);
    }
    if p.secure == 0 || p.external_cipher != 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if data.len() > PLAIN_MAX {
        return Err(SLE_PAIR_ERR_LENGTH);
    }
    if data.is_empty() {
        return Ok(0);
    }
    if out.len() < data.len() + 4 {
        return Err(SLE_PAIR_ERR_BUFFER);
    }
    if p.state != ENCRYPTED
        && (p.state != WAIT_ACK
            || data != [7, 0, 0]
            || p.pending != 0
            || (p.start_sent != 0 && !retx))
    {
        return Err(fail(p, SLE_PAIR_ERR_STATE));
    }
    if p.cfg.variant & SLE_PAIR_V_COUNT_PLAIN != 0 && p.cipher.counters_seeded == 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if retx {
        let c = &p.cipher;
        if c.tx_valid == 0
            || sn != c.tx_sn
            || data.len() != c.tx_len
            || !equal(data, &c.tx_plain[..data.len()])
        {
            return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
        }
    } else {
        if p.cipher.tx_valid != 0 && p.cipher.tx_sn == sn {
            return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
        }
        if p.cipher.tx_next >= LIMIT {
            return Err(fail(p, SLE_PAIR_ERR_COUNTER));
        }
        let nc = nonce(p, p.cipher.tx_next, true);
        let mut tag = [0; 4];
        let c = &mut p.cipher;
        c.tx_plain[..data.len()].copy_from_slice(data);
        if crypto::ccm_encrypt(
            &c.key,
            &nc,
            &[0],
            &c.tx_plain[..data.len()],
            &mut c.tx_wire[..data.len()],
            &mut tag,
        )
        .is_err()
        {
            return Err(fail(p, SLE_PAIR_ERR_CRYPTO));
        }
        c.tx_wire[data.len()..data.len() + 4].copy_from_slice(&tag);
        c.tx_len = data.len();
        c.tx_sn = sn;
        c.tx_valid = 1;
        c.tx_next += 1;
        if p.state == WAIT_ACK {
            p.start_sent = 1;
        }
    }
    out[..data.len() + 4].copy_from_slice(&p.cipher.tx_wire[..data.len() + 4]);
    Ok(data.len() + 4)
}
fn decrypt(p: &mut Pair, frame: Frame<'_>, control: bool, out: &mut [u8]) -> Result<Received> {
    let Frame {
        data: wire,
        sn,
        duplicate,
        ..
    } = frame;
    if wire.is_empty() {
        return Ok(Received {
            length: 0,
            duplicate: false,
            pairing: false,
        });
    }
    if !(5..=WIRE_MAX).contains(&wire.len()) {
        return Err(fail(p, SLE_PAIR_ERR_LENGTH));
    }
    let len = wire.len() - 4;
    if out.len() < len {
        return Err(SLE_PAIR_ERR_BUFFER);
    }
    let c = &p.cipher;
    if p.cfg.variant & SLE_PAIR_V_COUNT_PLAIN != 0 && c.counters_seeded == 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if (duplicate && (c.rx_valid == 0 || sn != c.rx_sn))
        || (!duplicate && c.rx_valid != 0 && sn == c.rx_sn)
    {
        return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
    }
    if !duplicate && c.rx_next >= LIMIT {
        return Err(fail(p, SLE_PAIR_ERR_COUNTER));
    }
    let nc = nonce(
        p,
        if duplicate {
            c.rx_next.wrapping_sub(1)
        } else {
            c.rx_next
        },
        false,
    );
    let tag: [u8; 4] = wire[len..].try_into().unwrap();
    let mut scratch = Secret([0; PLAIN_MAX]);
    if crypto::ccm_decrypt(&c.key, &nc, &[0], &wire[..len], &tag, &mut scratch.0[..len]).is_err() {
        return Err(fail(p, SLE_PAIR_ERR_MIC));
    }
    if duplicate {
        if i32::from(control) != c.rx_control
            || wire.len() != c.rx_len
            || !equal(wire, &c.rx_wire[..wire.len()])
        {
            return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
        }
        return Ok(Received {
            length: 0,
            duplicate: true,
            pairing: c.rx_is_pair != 0,
        });
    }
    let c = &mut p.cipher;
    c.rx_wire[..wire.len()].copy_from_slice(wire);
    c.rx_len = wire.len();
    c.rx_sn = sn;
    c.rx_valid = 1;
    c.rx_next += 1;
    c.rx_control = i32::from(control);
    c.rx_is_pair = 0;
    wipe(&mut p.plain_rx);
    p.plain_rx_len = 0;
    out[..len].copy_from_slice(&scratch.0[..len]);
    Ok(Received {
        length: len,
        duplicate: false,
        pairing: false,
    })
}
pub fn unprotect(p: &mut Pair, frame: Frame<'_>, out: &mut [u8]) -> Result<Received> {
    if frame.sn > 1 {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    if p.state == FAILED {
        return Err(p.error);
    }
    if p.state != ENCRYPTED || p.external_cipher != 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    decrypt(p, frame, false, out)
}
fn expect(p: &Pair, state: u32, d: &[u8], len: usize) -> Result<()> {
    if d.len() != len {
        Err(SLE_PAIR_ERR_LENGTH)
    } else if p.state != state {
        Err(SLE_PAIR_ERR_STATE)
    } else {
        Ok(())
    }
}
fn dispatch_inner(p: &mut Pair, op: u16, d: &[u8], now: u64) -> Result<()> {
    if matches!(op, 0x1ff | 0x147) {
        if d.len() != 1 {
            return Err(SLE_PAIR_ERR_LENGTH);
        }
        if !(1..=11).contains(&d[0]) {
            return Err(SLE_PAIR_ERR_PARAMETER);
        }
        p.remote_reason = d[0];
        return Err(SLE_PAIR_ERR_REMOTE);
    }
    if p.pending != 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    match op {
        0x133 => {
            if d.len() != 1 {
                return Err(SLE_PAIR_ERR_LENGTH);
            }
            if d[0] & 0xf0 != 0 || (d[0] & 3) > 1 {
                return Err(SLE_PAIR_ERR_PARAMETER);
            }
            if d[0] & 8 != 0 {
                return Err(SLE_PAIR_ERR_UNSUPPORTED);
            }
            start(p, now)
        }
        0x135 => {
            expect(p, WAIT_RESPONSE, d, 10)?;
            negotiate(p, d)?;
            let mut data = [0; 70];
            data[..6].copy_from_slice(&[16, 1, 2, 2, 2, 2]);
            data[6..].copy_from_slice(&p.public_le);
            transition(p, WAIT_PUBLIC, now);
            queue(p, 0x136, &data)
        }
        0x137 => {
            expect(p, WAIT_PUBLIC, d, 64)?;
            if equal(d, &p.public_le) {
                return Err(SLE_PAIR_ERR_PUBLIC_KEY);
            }
            p.peer_le.copy_from_slice(d);
            transition(p, WAIT_ECDH, now);
            Ok(())
        }
        0x138 => {
            if d.len() != 16 {
                return Err(SLE_PAIR_ERR_LENGTH);
            }
            if !matches!(p.state, WAIT_ECDH | WAIT_CONFIRM) || p.have_confirm != 0 {
                return Err(SLE_PAIR_ERR_STATE);
            }
            p.t_confirm.copy_from_slice(d);
            p.have_confirm = 1;
            if p.state == WAIT_ECDH {
                Ok(())
            } else {
                send_ra(p, now)
            }
        }
        0x13a => {
            expect(p, WAIT_RB, d, 16)?;
            p.rb.copy_from_slice(d);
            let check = Secret(derive(p)?);
            transition(p, WAIT_DH, now);
            queue(p, 0x141, &check.0)
        }
        0x142 => {
            expect(p, WAIT_DH, d, 16)?;
            if !equal(d, &p.expected_dh) {
                return Err(SLE_PAIR_ERR_DHKEY);
            }
            let mut data = Secret([0; 13]);
            data.0[..12].copy_from_slice(&p.giv_skd);
            transition(p, WAIT_SECURITY_RESPONSE, now);
            queue(p, 4, &data.0)
        }
        5 => {
            expect(p, WAIT_SECURITY_RESPONSE, d, 12)?;
            session(p, d)?;
            transition(p, WAIT_SECURITY_START, now);
            Ok(())
        }
        6 => {
            expect(p, WAIT_SECURITY_START, d, 0)?;
            p.secure = 1;
            transition(p, WAIT_ACK, now);
            queue(p, 7, &[])
        }
        7 => {
            if !d.is_empty() {
                return Err(SLE_PAIR_ERR_LENGTH);
            }
            if p.state != WAIT_ACK || p.secure == 0 || p.start_sent == 0 {
                return Err(SLE_PAIR_ERR_STATE);
            }
            transition(p, ENCRYPTED, now);
            p.active = 0;
            Ok(())
        }
        _ => Err(SLE_PAIR_ERR_UNSUPPORTED),
    }
}
fn dispatch(p: &mut Pair, op: u16, d: &[u8], now: u64) -> Result<()> {
    dispatch_inner(p, op, d, now).map_err(|e| fail(p, e))
}
fn pair_opcode(op: u16) -> bool {
    matches!(op,4..=9|0x133..=0x149|0x1ff)
}
pub fn authenticated_control(p: &mut Pair, peer: &[u8; 6], plain: &[u8], now: u64) -> Result<bool> {
    tick(p, now)?;
    if p.external_cipher == 0 || p.secure == 0 || !matches!(p.state, WAIT_ACK | ENCRYPTED) {
        return Err(SLE_PAIR_ERR_STATE);
    }
    if !equal(peer, &p.cfg.t_addr) {
        return Err(fail(p, SLE_PAIR_ERR_IDENTITY));
    }
    if !(3..=CTRL_MAX).contains(&plain.len()) || plain.len() != plain[2] as usize + 3 {
        return Err(fail(p, SLE_PAIR_ERR_LENGTH));
    }
    let op = u16::from_le_bytes([plain[0], plain[1]]);
    let pairing = pair_opcode(op);
    if pairing {
        dispatch(p, op, &plain[3..], now)?;
    }
    wipe(&mut p.plain_rx);
    p.plain_rx_len = 0;
    Ok(pairing)
}
pub fn control(
    p: &mut Pair,
    peer: &[u8; 6],
    frame: Frame<'_>,
    now: u64,
    out: &mut [u8],
) -> Result<Received> {
    let Frame {
        data: wire,
        sn,
        duplicate,
        ..
    } = frame;
    if sn > 1 {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    tick(p, now)?;
    if !equal(peer, &p.cfg.t_addr) {
        return Err(fail(p, SLE_PAIR_ERR_IDENTITY));
    }
    if p.state < READY || (p.secure != 0 && !matches!(p.state, WAIT_ACK | ENCRYPTED)) {
        return Err(fail(p, SLE_PAIR_ERR_STATE));
    }
    if duplicate
        && p.secure != 0
        && p.state == WAIT_ACK
        && p.cipher.rx_valid == 0
        && p.plain_rx_len == 3
        && p.plain_rx_is_pair != 0
        && sn == p.plain_rx_sn
        && wire == [6, 0, 0]
        && equal(wire, &p.plain_rx[..3])
    {
        return Ok(Received {
            length: 0,
            pairing: true,
            duplicate: true,
        });
    }
    if p.secure != 0 && p.external_cipher != 0 {
        return Err(SLE_PAIR_ERR_STATE);
    }
    let secure = p.secure != 0;
    let mut decoded = Secret([0; CTRL_MAX]);
    let plain = if secure {
        if !(7..=CTRL_MAX + 4).contains(&wire.len()) {
            return Err(fail(p, SLE_PAIR_ERR_LENGTH));
        }
        if !duplicate && out.len() < wire.len() - 4 {
            return Err(SLE_PAIR_ERR_BUFFER);
        }
        let result = decrypt(
            p,
            Frame {
                kind: 3,
                data: wire,
                sn,
                duplicate,
            },
            true,
            &mut decoded.0,
        )?;
        if result.duplicate {
            return Ok(result);
        }
        &decoded.0[..result.length]
    } else {
        wire
    };
    if !(3..=CTRL_MAX).contains(&plain.len()) || plain.len() != plain[2] as usize + 3 {
        return Err(fail(p, SLE_PAIR_ERR_LENGTH));
    }
    let op = u16::from_le_bytes([plain[0], plain[1]]);
    let pairing = pair_opcode(op);
    if !secure && duplicate {
        if plain.len() != p.plain_rx_len
            || sn != p.plain_rx_sn
            || !equal(plain, &p.plain_rx[..plain.len()])
        {
            return Err(fail(p, SLE_PAIR_ERR_SEQUENCE));
        }
        return Ok(Received {
            length: 0,
            pairing: p.plain_rx_is_pair != 0,
            duplicate: true,
        });
    }
    if out.len() < plain.len() {
        return Err(SLE_PAIR_ERR_BUFFER);
    }
    if pairing {
        dispatch(p, op, &plain[3..], now)?;
    }
    if pairing {
        p.last_ctrl[..plain.len()].copy_from_slice(plain);
        p.last_ctrl_len = plain.len();
        p.last_ctrl_sn = sn;
    }
    if secure {
        p.cipher.rx_is_pair = i32::from(pairing);
    } else {
        p.plain_rx[..plain.len()].copy_from_slice(plain);
        p.plain_rx_len = plain.len();
        p.plain_rx_sn = sn;
        p.plain_rx_is_pair = i32::from(pairing);
    }
    out[..plain.len()].copy_from_slice(plain);
    Ok(Received {
        length: plain.len(),
        pairing,
        duplicate: false,
    })
}
pub fn error_string(error: i32) -> &'static core::ffi::CStr {
    match error {
        0 => c"ok",
        1 => c"verified duplicate",
        -1 => c"invalid API argument",
        -2 => c"illegal pairing state",
        -3 => c"pairing timeout",
        -4 => c"peer identity mismatch",
        -5 => c"invalid PDU length",
        -6 => c"invalid parameter or reserved bits",
        -7 => c"unsupported pairing feature",
        -8 => c"invalid peer public key",
        -9 => c"random source failed",
        -10 => c"Mbed TLS operation failed",
        -11 => c"DHKey verification failed",
        -12 => c"peer rejected pairing",
        -13 => c"outgoing PDU not consumed",
        -14 => c"CCM MIC verification failed",
        -15 => c"CCM counter exhausted",
        -16 => c"ARQ sequence or retry mismatch",
        -17 => c"output buffer too small",
        -18 => c"monotonic clock moved backwards",
        _ => c"unknown pairing error",
    }
}
