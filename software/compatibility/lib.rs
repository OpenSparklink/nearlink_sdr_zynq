// SPDX-License-Identifier: AGPL-3.0-only

//! Temporary C ABI for callers not yet migrated to Rust.
#![no_std]
#![deny(unsafe_op_in_unsafe_fn)]

mod sdu;
mod ssap;
mod terminal;

#[cfg(not(test))]
unsafe extern "C" {
    fn abort() -> !;
}

#[cfg(not(test))]
#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    // Never unwind across C frames. A panic is an implementation defect.
    unsafe { abort() }
}

mod cmtc;
mod crypto;

mod pair_target;

mod pair;

#[path = "../../platforms/e310/runtime/pair_runtime.rs"]
mod pair_runtime;

#[path = "../../platforms/e310/runtime/pl_security.rs"]
pub mod pl_security;

mod reply;

mod frame;

mod clock;

mod admission;

mod access;

mod access_policy;

mod procedure;

mod control;

mod link;

mod wave;

mod demod;

mod g_access;
mod g_engine;

mod g_connection;

#[path = "../../platforms/e310/runtime/radio_core.rs"]
mod radio_core;

#[path = "../../platforms/e310/runtime/iio.rs"]
mod iio;

#[path = "../../platforms/e310/runtime/pl_io_scan.rs"]
mod pl_io_scan;

mod g_ssap;

#[path = "../../platforms/e310/runtime/pl_io_profile.rs"]
mod pl_io_profile;
#[path = "../../platforms/e310/runtime/pl_io_rx.rs"]
mod pl_io_rx;

#[path = "../../platforms/e310/runtime/pl_connection_rate.rs"]
mod pl_connection_rate;
#[path = "../../platforms/e310/runtime/pl_radio.rs"]
mod pl_radio;

#[path = "../../platforms/e310/runtime/pl_owner.rs"]
mod pl_owner;

#[path = "../../platforms/e310/runtime/pl_fastlock.rs"]
mod pl_fastlock;

#[path = "../../platforms/e310/runtime/pl_frames.rs"]
mod pl_frames;
#[path = "../../platforms/e310/runtime/pl_tx.rs"]
mod pl_tx;

#[path = "../../platforms/e310/runtime/pl_transport_event.rs"]
mod pl_transport_event;

#[path = "../../platforms/e310/runtime/pl_event.rs"]
mod pl_event;

#[path = "../../platforms/e310/runtime/pl_retained_frame.rs"]
mod pl_retained_frame;

#[path = "../../platforms/e310/runtime/pl_receipts.rs"]
mod pl_receipts;

#[path = "../../platforms/e310/runtime/pl_retained.rs"]
mod pl_retained;

#[path = "../../platforms/e310/runtime/pl_recovery.rs"]
mod pl_recovery;
#[path = "../../platforms/e310/runtime/pl_session.rs"]
mod pl_session;

#[path = "../../platforms/e310/runtime/pl_objects.rs"]
mod pl_objects;

mod pl_node;

#[path = "../../platforms/e310/runtime/pl_probe_cli.rs"]
mod pl_probe_cli;

mod pl_storage;
mod pl_terminal_cli;
mod pl_terminal_dual;
mod pl_terminal_main;
mod pl_wait;

#[path = "../../platforms/e310/runtime/pl_probe_recovery.rs"]
mod pl_probe_recovery;

mod pl_gateway_cli;
mod pl_gateway_main;
mod pl_gateway_setup;

mod pl_terminal_service;

mod pl_terminal_radio;

mod pl_terminal_advertise;

mod pl_terminal_event;

mod pl_terminal_connection;
mod pl_terminal_fastlock;

mod pl_terminal_diagnostics;

mod pl_gateway_radio;

mod pl_gateway_calibration;

mod pl_gateway_event;

mod pl_gateway_business;

mod pl_gateway_diagnostics;

mod pl_gateway_reports;

#[path = "../../platforms/e310/runtime/pl_probe_stimulus.rs"]
mod pl_probe_stimulus;

#[path = "../../platforms/e310/runtime/pl_probe_rx.rs"]
mod pl_probe_rx;

#[path = "../../platforms/e310/runtime/pl_probe_objects.rs"]
mod pl_probe_objects;

#[path = "../../platforms/e310/runtime/pl_probe_lifecycle.rs"]
mod pl_probe_lifecycle;

#[path = "../../platforms/e310/runtime/pl_probe_pool.rs"]
mod pl_probe_pool;

#[path = "../../platforms/e310/runtime/pl_probe_stop.rs"]
mod pl_probe_stop;

#[path = "../../platforms/e310/runtime/pl_probe_refusal.rs"]
mod pl_probe_refusal;

#[path = "../../platforms/e310/runtime/pl_probe_lmac.rs"]
mod pl_probe_lmac;

#[path = "../../platforms/e310/runtime/pl_probe_fault.rs"]
mod pl_probe_fault;
