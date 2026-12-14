// SPDX-License-Identifier: AGPL-3.0-only

//! C ABI for access identity and profile policy.
use core::{
    ffi::{CStr, c_char},
    ptr,
};
use sle_controller::{
    access::Broadcast,
    access_policy::{self as policy, Peer, Profile, Status},
    clock::{self, AccessPlan, Schedule},
    frame::FoundFrame,
    profile::TxIndication,
};
fn why(v: Option<&'static CStr>) -> *const c_char {
    v.map_or(ptr::null(), CStr::as_ptr)
}
unsafe fn write_peer(out: *mut Peer, value: Peer) {
    unsafe {
        out.write_bytes(0, 1);
        ptr::addr_of_mut!((*out).local).write(value.local);
        ptr::addr_of_mut!((*out).server).write(value.server);
        super::access::write_tx_indication(ptr::addr_of_mut!((*out).txi), value.txi);
        ptr::addr_of_mut!((*out).req).write(value.req);
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_peer_init(
    out: *mut Peer,
    local: *const [u8; 6],
    server: *const [u8; 6],
    lid: u32,
    crc: u32,
    slot: u32,
) -> i32 {
    if out.is_null() || local.is_null() || server.is_null() {
        return Status::Range as i32;
    }
    match Peer::new(unsafe { *local }, unsafe { *server }, lid, crc, slot) {
        Err(e) => e as i32,
        Ok(value) => {
            unsafe {
                write_peer(out, value);
            }
            Status::Ok as i32
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_standard_profile(p: *mut Peer, gap: u16) -> i32 {
    unsafe { p.as_mut() }.map_or(Status::Range, |p| p.standard_profile(gap)) as i32
}
#[unsafe(no_mangle)]
pub extern "C" fn sle_access_first_budget_us(backend: u32, before: i32) -> u32 {
    policy::first_budget(backend, before != 0)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_first_ready(
    p: *const TxIndication,
    backend: u32,
    elapsed: i64,
    before: i32,
) -> i32 {
    i32::from(
        unsafe { p.as_ref() }
            .is_some_and(|p| policy::first_ready(p, backend, elapsed, before != 0)),
    )
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_access_profile_build(
    p: *mut Peer,
    c: *const Profile,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    if p.is_null() || c.is_null() || out.is_null() || capacity < 84 {
        return Status::Range as i32;
    }
    match unsafe { (*p).profile_build(&*c) } {
        Err(e) => e as i32,
        Ok((value, wire)) => {
            unsafe {
                write_peer(p, value);
                ptr::copy_nonoverlapping(wire.as_ptr(), out, 84);
            }
            Status::Ok as i32
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_primary_standard(
    p: *const Peer,
    f: *const FoundFrame,
    out: *mut AccessPlan,
) -> i32 {
    if p.is_null() || f.is_null() || out.is_null() {
        return Status::Range as i32;
    }
    match policy::primary_standard(unsafe { &*p }, unsafe { &*f }) {
        Err(e) => e as i32,
        Ok(plan) => {
            unsafe {
                out.write(plan);
            }
            Status::Ok as i32
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_response(
    p: *const Peer,
    plan: *const AccessPlan,
    f: *const FoundFrame,
) -> i32 {
    if p.is_null() || f.is_null() || plan.is_null() {
        return Status::Range as i32;
    }
    policy::response(unsafe { &*p }, unsafe { &*plan }, unsafe { &*f }, false) as i32
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_response_standard(
    p: *const Peer,
    plan: *const AccessPlan,
    f: *const FoundFrame,
) -> i32 {
    let Some(f) = (unsafe { f.as_ref() }) else {
        return Status::Range as i32;
    };
    if !matches!(f.frame.broadcast_type, 1 | 3) {
        return Status::Ignore as i32;
    }
    if p.is_null() || plan.is_null() {
        return Status::Range as i32;
    }
    policy::response(unsafe { &*p }, unsafe { &*plan }, f, true) as i32
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_auxiliary(
    p: *const Peer,
    event: *const AccessPlan,
    f: *const FoundFrame,
    now: i64,
    lead: i64,
    out: *mut AccessPlan,
) -> *const c_char {
    if p.is_null() || event.is_null() || f.is_null() || out.is_null() {
        return c"aux_range".as_ptr();
    }
    match policy::auxiliary(
        unsafe { &*p },
        unsafe { &*event },
        unsafe { &*f },
        now,
        lead,
    ) {
        Err(e) => e.as_ptr(),
        Ok((plan, error)) => {
            unsafe {
                out.write(plan);
            }
            why(error)
        }
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn radio_request_on_time(aux: i64, req: i64) -> i32 {
    i32::from(policy::request_on_time(aux, req))
}
#[unsafe(no_mangle)]
pub extern "C" fn radio_connection_ready(req: i64, rsp: i64, start_us: u32) -> i32 {
    i32::from(policy::connection_ready(req, rsp, start_us))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_request_validate(
    local: *const [u8; 6],
    f: *const FoundFrame,
    out: *mut Broadcast,
) -> *const c_char {
    if local.is_null() || f.is_null() || out.is_null() {
        return c"request_range".as_ptr();
    }
    let (pdu, error) = policy::request_validate(unsafe { &*local }, unsafe { &*f });
    if let Some(pdu) = pdu {
        unsafe {
            out.write(pdu);
        }
    }
    why(error)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn radio_reply_matches(
    tx: *const sle_crypto::terminal_runtime_abi::sle_link_tx_t,
    s: *const Schedule,
    f: *const FoundFrame,
    error: *mut i64,
) -> i32 {
    let tx = unsafe { &*tx };
    let f = unsafe { &*f };
    let s = unsafe { &*s };
    if f.frame.kind != 1
        || f.channel_mhz != tx.ev.mhz
        || f.frame.seed != tx.ev.white_seed
        || f.frame.crc12_ok == 0
    {
        return Status::Ignore as i32;
    }
    let expected = clock::ns_to_samples(
        tx.ev.t_ns + s.second_offset(tx.len.into(), tx.empty != 0) - 3000,
        policy::FS,
    );
    let delta = f.sample_index as i64 - expected;
    unsafe {
        error.write(delta);
    }
    if delta.abs() <= policy::REPLY_TOL {
        Status::Ok as i32
    } else {
        Status::Late as i32
    }
}
