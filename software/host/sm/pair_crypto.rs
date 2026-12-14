// SPDX-License-Identifier: AGPL-3.0-only

use sle_crypto::{
    crypto::{self, Secret},
    pairing_abi::*,
};
type Result<T> = core::result::Result<T, i32>;
pub(super) fn crypto_error(error: crypto::Error) -> i32 {
    match error {
        crypto::Error::Random => SLE_PAIR_ERR_RNG,
        crypto::Error::Crypto => SLE_PAIR_ERR_CRYPTO,
    }
}
pub(super) fn reverse<const N: usize>(source: &[u8]) -> [u8; N] {
    let mut out = [0; N];
    for (d, s) in out.iter_mut().zip(source[..N].iter().rev()) {
        *d = *s;
    }
    out
}
pub(super) fn mac(key: &[u8], message: &[u8]) -> Result<[u8; 16]> {
    if message.len() > 128 {
        return Err(SLE_PAIR_ERR_ARGUMENT);
    }
    let key = Secret(reverse::<16>(key));
    let mut msg = Secret([0; 128]);
    for (d, s) in msg.0.iter_mut().zip(message.iter().rev()) {
        *d = *s;
    }
    let mut result = crypto::cmac(&key.0, &msg.0[..message.len()]).map_err(crypto_error)?;
    result.reverse();
    Ok(result)
}
pub struct Received {
    pub length: usize,
    pub pairing: bool,
    pub duplicate: bool,
}
pub struct Frame<'a> {
    pub kind: u8,
    pub data: &'a [u8],
    pub sn: u8,
    pub duplicate: bool,
}
