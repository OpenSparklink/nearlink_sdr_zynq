// SPDX-License-Identifier: AGPL-3.0-only

//! Linux adapter for single-link T pairing with PL-managed keys.
use crate::crypto::Callback;
use crate::pl_security::{self, SecConfirmation, SecError, SecHandle, SecOperation};
use core::{
    ffi::{c_int, c_void},
    mem::size_of,
    ptr, slice,
};
use os::{
    pairing_rx as Rx, pairing_tx_store as Store, sle_link_rx_out_t as Out, sle_link_rx_t as Wire,
    sle_link_t as Link, sle_link_tx_t as Tx, terminal_runtime as T,
};
use sle_crypto::{crypto, pairing_abi::*, terminal_runtime_abi as os};
use sle_host::pair_target as target;
const CTRL: u8 = 3;
const DATA: u8 = 0;
const MAX: usize = os::PAIRING_TX_MAX as usize;
pub(super) const MIC_BYTES: usize = SLE_PAIR_MIC_BYTES as usize;
const T_READY: u32 = terminal_pair_t_state_TERMINAL_T_READY;
const T_WORK: u32 = terminal_pair_t_state_TERMINAL_T_WAIT_WORK;
const T_ENCRYPTED: u32 = terminal_pair_t_state_TERMINAL_T_ENCRYPTED;

#[derive(Clone, Copy)]
pub(crate) struct PlPairing {
    pub fd: i32,
    pub handle: Option<SecHandle>,
    pub ecdh: Ecdh,
}

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Ecdh {
    Synchronous,
    Deferred,
    Complete,
}

impl PlPairing {
    fn confirm(self, operation: SecOperation, input: &[u8]) -> target::Result<[u8; 16]> {
        match pl_security::sec_confirm(
            self.fd,
            self.handle.ok_or(SLE_PAIR_ERR_STATE)?,
            operation,
            input,
        ) {
            Ok(SecConfirmation::Mac(mac)) => Ok(mac),
            _ => Err(SLE_PAIR_ERR_CRYPTO),
        }
    }
}

impl target::PairingSecurity for PlPairing {
    fn public_key_confirm(
        &self,
        peer: &[u8; 64],
        transcript: &[u8; 144],
    ) -> target::Result<[u8; 16]> {
        if self.ecdh == Ecdh::Deferred {
            return Err(SLE_PAIR_ERR_STATE);
        }
        if self.ecdh == Ecdh::Synchronous {
            pl_security::sec_ecdh(self.fd, self.handle.ok_or(SLE_PAIR_ERR_STATE)?, peer).map_err(
                |err| match err {
                    SecError::Rejected(sle_crypto::pl_abi::SLIO_SEC_BAD_PUBLIC_KEY) => {
                        SLE_PAIR_ERR_PUBLIC_KEY
                    }
                    _ => SLE_PAIR_ERR_CRYPTO,
                },
            )?;
        }
        self.confirm(SecOperation::NonceConfirm, transcript)
    }

    fn derive_ltk(&self, context: &[u8; 44]) -> target::Result<()> {
        pl_security::sec_derive_ltk(self.fd, self.handle.ok_or(SLE_PAIR_ERR_STATE)?, context)
            .map_err(|_| SLE_PAIR_ERR_CRYPTO)
    }

    fn auth_confirm(&self, transcript: &[u8; 53]) -> target::Result<[u8; 16]> {
        self.confirm(SecOperation::AuthCheck, transcript)
    }

    fn auth_check(&self, transcript: &[u8; 53], expected: &[u8; 16]) -> target::Result<()> {
        pl_security::sec_check(
            self.fd,
            self.handle.ok_or(SLE_PAIR_ERR_STATE)?,
            SecOperation::AuthCheck,
            transcript,
            expected,
        )
        .map_err(|_| SLE_PAIR_ERR_DHKEY)
    }
}

fn code(result: Result<(), i32>) -> i32 {
    result.map_or_else(|e| e, |()| 0)
}

