// SPDX-License-Identifier: AGPL-3.0-only

//! Finite ioctl probes: prepared frame sizes and retained object recovery.
//! No EVENT or FIRE is issued here. Failures retain the binding for explicit
//! recovery; disposal happens only after the caller proves object identity.
use crate::{
    pl_radio::{cmd, mono_ns},
    pl_receipts::{
        sle_io_header, sle_io_retained_control, sle_io_retained_fetch_request, sle_io_transfer,
    },
    pl_security::{SecError, slot_status},
    pl_session::{sle_io_caps, sle_io_end},
};
use core::{
    ffi::{c_char, c_void},
    ptr,
};
use sle_crypto::{pl_abi as a, runtime_abi as os};
unsafe extern "C" {
    fn memcmp(left: *const c_void, right: *const c_void, n: usize) -> i32;
}
const PROTO: i32 = -(a::EPROTO as i32);
fn errno() -> i32 {
    unsafe { *os::__errno_location() }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn poll_events(fd: i32, timeout_ms: i32) -> i32 {
    unsafe {
        let mut p = os::pollfd {
            fd,
            events: os::POLLIN as i16,
            revents: 0,
        };
        match os::poll(&mut p, 1, timeout_ms) {
            n if n < 0 => -errno(),
            0 => 0,
            _ => i32::from(p.revents),
        }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn recovery_fail(fd: i32, step: *const c_char, error: i32) -> i32 {
    unsafe {
        let revents = poll_events(fd, 0);
        let detail = if error == -(a::ESHUTDOWN as i32) {
            if revents & os::POLLERR as i32 != 0 {
                c" quarantined(POLLERR)"
            } else {
                c" quarantined(no POLLERR)"
            }
        } else {
            c""
        };
        os::printf(
            c"recovery fail step=%s error=%d poll=%#x%s\n".as_ptr(),
            step,
            error,
            revents,
            detail.as_ptr(),
        );
        if os::close(fd) != 0 {
            os::perror(c"recovery close".as_ptr());
        }
        if error != 0 { error } else { PROTO }
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn recovery_caps(
    fd: i32,
    b: *mut a::sle_io_backend,
    caps: *mut a::slio_caps,
) -> i32 {
    unsafe {
        let e = sle_io_caps(fd, caps, b);
        if e != 0 {
            return e;
        }
        let c = &*caps;
        // These experimental profiles do not advertise proven timing bounds.
        if u32::from(u16::from_le(c.h.kind)) != a::SLIO_CAPS
            || c.h.flags != 0
            || c.bound_valid != 0
            || c.submit_budget != 0
            || c.min_guard != 0
            || c.stop_budget != 0
            || c.max_age != 0
            || c.max_future != 0
        {
            PROTO
        } else {
            0
        }
    }
}
pub(super) unsafe fn equal<T>(left: *const T, right: *const T) -> bool {
    unsafe { memcmp(left.cast(), right.cast(), size_of::<T>() as _) == 0 }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn fetch_stability(
    fd: i32,
    b: *mut a::sle_io_backend,
    opcode: u32,
    target: a::slio_ref,
    expected: *const c_void,
    bytes: u32,
) -> i32 {
    unsafe {
        let mut buffer = [0xa5u8; 2208];
        if bytes as usize > buffer.len() || (bytes as usize) < size_of::<a::slio_control>() + 8 {
            return -(a::EINVAL as i32);
        }
        let q = sle_io_retained_control(b, opcode, target);
        ptr::copy_nonoverlapping(
            (&raw const q).cast::<u8>(),
            buffer.as_mut_ptr(),
            size_of::<a::slio_control>(),
        );
        let before = buffer;
        let mut x = a::slio_xfer {
            size: size_of::<a::slio_xfer>() as u32,
            abi_major: a::SLIO_ABI_MAJOR as _,
            abi_minor: a::SLIO_ABI_MINOR_RETAINED as _,
            buffer_bytes: bytes - 8,
            user_address: buffer.as_mut_ptr() as u64,
            ..Default::default()
        };
        if os::ioctl(fd, a::IOC_SLE_IO_FETCH, &mut x) != -1
            || errno() != a::EMSGSIZE as i32
            || x.returned_bytes != bytes
            || buffer != before
        {
            return PROTO;
        }
        let pagesize = os::sysconf(os::_SC_PAGESIZE as i32);
        if pagesize < bytes as _ {
            return -(a::EINVAL as i32);
        }
        let readonly = os::mmap(
            ptr::null_mut(),
            pagesize as _,
            (os::PROT_READ | os::PROT_WRITE) as i32,
            (os::MAP_PRIVATE | os::MAP_ANONYMOUS) as i32,
            -1,
            0,
        );
        if readonly == usize::MAX as *mut c_void {
            return -errno();
        }
        ptr::copy_nonoverlapping(
            (&raw const q).cast::<u8>(),
            readonly.cast(),
            size_of::<a::slio_control>(),
        );
        let mut e = 0;
        if os::mprotect(readonly, pagesize as _, os::PROT_READ as i32) != 0 {
            e = -errno();
        } else {
            x.buffer_bytes = bytes;
            x.returned_bytes = 0;
            x.user_address = readonly as u64;
            if os::ioctl(fd, a::IOC_SLE_IO_FETCH, &mut x) != -1
                || errno() != a::EFAULT as i32
                || !equal(readonly.cast(), &q)
            {
                e = PROTO;
            }
        }
        if os::munmap(readonly, pagesize as _) != 0 && e == 0 {
            e = -errno();
        }
        if e != 0 {
            return e;
        }
        for _ in 0..10 {
            e = sle_io_retained_fetch_request(fd, &q, buffer.as_mut_ptr().cast(), bytes);
            if e != bytes as i32 || memcmp(buffer.as_ptr().cast(), expected, bytes as _) != 0 {
                return if e < 0 { e } else { PROTO };
            }
        }
        os::printf(c"recovery fetch opcode=%u id=%llu bytes=%u short=EMSGSIZE copy=EFAULT identical=10 PASS\n".as_ptr(), opcode, u64::from_le(target.id), bytes);
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn recovery_snapshot(
    fd: i32,
    b: *mut a::sle_io_backend,
    s: *mut a::slio_recovery,
) -> i32 {
    unsafe {
        s.write_bytes(0, 1);
        let expected = a::slio_header {
            kind: (a::SLIO_RECOVERY as u16).to_le(),
            schema: (a::SLIO_SCHEMA as u16).to_le(),
            bytes: (size_of::<a::slio_recovery>() as u32).to_le(),
            session_id: (*b).session.to_le(),
            epoch: (*b).epoch.to_le(),
            profile_gen: (*b).profile_gen.to_le(),
            domain_id: a::SLIO_DOMAIN_PREPACK.to_le(),
            ..Default::default()
        };
        (*s).h.kind = expected.kind;
        (*s).h.schema = expected.schema;
        (*s).h.bytes = expected.bytes;
        let e = sle_io_transfer(
            fd,
            a::IOC_SLE_IO_INFO,
            s.cast(),
            size_of::<a::slio_recovery>() as u32,
            b,
        );
        if e != 0 {
            return e;
        }
        if !equal(&raw const (*s).h, &expected)
            || (*s).reserved != 0
            || u32::from_le((*s).flags) & !7 != 0
        {
            return PROTO;
        }
        if u32::from_le((*s).flags) & 4 != 0 {
            return -(a::ESHUTDOWN as i32);
        }
        let high = u64::from_le((*s).command_high);
        if high > u64::MAX - 16 {
            return -(a::EOVERFLOW as i32);
        }
        (*b).command = (*b).command.max(high);
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn recovery_stop(
    fd: i32,
    b: *mut a::sle_io_backend,
    held: *mut a::slio_stop,
) -> i32 {
    unsafe { stop_and_replay(fd, b, held, a::SLIO_QUIESCE) }
}

unsafe fn stop_and_replay(
    fd: i32,
    b: *mut a::sle_io_backend,
    held: *mut a::slio_stop,
    mode: u32,
) -> i32 {
    unsafe {
        let (clear, flags) = if mode == a::SLIO_CLEAR_SESSION {
            (
                a::SLIO_PARTICIPANTS_ALL,
                a::SLIO_COMPLETION_OWNERSHIP_DONE | a::SLIO_COMPLETION_CLEANUP_DONE,
            )
        } else {
            (0, a::SLIO_COMPLETION_OWNERSHIP_DONE)
        };
        let request = a::slio_stop {
            h: sle_io_header(b, a::SLIO_STOP, size_of::<a::slio_stop>() as u32, 0),
            mode: mode.to_le(),
            ..Default::default()
        };
        held.write(request);
        let mut x = a::slio_xfer {
            size: size_of::<a::slio_xfer>() as u32,
            abi_major: a::SLIO_ABI_MAJOR as _,
            abi_minor: a::SLIO_ABI_MINOR_RETAINED as _,
            buffer_bytes: size_of::<a::slio_stop>() as u32,
            user_address: held as u64,
            ..Default::default()
        };
        let e = cmd(fd, a::IOC_SLE_IO_STOP, &mut x);
        if e != 0 {
            return e;
        }
        os::printf(c"recovery stop bytes=%u header_equal=%d mode=%u cause=%u flags=%#x participants=%#x freeze=%#x drain=%#x clear=%#x fault=%u\n".as_ptr(),
            x.returned_bytes, i32::from(equal(&raw const (*held).h, &request.h)), u32::from_le((*held).mode), u32::from_le((*held).cause), u32::from_le((*held).completion_flags), u32::from_le((*held).participants), u32::from_le((*held).freeze_ack), u32::from_le((*held).drain_ack), u32::from_le((*held).clear_ack), u32::from_le((*held).fault));
        if x.returned_bytes as usize != size_of::<a::slio_stop>()
            || !equal(&raw const (*held).h, &request.h)
            || (*held).mode != request.mode
            || (*held).cause != 0
            || (*held).fault != 0
            || u32::from_le((*held).clear_ack) != clear
            || u32::from_le((*held).participants) != a::SLIO_PARTICIPANTS_ALL
            || u32::from_le((*held).freeze_ack) != a::SLIO_PARTICIPANTS_ALL
            || u32::from_le((*held).drain_ack) != a::SLIO_PARTICIPANTS_ALL
            || u32::from_le((*held).completion_flags) != flags
        {
            return PROTO;
        }
        let mut replay = request;
        x.returned_bytes = 0;
        x.user_address = (&raw mut replay) as u64;
        let e = cmd(fd, a::IOC_SLE_IO_STOP, &mut x);
        if e != 0 {
            return e;
        }
        if x.returned_bytes as usize == size_of::<a::slio_stop>() && equal(held, &replay) {
            0
        } else {
            PROTO
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn recovery_owner_exit(fd: i32, killed: i32) -> i32 {
    unsafe {
        if killed == 0 {
            return if os::close(fd) != 0 { -errno() } else { 0 };
        }
        let parent = os::getpid();
        let child = os::fork();
        if child < 0 {
            let e = -errno();
            os::close(fd);
            return e;
        }
        if child == 0 {
            // Only the inherited fd is retained. The child issues no commands.
            if os::prctl(os::PR_SET_PDEATHSIG as i32, os::SIGKILL) != 0 || os::getppid() != parent {
                os::_exit(1);
            }
            loop {
                os::pause();
            }
        }
        let mut e = if os::close(fd) != 0 { -errno() } else { 0 };
        if os::kill(child, os::SIGKILL as i32) != 0 && e == 0 {
            e = -errno();
        }
        let mut status = 0;
        let got = loop {
            let got = os::waitpid(child, &mut status, 0);
            if got >= 0 || errno() != os::EINTR as i32 {
                break got;
            }
        };
        if e == 0 && (got != child || status & 0x7f != os::SIGKILL as i32) {
            e = if got < 0 { -errno() } else { PROTO };
        }
        e
    }
}

#[repr(C)]
#[derive(Default)]
struct FrameObject {
    frame: a::slio_frame,
    payload: [u8; 8],
}

unsafe fn pinned_slot(fd: i32, b: &a::sle_io_backend, submit: Option<u32>, expected: u32) -> i32 {
    match slot_status(fd, b, submit) {
        Ok(actual) => {
            unsafe { os::printf(c"schedule pinned status=%#x\n".as_ptr(), actual) };
            if actual & !a::SLIO_SCHEDULE_RESIDENT_SECURITY == expected {
                0
            } else {
                PROTO
            }
        }
        Err(e) => e,
    }
}

unsafe fn await_slot_bounded(
    fd: i32,
    b: &a::sle_io_backend,
    target: u32,
    sleep: bool,
) -> Result<u32, i32> {
    let deadline = mono_ns() + 100_000_000;
    let expected =
        a::SLIO_SCHEDULE_SUPPORTED | a::SLIO_SCHEDULE_BOUND | (target << 4) | (target << 12);
    let mut polls = 0u32;
    loop {
        polls += 1;
        match slot_status(fd, b, None) {
            Ok(status) if status & a::SLIO_SCHEDULE_PENDING == 0 => {
                return if status & !a::SLIO_SCHEDULE_RESIDENT_SECURITY == expected {
                    Ok(polls)
                } else {
                    Err(PROTO)
                };
            }
            Err(e) => return Err(e),
            _ if mono_ns() >= deadline => return Err(-(a::ETIMEDOUT as i32)),
            _ if sleep => crate::pl_probe_stimulus::sleep_us(50),
            _ => {}
        }
    }
}

unsafe fn await_slot(fd: i32, b: &a::sle_io_backend, target: u32) -> i32 {
    match unsafe { await_slot_bounded(fd, b, target, true) } {
        Ok(_) => {
            let status = a::SLIO_SCHEDULE_SUPPORTED
                | a::SLIO_SCHEDULE_BOUND
                | (target << 4)
                | (target << 12);
            unsafe {
                os::printf(
                    c"schedule confirmed slot=%u status=%#x\n".as_ptr(),
                    target,
                    status,
                )
            };
            0
        }
        Err(e) => e,
    }
}

unsafe fn print_latency_stats(label: &core::ffi::CStr, samples: &mut [u64]) {
    samples.sort_unstable();
    let n = samples.len();
    let min = samples[0];
    let p50 = samples[n / 2];
    let p95 = samples[(n * 95) / 100];
    let max = samples[n - 1];
    unsafe {
        os::printf(
            c"latency %s count=%u min_ns=%llu p50_ns=%llu p95_ns=%llu max_ns=%llu\n".as_ptr(),
            label.as_ptr(),
            n as u32,
            min,
            p50,
            p95,
            max,
        );
    }
}

// TODO(HIL): measure actual E310 handoff/retire worst-case bounds on board and
// feed observed maxima into sle_controller::schedule::Overhead.
pub(super) unsafe fn schedule_latency_check(path: *const c_char) -> i32 {
    const SAMPLES: usize = 64;
    unsafe {
        let fd = crate::pl_probe_stimulus::open(path);
        if fd < 0 {
            return -errno();
        }
        macro_rules! check {
            ($call:expr,$step:expr) => {{
                let rc = $call;
                if rc != 0 {
                    return recovery_fail(fd, $step.as_ptr(), rc);
                }
            }};
        }
        let mut tx = a::pl_io_phy_tx_load {
            flags: a::PL_IO_PHY_TX_CONNECT,
            lid: 0x66a275,
            crc_init: 0x123456,
            ..Default::default()
        };
        check!(
            crate::pl_probe_stimulus::probe_start(fd, &mut tx.epoch),
            c"start"
        );
        let mut b = a::sle_io_backend {
            selected: 1,
            event_selected: 1,
            retained: 1,
            ..Default::default()
        };
        check!(crate::pl_objects::sle_io_bind(fd, &mut b, &tx), c"bind");
        let mut current = 0u32;
        check!(
            slot_status(fd, &b, Some(current)).err().unwrap_or(0),
            c"select_initial"
        );
        check!(
            await_slot_bounded(fd, &b, current, false)
                .err()
                .unwrap_or(0),
            c"confirm_initial"
        );

        let mut idle_handoff = [0u64; SAMPLES];
        let mut ctx_settle = [0u64; SAMPLES];
        let mut ctx_retire = [0u64; SAMPLES];
        let mut drain_handoff = [0u64; SAMPLES];
        let mut max_idle_polls = 0u32;
        let mut max_drain_polls = 0u32;

        // Phase A: empty-slot cross-domain handoff latency across all 8 slots.
        for sample in &mut idle_handoff {
            let next = (current + 3) % 8;
            let expected =
                a::SLIO_SCHEDULE_SUPPORTED | a::SLIO_SCHEDULE_BOUND | (next << 4) | (next << 12);
            let t0 = mono_ns();
            let status = match slot_status(fd, &b, Some(next)) {
                Ok(s) => s,
                Err(e) => return recovery_fail(fd, c"idle_select".as_ptr(), e),
            };
            let polls = if status & a::SLIO_SCHEDULE_PENDING != 0 {
                match await_slot_bounded(fd, &b, next, false) {
                    Ok(p) => p,
                    Err(e) => return recovery_fail(fd, c"idle_confirm".as_ptr(), e),
                }
            } else if status & !a::SLIO_SCHEDULE_RESIDENT_SECURITY == expected {
                0
            } else {
                return recovery_fail(fd, c"idle_status".as_ptr(), PROTO);
            };
            let t1 = mono_ns();
            *sample = t1.saturating_sub(t0);
            if polls > max_idle_polls {
                max_idle_polls = polls;
            }
            current = next;
        }

        // Phase B: CONTEXT settle, pinned SELECT, RELEASE retirement and switch confirmation.
        for i in 0..SAMPLES {
            let connection = (u64::from(current) << 32) | 1;
            let next = (current + 3) % 8;
            b.next_id += 1;
            let id = b.next_id;
            let t_ctx0 = mono_ns();
            check!(
                identity_object(fd, &mut b, &tx, id, connection, false),
                c"latency_context"
            );
            let t_ctx1 = mono_ns();
            ctx_settle[i] = t_ctx1.saturating_sub(t_ctx0);

            let pending = a::SLIO_SCHEDULE_SUPPORTED
                | a::SLIO_SCHEDULE_BOUND
                | a::SLIO_SCHEDULE_PENDING
                | (current << 4)
                | (next << 12);
            match slot_status(fd, &b, Some(next)) {
                Ok(s) if s & !a::SLIO_SCHEDULE_RESIDENT_SECURITY == pending => {}
                Ok(_) => return recovery_fail(fd, c"latency_pinned_select".as_ptr(), PROTO),
                Err(e) => return recovery_fail(fd, c"latency_pinned_select".as_ptr(), e),
            }

            let t_ret0 = mono_ns();
            check!(
                crate::pl_session::sle_io_release_object(fd, &mut b, a::SLIO_CONTEXT, id),
                c"latency_release"
            );
            let t_ret1 = mono_ns();
            let polls = match await_slot_bounded(fd, &b, next, false) {
                Ok(p) => p,
                Err(e) => return recovery_fail(fd, c"drain_confirm".as_ptr(), e),
            };
            let t_sw1 = mono_ns();
            ctx_retire[i] = t_ret1.saturating_sub(t_ret0);
            drain_handoff[i] = t_sw1.saturating_sub(t_ret0);
            if polls > max_drain_polls {
                max_drain_polls = polls;
            }
            current = next;
        }

        check!(sle_io_end(fd, &mut b), c"end_session");
        let rc = crate::pl_probe_objects::stop_close(fd);
        if rc == 0 {
            print_latency_stats(c"idle_handoff", &mut idle_handoff);
            print_latency_stats(c"context_settle", &mut ctx_settle);
            print_latency_stats(c"context_retire", &mut ctx_retire);
            print_latency_stats(c"drain_handoff", &mut drain_handoff);
            os::printf(
                c"PASS Linux schedule latency samples=%u max_idle_polls=%u max_drain_polls=%u (no EVENT)\n"
                    .as_ptr(),
                SAMPLES as u32,
                max_idle_polls,
                max_drain_polls,
            );
        }
        rc
    }
}

// Use the same object ID and generation for the rejected and accepted
// submissions. Only the transport command and connection identity differ.
unsafe fn identity_object(
    fd: i32,
    b: &mut a::sle_io_backend,
    tx: &a::pl_io_phy_tx_load,
    id: u64,
    connection: u64,
    expect_reject: bool,
) -> i32 {
    let mut ctx = crate::pl_objects::context_object(b, tx, id, connection);
    let command = ctx.h.command_id;
    b.reject = Default::default();
    let rc = unsafe {
        sle_io_transfer(
            fd,
            a::IOC_SLE_IO_EXEC,
            (&raw mut ctx).cast(),
            size_of::<a::slio_context>() as u32,
            b,
        )
    };
    if !expect_reject {
        return rc;
    }
    if rc != -(a::EINVAL as i32)
        || b.reject.command_id != command
        || u64::from_le(b.reject.session_id) != b.session
        || u32::from_le(b.reject.parsed_mask) != 3
        || u32::from_le(b.reject.error_offset) != 64
        || u32::from_le(b.reject.reason) != a::SLIO_REASON_BAD_ENCODING
    {
        return if rc != 0 && rc != -(a::EINVAL as i32) {
            rc
        } else {
            PROTO
        };
    }
    unsafe {
        os::printf(
            c"wrong connection=%#llx rejected command=%llu reason=1 offset=64\n".as_ptr(),
            connection,
            u64::from_le(command),
        );
    }
    0
}

pub(super) unsafe fn slot_identity_check(path: *const c_char, reassign: bool) -> i32 {
    unsafe {
        let fd = crate::pl_probe_stimulus::open(path);
        if fd < 0 {
            return -errno();
        }
        macro_rules! check {
            ($call:expr,$step:expr) => {{
                let rc = $call;
                if rc != 0 {
                    return recovery_fail(fd, $step.as_ptr(), rc);
                }
            }};
        }
        let mut tx = a::pl_io_phy_tx_load {
            flags: a::PL_IO_PHY_TX_CONNECT,
            lid: 0x66a275,
            crc_init: 0x123456,
            ..Default::default()
        };
        check!(
            crate::pl_probe_stimulus::probe_start(fd, &mut tx.epoch),
            c"start"
        );
        let mut b = a::sle_io_backend {
            selected: 1,
            event_selected: 1,
            retained: 1,
            ..Default::default()
        };
        let mut first_session = 0;
        for round in 0..3 {
            if round != 1 {
                check!(crate::pl_objects::sle_io_bind(fd, &mut b, &tx), c"bind");
                if b.session == first_session {
                    return recovery_fail(fd, c"fresh_session".as_ptr(), PROTO);
                }
                first_session = b.session;
            }
            for visit in 0..8 {
                let slot = (1 + 3 * visit) % 8;
                check!(
                    slot_status(fd, &b, Some(slot)).err().unwrap_or(0),
                    c"select"
                );
                check!(await_slot(fd, &b, slot), c"confirmed");
                let high = if round == 2 { 0x100 + slot } else { slot };
                let mut connection = (u64::from(high) << 32) | 1;
                let owner_id = if reassign && round == 1 {
                    b.next_id += 1;
                    let owner = b.next_id;
                    check!(
                        identity_object(fd, &mut b, &tx, owner, connection, false),
                        c"seal_owner"
                    );
                    owner
                } else {
                    0
                };
                b.next_id += 1;
                let id = b.next_id;
                if round == 1 {
                    check!(
                        identity_object(fd, &mut b, &tx, id, connection ^ (1u64 << 32), true),
                        c"wrong_id"
                    );
                    if reassign {
                        check!(
                            crate::pl_session::sle_io_release_object(
                                fd,
                                &mut b,
                                a::SLIO_CONTEXT,
                                owner_id
                            ),
                            c"release_owner"
                        );
                        connection |= 0x80u64 << 32;
                    }
                }
                check!(
                    identity_object(fd, &mut b, &tx, id, connection, false),
                    c"correct_id"
                );
                check!(
                    crate::pl_session::sle_io_release_object(fd, &mut b, a::SLIO_CONTEXT, id),
                    c"release_id"
                );
                os::printf(c"identity round=%u session=%llu slot=%u connection=%#llx object=%llu settled\n".as_ptr(),
                           round,b.session,slot,connection,id);
            }
            if round != 0 {
                check!(sle_io_end(fd, &mut b), c"end_session");
            }
        }
        let rc = crate::pl_probe_objects::stop_close(fd);
        if rc == 0 {
            os::printf(
                if reassign {
                    c"PASS Linux slot reassignment live_owner_rejected=8 reassigned=8 fresh_bindings=8\n"
                } else {
                    c"PASS Linux slot identity installed=8 revisited=8 rejected=8 fresh_bindings=8\n"
                }.as_ptr(),
            );
        }
        rc
    }
}

// TODO(HIL): check both vault slots across CLEAR_SESSION and a fresh binding.
// Only public points cross the ioctl boundary. No EVENT is submitted.
unsafe fn keyed_stop_check(fd: i32) -> Result<(), i32> {
    use crate::pl_security::{sec_ecdh, sec_keygen, sec_revoke};
    let check = |rc| if rc == 0 { Ok(()) } else { Err(rc) };
    let error = |err| match err {
        SecError::Io(rc) => rc,
        SecError::Rejected(code) => {
            unsafe { os::printf(c"keyed stop SEC rejection code=%u\n".as_ptr(), code) };
            PROTO
        }
    };
    let mut b = a::sle_io_backend {
        selected: 1,
        event_selected: 1,
        retained: 1,
        rx_lmac: 1,
        tx_lmac: 1,
        resident_lmac: 1,
        ifs_samples: 500,
        ..Default::default()
    };
    let mut tx = a::pl_io_phy_tx_load {
        flags: a::PL_IO_PHY_TX_CONNECT,
        lid: 0x66a275,
        crc_init: 0x123456,
        ..Default::default()
    };
    unsafe {
        check(crate::pl_probe_stimulus::probe_start(fd, &mut tx.epoch))?;
        let load = |b: &mut a::sle_io_backend, slot| {
            check(crate::pl_objects::sle_io_bind(fd, b, &tx))?;
            let status = slot_status(fd, b, Some(slot))?;
            if status & a::SLIO_SCHEDULE_RESIDENT_SECURITY == 0 {
                return Err(-(a::EOPNOTSUPP as i32));
            }
            await_slot_bounded(fd, b, slot, true)?;
            b.next_id += 1;
            check(identity_object(
                fd,
                b,
                &tx,
                b.next_id,
                u64::from(slot) + 1,
                false,
            ))?;
            await_slot_bounded(fd, b, slot, true)?;
            sec_keygen(fd, slot).map_err(error)
        };
        let (first, first_public) = load(&mut b, 0)?;
        let (second, second_public) = load(&mut b, 1)?;
        if first.raw() == second.raw() || first_public == second_public {
            return Err(PROTO);
        }
        sec_ecdh(fd, first, &second_public).map_err(error)?;
        sec_ecdh(fd, second, &first_public).map_err(error)?;
        let mut stop = a::slio_stop::default();
        check(stop_and_replay(
            fd,
            &mut b,
            &mut stop,
            a::SLIO_CLEAR_SESSION,
        ))?;
        for old in [first, second] {
            if sec_revoke(fd, old) != Err(SecError::Io(-(a::ESHUTDOWN as i32))) {
                return Err(PROTO);
            }
        }
        let target = a::slio_ref {
            id: stop.h.command_id,
            generation: 1u32.to_le(),
            kind: (a::SLIO_STOP as u16).to_le(),
            ..Default::default()
        };
        check(crate::pl_receipts::sle_io_retained_dispose(
            fd,
            &mut b,
            a::SLIO_CONSUME_STOP,
            target,
        ))?;
        check(sle_io_end(fd, &mut b))?;
        // A stopped session rejects all SEC operations. Prove staleness again
        // with a valid replacement in the same slot and an open admission gate.
        for old in [first, second] {
            let (fresh, _) = load(&mut b, old.slot())?;
            if fresh == old || sec_revoke(fd, old) != Err(SecError::Io(-(a::ESTALE as i32))) {
                return Err(PROTO);
            }
            sec_revoke(fd, fresh).map_err(error)?;
        }
        check(sle_io_end(fd, &mut b))?;
        os::printf(c"PASS keyed STOP slots=2 ECDH=2 clear_session=1 stale_handles=2\n".as_ptr());
        Ok(())
    }
}

pub(super) unsafe fn schedule_check(path: *const c_char) -> i32 {
    unsafe { retained_owner_probe(path, 0, 0, true) }
}

// TODO(HIL): check reconfiguration and object retention with the production bitstream.
// This probe stages CONTEXTs only. It never arms an event or transmits.
pub(super) unsafe fn phy_reconfig_check(path: *const c_char) -> i32 {
    use crate::{
        pl_objects::sle_io_bind,
        pl_radio::{reconfig, reconfig_capable},
        pl_session::{sle_io_caps_bound, sle_io_release_object},
    };

    unsafe {
        let fd = crate::pl_probe_stimulus::open(path);
        if fd < 0 {
            return -errno();
        }
        let mut b = a::sle_io_backend {
            selected: 1,
            event_selected: 1,
            retained: 1,
            rx_lmac: 1,
            tx_lmac: 1,
            sample_scale: 4,
            phy_profile: a::SLIO_EXPERIMENTAL_PHY_2M,
            ifs_samples: 500,
            slot_samples: 500,
            ..Default::default()
        };
        let mut started = false;
        let ft1 = a::pl_io_phy_start2 {
            epoch: mono_ns(),
            seed: 77,
            link: a::PL_IO_PHY_LINK_CONNECT | a::PL_IO_PHY_ACTIVE | a::PL_IO_PHY_RX_2M,
            lid: 0x66a275,
            crc_init: 0x123456,
            ..Default::default()
        };
        let ft2 = a::pl_io_phy_start2 {
            seed: 79,
            link: a::PL_IO_PHY_LINK_CONNECT | a::PL_IO_PHY_ACTIVE | a::PL_IO_PHY_FT2_CONNECT,
            lid: 0x66a276,
            crc_init: 0x654321,
            ..Default::default()
        };
        let tx = |start: a::pl_io_phy_start2| a::pl_io_phy_tx_load {
            epoch: ft1.epoch,
            flags: a::PL_IO_PHY_TX_CONNECT,
            lid: start.lid,
            crc_init: start.crc_init,
            ..Default::default()
        };
        let result = (|| {
            let check = |rc, step| if rc == 0 { Ok(()) } else { Err((step, rc)) };
            let select = |b: &a::sle_io_backend, slot| -> Result<(), i32> {
                match slot_status(fd, b, Some(slot)) {
                    Ok(_) => {}
                    Err(rc) if rc == -(a::EALREADY as i32) => {}
                    Err(rc) => return Err(rc),
                }
                // A new request has to be acknowledged before the PHY can change.
                await_slot_bounded(fd, b, slot, true)?;
                Ok(())
            };
            reconfig_capable(fd).map_err(|e| (c"phy_reconfig_capability", e))?;
            let mut discovery = a::sle_io_backend::default();
            let mut caps = a::slio_caps::default();
            check(sle_io_caps(fd, &mut caps, &mut discovery), c"initial_caps")?;
            if sle_io_caps_bound(&caps) != 0 {
                return Err((c"existing_binding_requires_recovery", -(a::EBUSY as i32)));
            }
            check(
                cmd(
                    fd,
                    a::IOC_PL_IO_STOP,
                    core::ptr::null_mut::<core::ffi::c_void>(),
                ),
                c"initial_stop",
            )?;
            let mut start = ft1;
            check(cmd(fd, a::IOC_PL_IO_PHY_START2, &mut start), c"ft1_start")?;
            started = true;
            check(sle_io_bind(fd, &mut b, &tx(ft1)), c"bind")?;
            select(&b, 0).map_err(|e| (c"select_ft1", e))?;
            let first_conn = ft1.epoch.max(1);
            b.next_id += 1;
            let first_context = b.next_id;
            check(
                identity_object(fd, &mut b, &tx(ft1), first_context, first_conn, false),
                c"stage_ft1",
            )?;
            let binding = (b.session, b.epoch, b.profile_gen);
            let access = a::pl_io_phy_start2 {
                seed: 77,
                link: a::PL_IO_PHY_ACCESS_16M,
                lid: 0xffffff,
                crc_init: 0x555555,
                ..Default::default()
            };
            for (start, profile) in [
                (access, a::SLIO_EXPERIMENTAL_PHY_1M),
                (ft2, a::SLIO_PHY_FT2_2M),
                (ft1, a::SLIO_EXPERIMENTAL_PHY_2M),
            ] {
                if start.link == ft2.link {
                    select(&b, 1).map_err(|e| (c"select_ft2", e))?;
                } else if start.link == ft1.link {
                    select(&b, 0).map_err(|e| (c"return_ft1", e))?;
                }
                reconfig(fd, &mut b, start).map_err(|e| (c"phy_reconfig", e))?;
                check(sle_io_caps(fd, &mut caps, &mut b), c"reconfigured_caps")?;
                if u32::from_le(caps.profile_id) != profile
                    || (
                        u64::from_le(caps.h.session_id),
                        u64::from_le(caps.h.epoch),
                        u32::from_le(caps.h.profile_gen),
                    ) != binding
                {
                    return Err((c"reconfigured_binding", PROTO));
                }
                if start.link == ft2.link {
                    b.next_id += 1;
                    let id = b.next_id;
                    check(
                        identity_object(fd, &mut b, &tx(ft2), id, (1 << 32) | 1, false),
                        c"stage_ft2",
                    )?;
                }
            }
            check(
                sle_io_release_object(fd, &mut b, a::SLIO_CONTEXT, first_context),
                c"recover_ft1_context",
            )
        })();
        if started {
            let rc = sle_io_end(fd, &mut b);
            if rc != 0 {
                if let Err((step, error)) = result {
                    os::fprintf(
                        os::stderr,
                        c"phy-reconfig step=%s error=%d\n".as_ptr(),
                        step.as_ptr(),
                        error,
                    );
                }
                return recovery_fail(fd, c"end_session".as_ptr(), rc);
            }
            let rc = crate::pl_probe_objects::stop_close(fd);
            if rc != 0 {
                return rc;
            }
        } else {
            os::close(fd);
        }
        if let Err((step, error)) = result {
            os::fprintf(
                os::stderr,
                c"phy-reconfig step=%s error=%d\n".as_ptr(),
                step.as_ptr(),
                error,
            );
            return error;
        }
        os::printf(c"PASS phy-reconfig plaintext CONTEXT retention: FT1 2M -> ACCESS_16M -> FT2 2M -> FT1 2M\n".as_ptr());
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_probe_recovery(
    path: *const c_char,
    with_stop: i32,
    killed: i32,
) -> i32 {
    unsafe { retained_owner_probe(path, with_stop, killed, false) }
}

unsafe fn retained_owner_probe(
    path: *const c_char,
    with_stop: i32,
    killed: i32,
    schedule: bool,
) -> i32 {
    use crate::{
        pl_objects::sle_io_context,
        pl_receipts::{
            sle_io_retained_dispose, sle_io_retained_fetch, sle_io_retained_ordinary_valid,
        },
        pl_session::sle_io_caps_bound,
    };
    unsafe {
        let mut b = a::sle_io_backend {
            selected: 1,
            event_selected: 1,
            retained: 1,
            ..Default::default()
        };
        let mut caps = a::slio_caps::default();
        let mut stop = a::slio_stop::default();
        let mut held = a::slio_result::default();
        let mut start = a::pl_io_phy_start2 {
            epoch: mono_ns(),
            seed: 77,
            link: a::PL_IO_PHY_LINK_CONNECT,
            lid: 0x66a275,
            crc_init: 0x123456,
            ..Default::default()
        };
        let flags = (os::O_RDWR | os::O_CLOEXEC | os::O_NOFOLLOW) as i32;
        let mut fd = os::open(path, flags);
        if fd < 0 {
            return -errno();
        }
        macro_rules! require {
            ($condition:expr, $step:expr, $error:expr) => {
                if !$condition {
                    return recovery_fail(fd, $step.as_ptr(), $error);
                }
            };
        }
        macro_rules! check {
            ($call:expr, $step:expr) => {
                let e = $call;
                require!(e == 0, $step, e);
            };
        }
        let mut discovery = a::sle_io_backend::default();
        check!(
            recovery_caps(fd, &mut discovery, &mut caps),
            c"initial_caps"
        );
        require!(
            sle_io_caps_bound(&caps) == 0,
            c"existing_binding_requires_recovery",
            -(a::EBUSY as i32)
        );
        require!(
            os::ioctl(fd, a::IOC_PL_IO_STOP) == 0
                && os::ioctl(fd, a::IOC_PL_IO_PHY_START2, &mut start) == 0,
            c"start2",
            -errno()
        );
        let tx = a::pl_io_phy_tx_load {
            epoch: start.epoch,
            flags: a::PL_IO_PHY_TX_CONNECT,
            lid: start.lid,
            crc_init: start.crc_init,
            ..Default::default()
        };
        if schedule {
            check!(
                crate::pl_objects::sle_io_bind(fd, &mut b, &tx),
                c"schedule_bind"
            );
            check!(
                slot_status(fd, &b, Some(0)).err().unwrap_or(0),
                c"select_initial"
            );
            check!(await_slot(fd, &b, 0), c"confirm_initial");
        }
        check!(sle_io_context(fd, &mut b, &tx), c"bind_context");
        let mut revents = poll_events(fd, 0);
        os::printf(c"recovery poll idle=%#x\n".as_ptr(), revents);
        require!(revents == 0, c"poll_idle", PROTO);
        b.next_id += 1;
        let mut object = FrameObject {
            frame: a::slio_frame {
                h: sle_io_header(
                    &mut b,
                    a::SLIO_FRAME,
                    size_of::<FrameObject>() as u32,
                    b.next_id,
                ),
                context_ref: a::slio_ref {
                    id: b.context.to_le(),
                    generation: 1u32.to_le(),
                    kind: (a::SLIO_CONTEXT as u16).to_le(),
                    ..Default::default()
                },
                data_offset: (size_of::<a::slio_frame>() as u32).to_le(),
                data_bytes: 8u32.to_le(),
                wire_bytes: 8u32.to_le(),
                storage_bytes: 8u32.to_le(),
                direction: (a::SLIO_TX as u16).to_le(),
                representation: a::SLIO_TX_PLAIN.to_le(),
                packet_class: (a::SLIO_LL_DATA as u16).to_le(),
                ..Default::default()
            },
            payload: [0x5a; 8],
        };
        let mut x = a::slio_xfer {
            size: size_of::<a::slio_xfer>() as u32,
            abi_major: a::SLIO_ABI_MAJOR as _,
            abi_minor: a::SLIO_ABI_MINOR_RETAINED as _,
            buffer_bytes: size_of::<FrameObject>() as u32,
            user_address: (&raw mut object) as u64,
            ..Default::default()
        };
        require!(
            os::ioctl(fd, a::IOC_SLE_IO_EXEC, &mut x) == 0,
            c"frame_exec",
            -errno()
        );
        require!(
            x.returned_bytes == 0,
            c"frame_rejected",
            -(a::ECANCELED as i32)
        );
        let poll_errors = (os::POLLERR | os::POLLHUP | os::POLLNVAL) as i32;
        revents = poll_events(fd, 0);
        os::printf(c"recovery poll pending=%#x\n".as_ptr(), revents);
        require!(
            revents >= 0 && revents & poll_errors == 0,
            c"poll_pending",
            PROTO
        );
        revents = poll_events(fd, 100);
        os::printf(c"recovery poll settled=%#x\n".as_ptr(), revents);
        require!(
            revents >= 0 && revents & os::POLLIN as i32 != 0 && revents & poll_errors == 0,
            c"poll_settled",
            PROTO
        );
        let pending = a::SLIO_SCHEDULE_SUPPORTED
            | a::SLIO_SCHEDULE_BOUND
            | a::SLIO_SCHEDULE_PENDING
            | (5 << 12);
        if schedule {
            check!(
                pinned_slot(fd, &b, Some(5), pending),
                c"submit_while_pinned"
            );
            check!(pinned_slot(fd, &b, None, pending), c"pending_old_result");
            os::printf(
                c"schedule old=0 target=5 pending=%#x frame=%llu\n".as_ptr(),
                pending,
                b.next_id,
            );
        }
        let mut q = sle_io_retained_control(&mut b, a::SLIO_QUERY_COMMAND, a::slio_ref::default());
        q.argument = object.frame.h.command_id;
        let e = sle_io_retained_fetch_request(
            fd,
            &q,
            (&raw mut held).cast(),
            size_of::<a::slio_result>() as u32,
        );
        require!(
            e >= 0
                && sle_io_retained_ordinary_valid(
                    &held,
                    &object.frame.h,
                    &object.frame.context_ref,
                    e as u32
                ) != 0,
            c"query_command",
            if e < 0 { e } else { PROTO }
        );
        let target = a::slio_ref {
            id: held.result_id,
            kind: (a::SLIO_RESULT as u16).to_le(),
            ..Default::default()
        };
        check!(
            fetch_stability(
                fd,
                &mut b,
                a::SLIO_FETCH_RESULT,
                target,
                (&raw const held).cast(),
                size_of::<a::slio_result>() as u32
            ),
            c"result_stability"
        );
        if schedule {
            check!(pinned_slot(fd, &b, None, pending), c"pending_after_fetch");
            check!(
                sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, target),
                c"ack_old"
            );
            check!(pinned_slot(fd, &b, None, pending), c"pending_after_ack");
            let frame_id = u64::from_le(object.frame.h.object_id);
            check!(
                crate::pl_session::sle_io_release_object(fd, &mut b, a::SLIO_FRAME, frame_id),
                c"release_old_frame"
            );
            check!(pinned_slot(fd, &b, None, pending), c"pending_old_context");
            let context_id = b.context;
            check!(
                crate::pl_session::sle_io_release_object(fd, &mut b, a::SLIO_CONTEXT, context_id),
                c"release_old_context"
            );
            check!(await_slot(fd, &b, 5), c"confirm_target");
            os::printf(c"schedule old RESULT=%llu checked twice, ACKed; FRAME=%llu and CONTEXT=%llu released\n".as_ptr(),
                u64::from_le(held.result_id),frame_id,context_id);
            check!(
                slot_status(fd, &b, Some(0)).err().unwrap_or(0),
                c"select_original"
            );
            check!(await_slot(fd, &b, 0), c"confirm_restored");
            check!(sle_io_end(fd, &mut b), c"end_session");
            let rc = crate::pl_probe_objects::stop_close(fd);
            if rc == 0 {
                os::printf(c"PASS Linux RETAINED slot schedule\n".as_ptr());
            }
            return rc;
        }
        for request in [
            a::IOC_PL_IO_PHY_READ,
            a::IOC_PL_IO_PHY_READ2,
            a::IOC_PL_IO_PHY_POLL,
        ] {
            require!(
                os::ioctl(fd, request, ptr::null_mut::<c_void>()) == -1
                    && errno() == a::EOPNOTSUPP as i32,
                c"legacy_exclusion",
                PROTO
            );
        }
        if with_stop != 0 {
            check!(recovery_stop(fd, &mut b, &mut stop), c"stop_and_replay");
        }
        // Do not ACK or END_SESSION before the real last-close/kill.
        let e = recovery_owner_exit(fd, killed);
        if e != 0 {
            return e;
        }
        fd = os::open(path, flags);
        if fd < 0 {
            return -errno();
        }
        check!(recovery_caps(fd, &mut b, &mut caps), c"recovery_caps");
        os::printf(
            c"recovery caps session=%llu bound_valid=%08x profile_gen=%u\n".as_ptr(),
            u64::from_le(caps.h.session_id),
            u32::from_le(caps.bound_valid),
            u32::from_le(caps.h.profile_gen),
        );
        require!(
            sle_io_caps_bound(&caps) != 0
                && u64::from_le(caps.h.session_id) == b.session
                && u64::from_le(caps.h.epoch) == b.epoch
                && u32::from_le(caps.h.profile_gen) == b.profile_gen,
            c"recovery_not_detected",
            PROTO
        );
        revents = poll_events(fd, 0);
        os::printf(c"recovery poll reopened=%#x\n".as_ptr(), revents);
        require!(
            revents >= 0 && revents & os::POLLIN as i32 != 0 && revents & poll_errors == 0,
            c"poll_reopened",
            PROTO
        );
        let mut snapshot = a::slio_recovery::default();
        check!(
            recovery_snapshot(fd, &mut b, &mut snapshot),
            c"recovery_snapshot"
        );
        let stop_target = a::slio_ref {
            id: stop.h.command_id,
            generation: 1u32.to_le(),
            kind: (a::SLIO_STOP as u16).to_le(),
            ..Default::default()
        };
        let empty_frames = [a::slio_ref::default(); 2];
        let empty_stop = a::slio_ref::default();
        require!(
            equal(&snapshot.frames, &empty_frames)
                && u32::from_le(snapshot.flags) == 2
                && equal(
                    &snapshot.stop,
                    if with_stop != 0 {
                        &stop_target
                    } else {
                        &empty_stop
                    }
                ),
            c"recovery_retained_identities",
            PROTO
        );
        check!(
            fetch_stability(
                fd,
                &mut b,
                a::SLIO_FETCH_RESULT,
                target,
                (&raw const held).cast(),
                size_of::<a::slio_result>() as u32
            ),
            c"reopened_result_stability"
        );
        if with_stop != 0 {
            check!(
                fetch_stability(
                    fd,
                    &mut b,
                    a::SLIO_FETCH_STOP,
                    stop_target,
                    (&raw const stop).cast(),
                    size_of::<a::slio_stop>() as u32
                ),
                c"reopened_stop_stability"
            );
        }
        let mut again = a::slio_result::default();
        let e = sle_io_retained_fetch(
            fd,
            &mut b,
            a::SLIO_FETCH_RESULT,
            target,
            (&raw mut again).cast(),
            size_of::<a::slio_result>() as u32,
        );
        require!(
            e == size_of::<a::slio_result>() as i32 && equal(&held, &again),
            c"fetch_identical",
            if e < 0 { e } else { PROTO }
        );
        again = a::slio_result::default();
        let e = sle_io_retained_fetch(
            fd,
            &mut b,
            a::SLIO_FETCH_RESULT,
            a::slio_ref {
                kind: (a::SLIO_RESULT as u16).to_le(),
                ..Default::default()
            },
            (&raw mut again).cast(),
            size_of::<a::slio_result>() as u32,
        );
        require!(
            e == size_of::<a::slio_result>() as i32 && equal(&held, &again),
            c"fetch_oldest_identical",
            if e < 0 { e } else { PROTO }
        );
        let mut mode = a::slio_mode {
            size: size_of::<a::slio_mode>() as u32,
            mode: a::SLIO_IO_MODE_RETAINED,
            ..Default::default()
        };
        require!(
            os::ioctl(fd, a::IOC_SLE_IO_MODE, &mut mode) != 0 && errno() == a::EPERM as i32,
            c"mode_not_refused",
            PROTO
        );
        let e = sle_io_end(fd, &mut b);
        require!(
            e == -(a::EBUSY as i32),
            c"early_end_session",
            if e != 0 { e } else { PROTO }
        );
        check!(
            sle_io_retained_dispose(fd, &mut b, a::SLIO_ACK_RESULT, target),
            c"ack"
        );
        if with_stop != 0 {
            let e = sle_io_end(fd, &mut b);
            require!(
                e == -(a::EBUSY as i32),
                c"unconsumed_stop_blocks_end",
                if e != 0 { e } else { PROTO }
            );
            check!(
                sle_io_retained_dispose(fd, &mut b, a::SLIO_CONSUME_STOP, stop_target),
                c"consume_stop"
            );
        }
        revents = poll_events(fd, 0);
        os::printf(c"recovery poll disposed=%#x\n".as_ptr(), revents);
        require!(revents == 0, c"poll_disposed", PROTO);
        check!(sle_io_end(fd, &mut b), c"end_session");
        if os::close(fd) != 0 {
            return -errno();
        }
        fd = os::open(path, flags);
        if fd < 0 {
            return -errno();
        }
        let mut e = recovery_caps(fd, &mut b, &mut caps);
        require!(
            e == 0 && sle_io_caps_bound(&caps) == 0,
            c"ordinary_reopen",
            if e != 0 { e } else { PROTO }
        );
        if with_stop != 0 && killed == 0 {
            check!(keyed_stop_check(fd).err().unwrap_or(0), c"keyed_stop");
        }
        e = if os::ioctl(fd, a::IOC_PL_IO_STOP) != 0 {
            -errno()
        } else {
            0
        };
        if os::close(fd) != 0 && e == 0 {
            e = -errno();
        }
        os::printf(
            c"recovery check result=%d stop=%d killed=%d (finite real-ioctl checks, no EVENT)\n"
                .as_ptr(),
            e,
            with_stop,
            killed,
        );
        e
    }
}
