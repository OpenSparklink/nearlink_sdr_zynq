// SPDX-License-Identifier: AGPL-3.0-only

//! Cryptographic primitives backed by the project's fixed Mbed TLS 3.6.7.
#![no_std]
#![deny(unsafe_op_in_unsafe_fn)]

#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all
)]
mod ffi {
    include!(concat!(env!("OUT_DIR"), "/mbedtls.rs"));
}

pub mod crypto;

// Temporary public layout until the remaining C owner/runtime is migrated.
#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all
)]
pub mod pairing_abi {
    include!(concat!(env!("OUT_DIR"), "/pairing_abi.rs"));
}

#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all
)]
pub mod terminal_runtime_abi {
    include!(concat!(env!("OUT_DIR"), "/terminal_runtime_abi.rs"));
}

#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all,
    unnecessary_transmutes
)]
pub mod engine_abi {
    include!(concat!(env!("OUT_DIR"), "/engine_abi.rs"));
}

#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all,
    unnecessary_transmutes
)]
pub mod runtime_abi {
    include!(concat!(env!("OUT_DIR"), "/runtime_abi.rs"));
}

#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all,
    unnecessary_transmutes
)]
pub mod pl_abi {
    include!(concat!(env!("OUT_DIR"), "/pl_abi.rs"));
}

#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all,
    unnecessary_transmutes
)]
pub mod pl_terminal_abi {
    include!(concat!(env!("OUT_DIR"), "/pl_terminal_abi.rs"));
}

#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all,
    unnecessary_transmutes
)]
pub mod pl_storage_abi {
    include!(concat!(env!("OUT_DIR"), "/pl_storage_abi.rs"));
}

#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all,
    unnecessary_transmutes
)]
pub mod pl_gateway_abi {
    include!(concat!(env!("OUT_DIR"), "/pl_gateway_abi.rs"));
}
