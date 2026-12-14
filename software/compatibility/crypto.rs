// SPDX-License-Identifier: AGPL-3.0-only

//! Legacy sle_crypto.h ABI. Buffers must satisfy their declared lengths.
//! The process-wide test/default RNG must be configured while crypto calls
//! are quiescent. Connection-owned Rust APIs use an explicit Random instead.
use core::{
    ffi::{c_char, c_int, c_void},
    ptr,
};
use sle_crypto::crypto::{self, Error, Random, Secret};

type Rng = unsafe extern "C" fn(*mut c_void, *mut u8, usize) -> c_int;
static mut RNG: Option<Rng> = None;
static mut RNG_CONTEXT: *mut c_void = ptr::null_mut();
unsafe extern "C" {
    fn fopen(name: *const c_char, mode: *const c_char) -> *mut c_void;
    fn fread(out: *mut c_void, size: usize, n: usize, stream: *mut c_void) -> usize;
    fn fclose(stream: *mut c_void) -> c_int;
}
pub(crate) struct Callback {
    function: Option<Rng>,
    context: *mut c_void,
}
impl Callback {
    // The caller guarantees the function/context remain valid for this call.
    pub(crate) unsafe fn per_call(function: Rng, context: *mut c_void) -> Self {
        Self {
            function: Some(function),
            context,
        }
    }

    unsafe fn configured() -> Self {
        unsafe {
            Self {
                function: ptr::addr_of!(RNG).read(),
                context: ptr::addr_of!(RNG_CONTEXT).read(),
            }
        }
    }
}
impl Random for Callback {
    fn fill(&mut self, out: &mut [u8]) -> crypto::Result<()> {
        if let Some(f) = self.function {
            if unsafe { f(self.context, out.as_mut_ptr(), out.len()) } == 0 {
                Ok(())
            } else {
                Err(Error::Random)
            }
        } else {
            let stream = unsafe { fopen(c"/dev/urandom".as_ptr(), c"rb".as_ptr()) };
            if stream.is_null() {
                return Err(Error::Random);
            }
            let n = unsafe { fread(out.as_mut_ptr().cast(), 1, out.len(), stream) };
            unsafe {
                fclose(stream);
            }
            if n == out.len() {
                Ok(())
            } else {
                Err(Error::Random)
            }
        }
    }
}
fn status(result: crypto::Result<()>) -> i32 {
    if result.is_ok() { 0 } else { -1 }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_crypto_set_rng(rng: Option<Rng>, context: *mut c_void) {
    unsafe {
        ptr::addr_of_mut!(RNG).write(rng);
        ptr::addr_of_mut!(RNG_CONTEXT).write(if rng.is_some() {
            context
        } else {
            ptr::null_mut()
        });
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_aes128_encrypt_block(
    key: *const u8,
    input: *const u8,
    out: *mut u8,
) -> i32 {
    let key = Secret(unsafe { key.cast::<[u8; 16]>().read() });
    let input = Secret(unsafe { input.cast::<[u8; 16]>().read() });
    match crypto::aes_block(&key.0, &input.0) {
        Ok(result) => {
            unsafe {
                out.cast::<[u8; 16]>().write(result);
            }
            0
        }
        Err(_) => -1,
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_aes_cmac(
    key: *const u8,
    msg: *const u8,
    len: usize,
    tag: *mut u8,
) -> i32 {
    status(unsafe { crypto::cmac_raw(key, msg, len, tag) })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_aes_ccm_encrypt(
    key: *const u8,
    nonce: *const u8,
    nonce_len: usize,
    aad: *const u8,
    aad_len: usize,
    pt: *const u8,
    len: usize,
    ct: *mut u8,
    tag: *mut u8,
    tag_len: usize,
) -> i32 {
    status(unsafe {
        crypto::ccm_raw(
            key, nonce, nonce_len, aad, aad_len, pt, len, ct, tag, tag_len, false,
        )
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_aes_ccm_decrypt(
    key: *const u8,
    nonce: *const u8,
    nonce_len: usize,
    aad: *const u8,
    aad_len: usize,
    ct: *const u8,
    len: usize,
    tag: *const u8,
    tag_len: usize,
    pt: *mut u8,
) -> i32 {
    status(unsafe {
        crypto::ccm_raw(
            key,
            nonce,
            nonce_len,
            aad,
            aad_len,
            ct,
            len,
            pt,
            tag.cast_mut(),
            tag_len,
            true,
        )
    })
}
unsafe fn point(x: *const u8, y: *const u8) -> [u8; 64] {
    let mut xy = [0; 64];
    unsafe {
        ptr::copy_nonoverlapping(x, xy.as_mut_ptr(), 32);
        ptr::copy_nonoverlapping(y, xy.as_mut_ptr().add(32), 32);
    }
    xy
}
unsafe fn store_point(xy: &[u8; 64], x: *mut u8, y: *mut u8) {
    unsafe {
        ptr::copy_nonoverlapping(xy.as_ptr(), x, 32);
        ptr::copy_nonoverlapping(xy.as_ptr().add(32), y, 32);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_p256_keygen(private: *mut u8, x: *mut u8, y: *mut u8) -> i32 {
    match crypto::keygen(&mut unsafe { Callback::configured() }) {
        Ok((scalar, xy)) => {
            unsafe {
                ptr::copy_nonoverlapping(scalar.0.as_ptr(), private, 32);
                store_point(&xy, x, y);
            }
            0
        }
        Err(_) => -1,
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_p256_public_key(private: *const u8, x: *mut u8, y: *mut u8) -> i32 {
    let scalar = Secret(unsafe { private.cast::<[u8; 32]>().read() });
    match crypto::public_key(&scalar.0, &mut unsafe { Callback::configured() }) {
        Ok(xy) => {
            unsafe {
                store_point(&xy, x, y);
            }
            0
        }
        Err(_) => -1,
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_p256_valid_point(x: *const u8, y: *const u8) -> i32 {
    i32::from(crypto::valid_point(&unsafe { point(x, y) }))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_p256_ecdh(
    private: *const u8,
    x: *const u8,
    y: *const u8,
    out: *mut u8,
) -> i32 {
    let scalar = Secret(unsafe { private.cast::<[u8; 32]>().read() });
    match crypto::ecdh(&scalar.0, &unsafe { point(x, y) }, &mut unsafe {
        Callback::configured()
    }) {
        Ok(shared) => {
            unsafe {
                ptr::copy_nonoverlapping(shared.0.as_ptr(), out, 32);
            }
            0
        }
        Err(_) => -1,
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_crypto_selftest(verbose: i32) -> i32 {
    crypto::selftest(verbose)
}