unsafe fn pairing_wipe(p: *mut c_void, n: usize) {
    if n != 0 {
        unsafe {
            crypto::wipe(slice::from_raw_parts_mut(p.cast::<u8>(), n));
        }
    }
}
unsafe fn zero<V>(p: *mut V) {
    unsafe {
        ptr::write_bytes(p, 0, 1);
    }
}
unsafe extern "C" fn os_random(ctx: *mut c_void, mut out: *mut u8, mut n: usize) -> c_int {
    unsafe {
        let fd = *ctx.cast::<i32>();
        while n != 0 {
            let mut got = os::getrandom(out.cast(), n, 0);
            if got < 0 && *os::__errno_location() == os::ENOSYS as i32 {
                got = os::read(fd, out.cast(), n);
            }
            if got < 0 && *os::__errno_location() == os::EINTR as i32 {
                continue;
            }
            if got <= 0 {
                return -1;
            }
            out = out.add(got as usize);
            n -= got as usize;
        }
    }
    0
}
unsafe fn pairing_queue(s: *mut Store, l: *mut Link, kind: u8, p: *const u8, n: usize) -> i32 {
    if p.is_null() || n == 0 || n > MAX {
        return -1;
    }
    unsafe {
        for i in 0..os::PAIRING_TX_SLOTS as usize {
            let data = ptr::addr_of_mut!((*s).data[i]).cast::<u8>();
            if (*s).used[i] != 0 {
                if os::sle_link_buffer_referenced(l, data) != 0 {
                    continue;
                }
                pairing_wipe(data.cast(), MAX);
                (*s).used[i] = 0;
            }
            ptr::copy(p, data, n);
            if os::sle_link_push(l, kind, data, n as u16) != 0 {
                pairing_wipe(data.cast(), MAX);
                return -1;
            }
            (*s).used[i] = 1;
            return 0;
        }
    }
    -2
}
unsafe fn tfail(r: *mut T, e: i32) -> i32 {
    unsafe {
        if e < 0 && (*r).error == 0 {
            (*r).error = e;
        }
    }
    e
}
unsafe fn crypto_window_t(r: *const T, l: *mut Link) {
    unsafe {
        (*l).proc_.crypto_window = u8::from(
            (*r).pair.state >= terminal_pair_t_state_TERMINAL_T_WAIT_START
                && (*r).pair.state < T_ENCRYPTED,
        );
    }
}
pub(crate) unsafe fn terminal_account_tx_ack(r: *mut T) {
    unsafe {
        if (*r).tx_cached != 0
            && (*r).tx_submitted != 0
            && (*r).tx_secure != 0
            && (*r).tx_business != 0
        {
            (*r).protected_tx_acked += 1;
        }
        (*r).tx_cached = 0;
        (*r).tx_secure = 0;
        (*r).tx_business = 0;
        (*r).tx_submitted = 0;
    }
}

