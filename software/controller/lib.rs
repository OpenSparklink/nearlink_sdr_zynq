// SPDX-License-Identifier: AGPL-3.0-only

#![no_std]
#![forbid(unsafe_code)]

#[path = "ll/sdu.rs"]
pub mod sdu;

#[path = "ll/sdu_queue.rs"]
pub mod sdu_queue;

#[path = "ll/reply.rs"]
pub mod reply;

#[path = "phy/frame.rs"]
pub mod frame;

#[path = "ll/clock.rs"]
pub mod clock;
#[path = "ll/profile.rs"]
pub mod profile;

#[path = "ll/admission.rs"]
pub mod admission;

#[path = "ll/access.rs"]
pub mod access;

#[path = "ll/access_policy.rs"]
pub mod access_policy;

#[path = "ll/procedure.rs"]
pub mod procedure;

#[path = "ll/control.rs"]
pub mod control;

#[path = "ll/link.rs"]
pub mod link;

#[path = "phy/wave.rs"]
pub mod wave;

#[path = "phy/demod.rs"]
pub mod demod;

#[path = "ll/ownership.rs"]
pub mod ownership;

#[path = "ll/schedule.rs"]
pub mod schedule;
