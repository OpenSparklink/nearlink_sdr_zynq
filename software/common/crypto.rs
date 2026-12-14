// SPDX-License-Identifier: AGPL-3.0-only

use crate::ffi;
use core::{
    ffi::{c_int, c_void},
    mem::MaybeUninit,
    ptr, slice,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    Crypto,
    Random,
}
pub type Result<T> = core::result::Result<T, Error>;

/// Entropy source supplied by the connection owner. A failure poisons the
/// current operation even if a library callback retries the request.
pub trait Random {
    fn fill(&mut self, out: &mut [u8]) -> Result<()>;
}

pub fn wipe(bytes: &mut [u8]) {
    unsafe {
        ffi::mbedtls_platform_zeroize(bytes.as_mut_ptr().cast(), bytes.len());
    }
}
pub struct Secret<const N: usize>(pub [u8; N]);
impl<const N: usize> Drop for Secret<N> {
    fn drop(&mut self) {
        wipe(&mut self.0);
    }
}

macro_rules! context {
    ($name:ident, $raw:ty, $init:path, $free:path) => {
        struct $name($raw);
        impl $name {
            fn new() -> Self {
                let mut raw = MaybeUninit::<$raw>::uninit();
                unsafe {
                    $init(raw.as_mut_ptr());
                    Self(raw.assume_init())
                }
            }
        }
        impl Drop for $name {
            fn drop(&mut self) {
                unsafe {
                    $free(&mut self.0);
                }
            }
        }
    };
}
context!(
    Aes,
    ffi::mbedtls_aes_context,
    ffi::mbedtls_aes_init,
    ffi::mbedtls_aes_free
);
context!(
    Ccm,
    ffi::mbedtls_ccm_context,
    ffi::mbedtls_ccm_init,
    ffi::mbedtls_ccm_free
);
context!(
    Group,
    ffi::mbedtls_ecp_group,
    ffi::mbedtls_ecp_group_init,
    ffi::mbedtls_ecp_group_free
);
context!(
    Point,
    ffi::mbedtls_ecp_point,
    ffi::mbedtls_ecp_point_init,
    ffi::mbedtls_ecp_point_free
);
context!(
    Integer,
    ffi::mbedtls_mpi,
    ffi::mbedtls_mpi_init,
    ffi::mbedtls_mpi_free
);
fn check(result: c_int) -> Result<()> {
    if result == 0 {
        Ok(())
    } else {
        Err(Error::Crypto)
    }
}

pub fn aes_block(key: &[u8; 16], input: &[u8; 16]) -> Result<[u8; 16]> {
    let mut aes = Aes::new();
    let mut out = [0; 16];
    unsafe {
        check(ffi::mbedtls_aes_setkey_enc(&mut aes.0, key.as_ptr(), 128))?;
        check(ffi::mbedtls_aes_crypt_ecb(
            &mut aes.0,
            ffi::MBEDTLS_AES_ENCRYPT as i32,
            input.as_ptr(),
            out.as_mut_ptr(),
        ))?;
    }
    Ok(out)
}

pub fn cmac(key: &[u8; 16], input: &[u8]) -> Result<[u8; 16]> {
    let mut out = [0; 16];
    unsafe {
        cmac_raw(key.as_ptr(), input.as_ptr(), input.len(), out.as_mut_ptr())?;
    }
    Ok(out)
}
/// # Safety
/// Key/tag have 16 bytes; input names len readable bytes (may be null for zero).
pub unsafe fn cmac_raw(key: *const u8, input: *const u8, len: usize, tag: *mut u8) -> Result<()> {
    let info = unsafe {
        ffi::mbedtls_cipher_info_from_type(ffi::mbedtls_cipher_type_t_MBEDTLS_CIPHER_AES_128_ECB)
    };
    if info.is_null() {
        return Err(Error::Crypto);
    }
    check(unsafe { ffi::mbedtls_cipher_cmac(info, key, 128, input, len, tag) })
}

