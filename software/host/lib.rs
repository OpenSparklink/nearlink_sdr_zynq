// SPDX-License-Identifier: AGPL-3.0-only

#![no_std]
#![forbid(unsafe_code)]

#[path = "ssap/codec.rs"]
pub mod ssap;

#[path = "ssap/terminal.rs"]
pub mod terminal;

#[path = "tm/dtap.rs"]
pub mod dtap;

#[path = "tm/cmtc.rs"]
pub mod cmtc;

#[path = "sm/pair_target.rs"]
pub mod pair_target;

#[path = "sm/pair.rs"]
pub mod pair;
#[path = "sm/pair_crypto.rs"]
mod pair_crypto;
