// SPDX-License-Identifier: AGPL-3.0-only

//! Explicit handle-based PL pairing operations. Probe before starting a pairing.
use core::num::NonZeroU64;

use sle_crypto::{pl_abi as a, runtime_abi as os};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SecError {
    Io(i32),
    Rejected(u32),
}

pub type SecResult<T> = Result<T, SecError>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SecHandle {
    slot: u32,
    id: NonZeroU64,
}

impl SecHandle {
    pub fn slot(self) -> u32 {
        self.slot
    }

    pub fn raw(self) -> u64 {
        self.id.get()
    }

    #[cfg(test)]
    pub(crate) fn for_test(slot: u32, id: u64) -> Self {
        assert!(slot < a::SLIO_SEC_SLOTS);
        Self {
            slot,
            id: NonZeroU64::new(id).unwrap(),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum SecOperation {
    NonceConfirm = a::SLIO_SEC_OP_NONCE,
    AuthCheck = a::SLIO_SEC_OP_AUTH,
    NumericComparison = a::SLIO_SEC_OP_NUMERIC,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SecConfirmation {
    Mac([u8; 16]),
    Number(u32),
}

impl SecOperation {
    fn lengths(self) -> (usize, usize) {
        match self {
            Self::NonceConfirm => (144, 16),
            Self::AuthCheck => (53, 16),
            Self::NumericComparison => (96, 4),
        }
    }
}

const INVALID: SecError = SecError::Io(-(a::EINVAL as i32));
const PROTOCOL: SecError = SecError::Io(-(a::EPROTO as i32));

pub fn sec_caps(fd: i32) -> SecResult<a::slio_sec_caps> {
    let mut caps = a::slio_sec_caps::default();
    ioctl(fd, a::IOC_SLE_IO_SEC_CAPS, &mut caps).map_err(SecError::Io)?;
    if caps.abi != a::SLIO_SEC_ABI || caps.slots != a::SLIO_SEC_SLOTS || caps.reserved != 0 {
        return Err(PROTOCOL);
    }
    Ok(caps)
}

fn ioctl<T>(fd: i32, request: core::ffi::c_ulong, arg: &mut T) -> Result<(), i32> {
    if unsafe { os::ioctl(fd, request, arg as *mut T) } == 0 {
        Ok(())
    } else {
        Err(-unsafe { *os::__errno_location() })
    }
}

pub(crate) fn slot_status(fd: i32, b: &a::sle_io_backend, select: Option<u32>) -> Result<u32, i32> {
    let mut request = a::slio_schedule {
        size: size_of::<a::slio_schedule>() as u32,
        operation: if select.is_some() {
            a::SLIO_SCHEDULE_SELECT
        } else {
            a::SLIO_SCHEDULE_QUERY
        },
        slot: select.unwrap_or(0),
        session_id: b.session,
        epoch: b.epoch,
        profile_gen: b.profile_gen,
        ..Default::default()
    };
    ioctl(fd, a::IOC_SLE_IO_SCHEDULE, &mut request)?;
    Ok(request.status)
}

pub(crate) fn active_slot(status: u32) -> Result<u32, i32> {
    if status & a::SLIO_SCHEDULE_PENDING != 0 {
        return Err(-(a::EBUSY as i32));
    }
    let slot = (status >> 4) & 7;
    let flags = status & !a::SLIO_SCHEDULE_RESIDENT_SECURITY;
    // A single connection may use the reset slot without an explicit SELECT.
    if flags == a::SLIO_SCHEDULE_SUPPORTED
        || flags == a::SLIO_SCHEDULE_SUPPORTED | a::SLIO_SCHEDULE_BOUND | (slot << 4) | (slot << 12)
    {
        Ok(slot)
    } else {
        Err(-(a::ESTALE as i32))
    }
}

fn request(
    command: u32,
    slot: u32,
    handle: u64,
    operation: u32,
    input: &[u8],
    expected: &[u8],
) -> SecResult<a::slio_sec_op> {
    let mut op = a::slio_sec_op::default();
    if slot >= a::SLIO_SEC_SLOTS || input.len() + expected.len() > op.request.input.len() {
        return Err(INVALID);
    }
    op.request.abi = a::SLIO_SEC_ABI;
    op.request.command = command;
    op.request.slot = slot;
    op.request.handle = handle;
    op.request.operation = operation;
    op.request.length = (input.len() + expected.len()) as u32;
    op.request.input[..input.len()].copy_from_slice(input);
    op.request.input[input.len()..input.len() + expected.len()].copy_from_slice(expected);
    Ok(op)
}

fn response(
    result: a::slio_sec_result,
    allocation: bool,
    length: usize,
) -> SecResult<a::slio_sec_result> {
    if result.code != a::SLIO_SEC_OK {
        if result.code > a::SLIO_SEC_REVOKED
            || result.handle != 0
            || result.length != 0
            || result.public_output.iter().any(|&byte| byte != 0)
        {
            return Err(PROTOCOL);
        }
        return Err(SecError::Rejected(result.code));
    }
    if (result.handle != 0) != allocation
        || result.length as usize != length
        || result.public_output[length..].iter().any(|&byte| byte != 0)
    {
        return Err(PROTOCOL);
    }
    Ok(result)
}

fn submit(
    fd: i32,
    op: &mut a::slio_sec_op,
    allocation: bool,
    length: usize,
) -> SecResult<a::slio_sec_result> {
    let result = ioctl(fd, a::IOC_SLE_IO_SEC_OP, op);
    unsafe {
        os::explicit_bzero(
            op.request.input.as_mut_ptr().cast(),
            op.request.input.len() as _,
        );
    }
    result.map_err(SecError::Io)?;
    response(op.result, allocation, length)
}

fn allocate(fd: i32, op: &mut a::slio_sec_op, length: usize) -> SecResult<(SecHandle, [u8; 64])> {
    let result = submit(fd, op, true, length)?;
    let id = NonZeroU64::new(result.handle).ok_or(PROTOCOL)?;
    Ok((
        SecHandle {
            slot: op.request.slot,
            id,
        },
        result.public_output,
    ))
}

pub fn sec_keygen(fd: i32, slot: u32) -> SecResult<(SecHandle, [u8; 64])> {
    let mut op = request(a::SLIO_SEC_KEYGEN, slot, 0, 0, &[], &[])?;
    allocate(fd, &mut op, 64)
}

fn slot_request(
    command: u32,
    handle: SecHandle,
    operation: u32,
    input: &[u8],
    expected: &[u8],
) -> SecResult<a::slio_sec_op> {
    request(
        command,
        handle.slot,
        handle.id.get(),
        operation,
        input,
        expected,
    )
}

pub fn sec_ecdh(fd: i32, handle: SecHandle, peer_public: &[u8; 64]) -> SecResult<()> {
    let mut op = slot_request(a::SLIO_SEC_ECDH, handle, 0, peer_public, &[])?;
    submit(fd, &mut op, false, 0).map(|_| ())
}

/// The PL owns a single P-256 engine. Keep the operation scoped to its
/// immutable slot until the matching completion has been consumed.
pub(crate) struct PendingP256 {
    op: a::slio_sec_op,
}

impl PendingP256 {
    pub fn start(fd: i32, slot: u32, ecdh: Option<(SecHandle, &[u8; 64])>) -> SecResult<Self> {
        let mut op = match ecdh {
            Some((h, peer)) if h.slot() == slot => {
                slot_request(a::SLIO_SEC_ECDH, h, a::SLIO_SEC_OP_BEGIN, peer, &[])?
            }
            Some(_) => return Err(INVALID),
            None => request(a::SLIO_SEC_KEYGEN, slot, 0, a::SLIO_SEC_OP_BEGIN, &[], &[])?,
        };
        match ioctl(fd, a::IOC_SLE_IO_SEC_OP, &mut op) {
            Err(rc) if rc == -libc::EINPROGRESS => {
                op.request.operation = a::SLIO_SEC_OP_COLLECT;
                Ok(Self { op })
            }
            Err(rc) => Err(SecError::Io(rc)),
            Ok(()) => Err(PROTOCOL),
        }
    }
    pub fn slot(&self) -> u32 {
        self.op.request.slot
    }
    pub fn collect(&mut self, fd: i32) -> SecResult<Option<(SecHandle, [u8; 64])>> {
        if self.op.request.command == a::SLIO_SEC_KEYGEN {
            allocate(fd, &mut self.op, 64).map(Some)
        } else {
            submit(fd, &mut self.op, false, 0).map(|_| None)
        }
    }
}

pub fn sec_confirm(
    fd: i32,
    handle: SecHandle,
    operation: SecOperation,
    input: &[u8],
) -> SecResult<SecConfirmation> {
    let mut op = confirmation_request(handle, operation, input, None)?;
    let (_, length) = operation.lengths();
    let out = submit(fd, &mut op, false, length)?.public_output;
    Ok(match operation {
        SecOperation::NonceConfirm | SecOperation::AuthCheck => {
            SecConfirmation::Mac(out[..16].try_into().unwrap())
        }
        SecOperation::NumericComparison => {
            SecConfirmation::Number(u32::from_le_bytes(out[..4].try_into().unwrap()))
        }
    })
}

fn confirmation_request(
    handle: SecHandle,
    operation: SecOperation,
    input: &[u8],
    expected: Option<&[u8]>,
) -> SecResult<a::slio_sec_op> {
    let (input_length, output_length) = operation.lengths();
    if input.len() != input_length || expected.is_some_and(|value| value.len() != output_length) {
        return Err(INVALID);
    }
    let command = if expected.is_some() {
        a::SLIO_SEC_CHECK
    } else {
        a::SLIO_SEC_CONFIRM
    };
    slot_request(
        command,
        handle,
        operation as u32,
        input,
        expected.unwrap_or(&[]),
    )
}

pub fn sec_check(
    fd: i32,
    handle: SecHandle,
    operation: SecOperation,
    input: &[u8],
    expected: &[u8],
) -> SecResult<()> {
    let mut op = confirmation_request(handle, operation, input, Some(expected))?;
    submit(fd, &mut op, false, 0).map(|_| ())
}

pub fn sec_derive_ltk(fd: i32, handle: SecHandle, context: &[u8; 44]) -> SecResult<()> {
    let mut op = slot_request(a::SLIO_SEC_DERIVE_LTK, handle, 0, context, &[])?;
    submit(fd, &mut op, false, 0).map(|_| ())
}

/// Call after the pairing policy checks and the plaintext handoff boundary.
pub fn sec_derive_sk(fd: i32, handle: SecHandle, context: &[u8; 28]) -> SecResult<()> {
    let mut op = slot_request(a::SLIO_SEC_DERIVE_SK, handle, 0, context, &[])?;
    submit(fd, &mut op, false, 0).map(|_| ())
}

pub fn sec_revoke(fd: i32, handle: SecHandle) -> SecResult<()> {
    let mut op = slot_request(a::SLIO_SEC_REVOKE, handle, 0, &[], &[])?;
    submit(fd, &mut op, false, 0).map(|_| ())
}

pub fn sec_scrub_all(fd: i32) -> SecResult<()> {
    let mut op = request(a::SLIO_SEC_SCRUB_ALL, 0, 0, 0, &[], &[])?;
    submit(fd, &mut op, false, 0).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::mem::{offset_of, size_of};

    #[test]
    fn layout_matches_uapi() {
        assert_eq!(size_of::<a::slio_sec_caps>(), 16);
        assert_eq!(size_of::<a::slio_sec_request>(), 192);
        assert_eq!(offset_of!(a::slio_sec_request, input), 32);
        assert_eq!(size_of::<a::slio_sec_result>(), 80);
        assert_eq!(offset_of!(a::slio_sec_result, public_output), 16);
        assert_eq!(offset_of!(a::slio_sec_op, result), 192);
        assert_eq!(size_of::<a::slio_sec_op>(), 272);
        assert_eq!(a::IOC_SLE_IO_SEC_CAPS, 0x8010534c);
        assert_eq!(a::IOC_SLE_IO_SEC_OP, 0xc110534d);
    }

    #[test]
    fn validates_slot_and_confirmation_lengths() {
        assert_eq!(sec_keygen(-1, 8).unwrap_err(), INVALID);
        let handle = SecHandle {
            slot: 7,
            id: NonZeroU64::new(1).unwrap(),
        };
        for (operation, input, expected) in [
            (SecOperation::NonceConfirm, 144, 16),
            (SecOperation::AuthCheck, 53, 16),
            (SecOperation::NumericComparison, 96, 4),
        ] {
            assert_eq!(
                sec_confirm(-1, handle, operation, &[0; 144][..input - 1]),
                Err(INVALID)
            );
            assert_eq!(
                sec_check(-1, handle, operation, &[0; 144][..input], &[]),
                Err(INVALID)
            );
            let check = confirmation_request(
                handle,
                operation,
                &[0x12; 144][..input],
                Some(&[0x34; 16][..expected]),
            )
            .unwrap();
            assert_eq!(check.request.length as usize, input + expected);
            assert_eq!(
                &check.request.input[input..input + expected],
                &[0x34; 16][..expected]
            );
        }
    }

    #[test]
    fn cleared_input_and_handle_only_responses() {
        let mut op = request(a::SLIO_SEC_ECDH, 0, 1, 0, &[0xa5; 64], &[]).unwrap();
        assert_eq!(op.result.public_output, [0; 64]);
        assert!(matches!(submit(-1, &mut op, true, 0), Err(SecError::Io(_))));
        assert_eq!(op.request.input, [0; 160]);
        let mut out = a::slio_sec_result {
            handle: 42,
            ..Default::default()
        };
        assert!(response(out, true, 0).is_ok());
        assert_eq!(response(out, false, 0).err(), Some(PROTOCOL));
        out.handle = 0;
        assert!(response(out, false, 0).is_ok());
        out.public_output[0] = 0xa5;
        assert_eq!(response(out, false, 0).err(), Some(PROTOCOL));
        out.code = a::SLIO_SEC_MISMATCH;
        assert_eq!(response(out, false, 0).err(), Some(PROTOCOL));
        out.public_output[0] = 0;
        assert_eq!(
            response(out, false, 0).err(),
            Some(SecError::Rejected(a::SLIO_SEC_MISMATCH))
        );
    }
}