/// Raw CCM boundary retains Mbed TLS's in-place buffer support for C callers.
/// # Safety
/// All buffers have their indicated lengths; key has 16 bytes, tag tag_len.
/// Aliasing must satisfy Mbed TLS's encrypt/auth_decrypt contract.
#[allow(clippy::too_many_arguments)]
pub unsafe fn ccm_raw(
    key: *const u8,
    nonce: *const u8,
    nonce_len: usize,
    aad: *const u8,
    aad_len: usize,
    input: *const u8,
    len: usize,
    out: *mut u8,
    tag: *mut u8,
    tag_len: usize,
    decrypt: bool,
) -> Result<()> {
    let mut ccm = Ccm::new();
    unsafe {
        check(ffi::mbedtls_ccm_setkey(
            &mut ccm.0,
            ffi::mbedtls_cipher_id_t_MBEDTLS_CIPHER_ID_AES,
            key,
            128,
        ))?;
        check(if decrypt {
            ffi::mbedtls_ccm_auth_decrypt(
                &mut ccm.0, len, nonce, nonce_len, aad, aad_len, input, out, tag, tag_len,
            )
        } else {
            ffi::mbedtls_ccm_encrypt_and_tag(
                &mut ccm.0, len, nonce, nonce_len, aad, aad_len, input, out, tag, tag_len,
            )
        })
    }
}

pub fn ccm_encrypt(
    key: &[u8; 16],
    nonce: &[u8; 13],
    aad: &[u8],
    input: &[u8],
    out: &mut [u8],
    tag: &mut [u8; 4],
) -> Result<()> {
    if out.len() != input.len() {
        return Err(Error::Crypto);
    }
    unsafe {
        ccm_raw(
            key.as_ptr(),
            nonce.as_ptr(),
            13,
            aad.as_ptr(),
            aad.len(),
            input.as_ptr(),
            input.len(),
            out.as_mut_ptr(),
            tag.as_mut_ptr(),
            4,
            false,
        )
    }
}
pub fn ccm_decrypt(
    key: &[u8; 16],
    nonce: &[u8; 13],
    aad: &[u8],
    input: &[u8],
    tag: &[u8; 4],
    out: &mut [u8],
) -> Result<()> {
    if out.len() != input.len() {
        return Err(Error::Crypto);
    }
    // auth_decrypt only reads the tag; the shared raw dispatch uses a mutable
    // pointer because encrypt writes it, without forming a mutable reference.
    unsafe {
        ccm_raw(
            key.as_ptr(),
            nonce.as_ptr(),
            13,
            aad.as_ptr(),
            aad.len(),
            input.as_ptr(),
            input.len(),
            out.as_mut_ptr(),
            tag.as_ptr().cast_mut(),
            4,
            true,
        )
    }
}

impl Group {
    fn p256() -> Result<Self> {
        let mut group = Self::new();
        check(unsafe {
            ffi::mbedtls_ecp_group_load(
                &mut group.0,
                ffi::mbedtls_ecp_group_id_MBEDTLS_ECP_DP_SECP256R1,
            )
        })?;
        Ok(group)
    }
}
impl Integer {
    fn private(group: &Group, scalar: &[u8; 32]) -> Result<Self> {
        let mut d = Self::new();
        check(unsafe { ffi::mbedtls_mpi_read_binary(&mut d.0, scalar.as_ptr(), 32) })?;
        check(unsafe { ffi::mbedtls_ecp_check_privkey(&group.0, &d.0) })?;
        Ok(d)
    }
    fn bytes(&self) -> Result<[u8; 32]> {
        let mut bytes = [0; 32];
        check(unsafe { ffi::mbedtls_mpi_write_binary(&self.0, bytes.as_mut_ptr(), 32) })?;
        Ok(bytes)
    }
}
impl Point {
    fn load(group: &Group, xy: &[u8; 64]) -> Result<Self> {
        let mut q = Self::new();
        let mut sec = [0; 65];
        sec[0] = 4;
        sec[1..].copy_from_slice(xy);
        check(unsafe {
            ffi::mbedtls_ecp_point_read_binary(&group.0, &mut q.0, sec.as_ptr(), sec.len())
        })?;
        check(unsafe { ffi::mbedtls_ecp_check_pubkey(&group.0, &q.0) })?;
        Ok(q)
    }
    fn bytes(&self, group: &Group) -> Result<[u8; 64]> {
        let mut sec = [0; 65];
        let mut len = 0;
        check(unsafe {
            ffi::mbedtls_ecp_point_write_binary(
                &group.0,
                &self.0,
                ffi::MBEDTLS_ECP_PF_UNCOMPRESSED as i32,
                &mut len,
                sec.as_mut_ptr(),
                sec.len(),
            )
        })?;
        if len != 65 {
            return Err(Error::Crypto);
        }
        Ok(sec[1..].try_into().unwrap())
    }
}