unsafe fn account_t(r: *mut T, v: *const Rx, out: *mut Out) {
    unsafe {
        if (*out).acked != 0 {
            terminal_account_tx_ack(r);
        }
        if (*v).pair_control != 0 {
            (*out).deliver = 0;
            (*out).data = ptr::null();
            (*out).len = 0;
        }
        if (*out).deliver != 0
            && (*out).len != 0
            && (*out).ptype != CTRL
            && (*v).protected_frame != 0
        {
            (*r).protected_rx += 1;
        }
    }
}
pub(crate) unsafe fn terminal_runtime_init_pl(fd: i32, r: *mut T, t: *const u8) -> i32 {
    if r.is_null() || t.is_null() {
        return SLE_PAIR_ERR_ARGUMENT;
    }
    use sle_crypto::pl_abi as pl;
    let required = pl::SLIO_SEC_CAP_SYMMETRIC | pl::SLIO_SEC_CAP_P256;
    match pl_security::sec_caps(fd) {
        Ok(caps) if caps.capabilities & required == required => {}
        Ok(_) => return -(pl::EOPNOTSUPP as i32),
        Err(SecError::Io(rc)) => return rc,
        Err(SecError::Rejected(_)) => return -(pl::EPROTO as i32),
    }
    unsafe {
        let address = t.cast::<[u8; 6]>().read();
        zero(r);
        (*r).initialized = 1;
        (*r).rng_fd = os::open(
            c"/dev/urandom".as_ptr(),
            (os::O_RDONLY | os::O_CLOEXEC) as i32,
        );
        let mut cfg = sle_pair_config_t {
            t_addr: address,
            g_addr: address,
            rng: Some(os_random),
            rng_ctx: ptr::addr_of_mut!((*r).rng_fd).cast(),
            variant: SLE_PAIR_V_COUNT_PLAIN,
            ..sle_pair_config_t::default()
        };
        cfg.g_addr[0] ^= 2;
        let mut e = if (*r).rng_fd < 0 { SLE_PAIR_ERR_RNG } else { 0 };
        if e == 0 {
            e = code(target::init(&mut (*r).pair, cfg));
        }
        if e == 0 {
            let mut rng = Callback::per_call(os_random, ptr::addr_of_mut!((*r).rng_fd).cast());
            e = code(target::prepare_external(&mut (*r).pair, &mut rng));
        }
        (*r).error = e;
        e
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_runtime_destroy(r: *mut T) -> i32 {
    if r.is_null() {
        return 0;
    }
    unsafe {
        crypto::clear_target(&mut (*r).pair);
        if (*r).initialized != 0 && (*r).rng_fd >= 0 {
            os::close((*r).rng_fd);
        }
        pairing_wipe(r.cast(), size_of::<T>());
        (*r).rng_fd = -1;
    }
    0
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_runtime_bind(r: *mut T, g: *const u8, sync: u32) -> i32 {
    if r.is_null() || g.is_null() {
        return SLE_PAIR_ERR_ARGUMENT;
    }
    unsafe {
        if (*r).error != 0 {
            return (*r).error;
        }
        let peer = g.cast::<[u8; 6]>().read();
        let p = &mut (*r).pair;
        if (*r).initialized == 0
            || (*r).bound != 0
            || p.state != T_READY
            || p.rx_valid != 0
            || p.tx_valid != 0
            || p.count != 0
            || p.rx_next != 0
            || p.tx_next != 0
            || crypto::equal(&peer, &p.cfg.t_addr)
        {
            return SLE_PAIR_ERR_STATE;
        }
        p.cfg.g_addr = peer;
        p.cfg.sync_low32 = sync;
        (*r).peer = peer;
        (*r).bound = 1;
        0
    }
}

unsafe fn terminal_tick(r: *mut T, now: u64) -> i32 {
    unsafe {
        if (*r).error != 0 {
            return (*r).error;
        }
        let result = target::tick(&mut (*r).pair, now);
        tfail(r, code(result))
    }
}

pub(crate) unsafe fn terminal_runtime_poll_pl(r: *mut T, now: u64, security: PlPairing) -> i32 {
    unsafe {
        let e = terminal_tick(r, now);
        if e != 0 {
            return e;
        }
        if (*r).pair.state == T_WORK && security.ecdh != Ecdh::Deferred {
            let result = target::finish_external_work(&mut (*r).pair, &security);
            return tfail(r, code(result));
        }
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_runtime_queue(r: *mut T, s: *mut Store, l: *mut Link) -> i32 {
    unsafe {
        crypto_window_t(r, l);
        if (*r).error != 0 {
            return (*r).error;
        }
        if (*r).bound == 0 {
            return SLE_PAIR_ERR_STATE;
        }
        let mut pdu = sle_pair_pdu_t::default();
        let mut e = 0;
        if target::pop(&mut (*r).pair, &mut pdu)
            && (pdu.len + usize::from(pdu.encrypted != 0) * MIC_BYTES > MAX
                || pairing_queue(s, l, CTRL, pdu.data.as_ptr(), pdu.len) != 0)
        {
            e = SLE_PAIR_ERR_QUEUE;
        }
        crypto::clear_pdu(&mut pdu);
        tfail(r, e)
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_runtime_tx(r: *mut T, tx: *mut Tx) -> i32 {
    unsafe {
        if (*r).error != 0 {
            return (*r).error;
        }
        if (*r).bound == 0 {
            return SLE_PAIR_ERR_STATE;
        }
        if (*tx).empty != 0 && (*tx).len == 0 {
            return 0;
        }
        if (*r).pair.tx_secure != 0 && (*r).pair.external_cipher == 0 {
            return tfail(r, SLE_PAIR_ERR_STATE);
        }
        let limit =
            if (*r).pair.tx_secure != 0 && (*tx).ptype == DATA && (*r).pair.state == T_ENCRYPTED {
                sle_crypto::pl_abi::SLIO_FT2_TX_MAX_WIRE as usize
            } else {
                MAX
            };
        if usize::from((*tx).len) + usize::from((*r).pair.tx_secure != 0) * MIC_BYTES > limit {
            return tfail(r, SLE_PAIR_ERR_BUFFER);
        }
        let mut n = 0;
        let e = crate::pair_target::terminal_pair_t_tx(
            ptr::addr_of_mut!((*r).pair),
            &*tx,
            (*r).tx_cached,
            ptr::addr_of_mut!((*r).wire).cast(),
            limit,
            &mut n,
        );
        if e != 0 {
            return tfail(r, e);
        }
        (*r).tx_secure = (*r).pair.tx_cached_secure;
        (*r).tx_business = i32::from((*r).pair.state == T_ENCRYPTED && (*tx).ptype != CTRL);
        (*r).tx_cached = 1;
        (*tx).data = ptr::addr_of!((*r).wire).cast();
        (*tx).len = n as u16;
        (*tx).mic_bytes = if (*r).pair.external_cipher != 0 && (*r).tx_secure != 0 {
            MIC_BYTES as u8
        } else {
            0
        };
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_runtime_submitted(r: *mut T, tx: *const Tx) -> i32 {
    unsafe {
        if (*r).error != 0 {
            return (*r).error;
        }
        if (*tx).empty != 0 && (*tx).len == 0 {
            return 0;
        }
        if (*r).tx_cached == 0 {
            return tfail(r, SLE_PAIR_ERR_STATE);
        }
        let result = target::submitted(&mut (*r).pair, (*tx).sn);
        if result.is_ok() {
            (*r).tx_submitted = 1;
        }
        tfail(r, code(result))
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_runtime_encrypted(r: *const T) -> i32 {
    unsafe { i32::from((*r).error == 0 && (*r).bound != 0 && (*r).pair.state == T_ENCRYPTED) }
}
pub(crate) unsafe fn terminal_runtime_rx_pl_pair(
    r: *mut T,
    l: *mut Link,
    wire: *const Wire,
    out: *mut Out,
    v: *mut Rx,
    now: u64,
    security: PlPairing,
) -> i32 {
    unsafe {
        zero(v);
        zero(out);
        if (*r).error != 0 {
            return (*r).error;
        }
        if (*r).bound == 0 {
            return SLE_PAIR_ERR_STATE;
        }
        let mut rx = wire.read();
        if os::sle_link_ready_for_rx(l) == 0 {
            return 1;
        }
        if matches!(
            rx.kind,
            os::sle_rx_kind_t_SLE_RX_NONE | os::sle_rx_kind_t_SLE_RX_HDRFAIL
        ) {
            os::sle_link_on_rx(l, &rx, out);
            return 1;
        }
        if !matches!(
            rx.kind,
            os::sle_rx_kind_t_SLE_RX_OK | os::sle_rx_kind_t_SLE_RX_BODYFAIL
        ) || rx.lmac_valid == 0
            || os::sle_link_rx_header_allowed(l) == 0
        {
            return 1;
        }
        if rx.kind == os::sle_rx_kind_t_SLE_RX_BODYFAIL {
            rx.data = ptr::null();
            rx.len = 0;
        } else {
            if rx.len as usize > SLE_PAIR_WIRE_MAX as usize
                || (rx.len != 0 && rx.data.is_null())
                || (rx.empty != 0 && rx.len != 0)
            {
                return tfail(r, SLE_PAIR_ERR_LENGTH);
            }
            let e = terminal_tick(r, now);
            if e != 0 {
                return e;
            }
            (*v).duplicate = i32::from(rx.empty == 0 && rx.lmac_bits & 8 != 0);
        }
        if rx.kind == os::sle_rx_kind_t_SLE_RX_OK && rx.lmac_valid == 0 {
            return tfail(r, SLE_PAIR_ERR_STATE);
        }
        let canonical_duplicate = (*v).duplicate != 0 && rx.len == 0;
        if !canonical_duplicate {
            if (*r).pair.rx_secure != 0 && rx.empty == 0 {
                return tfail(r, SLE_PAIR_ERR_STATE);
            }
            if rx.empty == 0 && rx.kind == os::sle_rx_kind_t_SLE_RX_OK {
                let secure = (*r).pair.rx_secure;
                let mut n = 0;
                let e = {
                    let data = if rx.len == 0 {
                        &[]
                    } else {
                        slice::from_raw_parts(rx.data, rx.len as usize)
                    };
                    // The public-key indication queues our own public key immediately.
                    if security.handle.is_none()
                        && rx.ptype == CTRL
                        && data.starts_with(&0x0136_u16.to_le_bytes())
                    {
                        return tfail(r, SLE_PAIR_ERR_STATE);
                    }
                    let result = target::receive_with_security(
                        &mut (*r).pair,
                        &(*r).peer,
                        target::Frame {
                            kind: rx.ptype,
                            data,
                            sn: rx.sn,
                            duplicate: (*v).duplicate != 0,
                        },
                        now,
                        &mut (*v).plain,
                        Some(&security),
                    );
                    match result {
                        Ok(received) => {
                            n = received.length;
                            (*v).pair_control = i32::from(received.pairing);
                            i32::from(received.duplicate)
                        }
                        Err(e) => e,
                    }
                };
                if e < 0 {
                    if e == SLE_PAIR_ERR_MIC {
                        (*v).mic = -1;
                        (*r).mic_failed += 1;
                    }
                    crypto::wipe(&mut (*v).plain);
                    return tfail(r, e);
                }
                (*v).protected_frame = if (*v).duplicate != 0 {
                    (*r).pair.rx_cached_secure
                } else {
                    secure
                };
                if (*v).protected_frame != 0 {
                    (*v).mic = 1;
                    (*r).mic_ok += 1;
                }
                if rx.ptype == CTRL && n >= 3 {
                    (*v).opcode = u16::from_le_bytes([(*v).plain[0], (*v).plain[1]]);
                }
                rx.data = ptr::addr_of!((*v).plain).cast();
                rx.len = n as u16;
                if (*v).pair_control != 0 {
                    rx.ptype = DATA;
                    rx.len = 0;
                }
            }
        }
        crypto_window_t(r, l);
        os::sle_link_on_rx(l, &rx, out);
        account_t(r, v, out);
        0
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_runtime_pl_rx(
    r: *mut T,
    l: *mut Link,
    plain: *const Wire,
    mic_pass: i32,
    tx_counter: u64,
    rx_counter: u64,
    out: *mut Out,
    v: *mut Rx,
    now: u64,
) -> i32 {
    unsafe {
        zero(v);
        zero(out);
        let e = terminal_tick(r, now);
        if e != 0 {
            return e;
        }
        if (*r).pair.external_cipher == 0
            || (*plain).lmac_valid == 0
            || (*plain).kind != os::sle_rx_kind_t_SLE_RX_OK
        {
            return tfail(r, SLE_PAIR_ERR_STATE);
        }
        let mut rx = plain.read();
        (*v).duplicate = i32::from(rx.lmac_bits & 8 != 0);
        if rx.empty == 0 {
            if mic_pass == 0 {
                (*r).mic_failed += 1;
                return tfail(r, SLE_PAIR_ERR_MIC);
            }
            (*v).mic = 1;
            (*v).protected_frame = 1;
            (*r).mic_ok += 1;
            if (*v).duplicate == 0 {
                if rx.data.is_null() || rx.len == 0 {
                    return tfail(r, SLE_PAIR_ERR_LENGTH);
                }
                if rx.ptype == CTRL {
                    let e = crate::pair_target::terminal_pair_t_authenticated_control(
                        ptr::addr_of_mut!((*r).pair),
                        ptr::addr_of!((*r).peer).cast(),
                        rx.data,
                        rx.len as usize,
                        now,
                        ptr::addr_of_mut!((*v).pair_control),
                    );
                    if e != 0 {
                        return tfail(r, e);
                    }
                    (*v).opcode = u16::from_le_bytes([*rx.data, *rx.data.add(1)]);
                } else if terminal_runtime_encrypted(r) == 0 {
                    return tfail(r, SLE_PAIR_ERR_STATE);
                }
            }
        }
        if let Err(e) = target::observe_counters(&mut (*r).pair, tx_counter, rx_counter) {
            return tfail(r, e);
        }
        if (*v).pair_control != 0 {
            rx.ptype = DATA;
            rx.len = 0;
        }
        (*l).proc_.crypto_window = u8::from(terminal_runtime_encrypted(r) == 0);
        os::sle_link_on_rx(l, &rx, out);
        account_t(r, v, out);
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unavailable_sec_fd_never_starts_pairing() {
        let mut runtime = T::default();
        let status = unsafe { terminal_runtime_init_pl(-1, &mut runtime, [0u8; 6].as_ptr()) };
        assert_eq!(status, -(sle_crypto::pl_abi::EBADF as i32));
        assert_eq!(runtime.initialized, 0);
    }
}