struct Entropy<'a> {
    source: &'a mut dyn Random,
    failed: bool,
}
unsafe extern "C" fn random(ctx: *mut c_void, out: *mut u8, len: usize) -> c_int {
    let r = unsafe { &mut *ctx.cast::<Entropy<'_>>() };
    let out = unsafe { slice::from_raw_parts_mut(out, len) };
    if r.failed || r.source.fill(out).is_err() {
        r.failed = true;
        wipe(out);
        -1
    } else {
        0
    }
}
impl Entropy<'_> {
    fn ptr(&mut self) -> *mut c_void {
        ptr::from_mut(self).cast()
    }
    fn check(&self, rc: c_int) -> Result<()> {
        if self.failed {
            Err(Error::Random)
        } else {
            check(rc)
        }
    }
}

pub fn keygen(rng: &mut dyn Random) -> Result<(Secret<32>, [u8; 64])> {
    let mut group = Group::p256()?;
    let mut d = Integer::new();
    let mut q = Point::new();
    let mut entropy = Entropy {
        source: rng,
        failed: false,
    };
    let rc = unsafe {
        ffi::mbedtls_ecp_gen_keypair(
            &mut group.0,
            &mut d.0,
            &mut q.0,
            Some(random),
            entropy.ptr(),
        )
    };
    entropy.check(rc)?;
    Ok((Secret(d.bytes()?), q.bytes(&group)?))
}
pub fn public_key(scalar: &[u8; 32], rng: &mut dyn Random) -> Result<[u8; 64]> {
    let mut group = Group::p256()?;
    let d = Integer::private(&group, scalar)?;
    let mut q = Point::new();
    let mut entropy = Entropy {
        source: rng,
        failed: false,
    };
    let base = ptr::addr_of!(group.0.G);
    let rc = unsafe {
        ffi::mbedtls_ecp_mul(
            &mut group.0,
            &mut q.0,
            &d.0,
            base,
            Some(random),
            entropy.ptr(),
        )
    };
    entropy.check(rc)?;
    q.bytes(&group)
}
pub fn valid_point(xy: &[u8; 64]) -> bool {
    Group::p256().and_then(|g| Point::load(&g, xy)).is_ok()
}
pub fn ecdh(scalar: &[u8; 32], xy: &[u8; 64], rng: &mut dyn Random) -> Result<Secret<32>> {
    let mut group = Group::p256()?;
    let d = Integer::private(&group, scalar)?;
    let q = Point::load(&group, xy)?;
    let mut shared = Integer::new();
    let mut entropy = Entropy {
        source: rng,
        failed: false,
    };
    let rc = unsafe {
        ffi::mbedtls_ecdh_compute_shared(
            &mut group.0,
            &mut shared.0,
            &q.0,
            &d.0,
            Some(random),
            entropy.ptr(),
        )
    };
    entropy.check(rc)?;
    Ok(Secret(shared.bytes()?))
}
pub fn selftest(verbose: i32) -> i32 {
    unsafe {
        i32::from(ffi::mbedtls_aes_self_test(verbose) != 0)
            + i32::from(ffi::mbedtls_cmac_self_test(verbose) != 0)
            + i32::from(ffi::mbedtls_ccm_self_test(verbose) != 0)
            + i32::from(ffi::mbedtls_ecp_self_test(verbose) != 0)
    }
}

/// Constant-time equality for equal-length byte strings.
pub fn equal(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len()
        && unsafe { ffi::mbedtls_ct_memcmp(a.as_ptr().cast(), b.as_ptr().cast(), a.len()) == 0 }
}
macro_rules! clear_abi {
    ($name:ident, $ty:ty) => {
        pub fn $name(value: &mut $ty) {
            // These C-layout types contain only scalars, byte arrays and
            // nullable pointers; all-zero is a valid cleared representation.
            unsafe {
                ffi::mbedtls_platform_zeroize(
                    ptr::from_mut(value).cast(),
                    core::mem::size_of::<$ty>(),
                );
            }
        }
    };
}
clear_abi!(clear_target, crate::pairing_abi::terminal_pair_t);
clear_abi!(clear_pair, crate::pairing_abi::sle_pair_t);
clear_abi!(clear_work, crate::pairing_abi::sle_pair_work_t);
clear_abi!(clear_result, crate::pairing_abi::sle_pair_work_result_t);
clear_abi!(clear_material, crate::pairing_abi::sle_pair_material_t);
clear_abi!(clear_pdu, crate::pairing_abi::sle_pair_pdu_t);

clear_abi!(clear_cipher, crate::pairing_abi::sle_pair_cipher_t);
