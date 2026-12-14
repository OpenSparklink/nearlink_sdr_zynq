// SPDX-License-Identifier: AGPL-3.0-only

//! Binding discovery and the authoritative END_SESSION fence.
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::pl_receipts::sle_io_transfer;
use crate::pl_transport_event::{header, object_ref};

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_caps(
    fd: i32,
    caps: *mut a::slio_caps,
    b: *mut a::sle_io_backend,
) -> i32 {
    unsafe {
        let bytes = size_of::<a::slio_caps>() as u32;
        caps.write(a::slio_caps {
            h: a::slio_header {
                kind: (a::SLIO_CAPS as u16).to_le(),
                schema: (a::SLIO_SCHEMA as u16).to_le(),
                bytes: bytes.to_le(),
                ..Default::default()
            },
            ..Default::default()
        });
        let rc = sle_io_transfer(fd, a::IOC_SLE_IO_INFO, caps.cast(), bytes, b);
        if rc == 0 {
            (*b).extended_tx_wire =
                if u32::from_le((*caps).implemented[0]) & (1 << a::SLIO_CAP_EXTENDED_LENGTH) != 0
                    && u16::from_le((*caps).max_tx_wire) == a::SLIO_FT2_TX_MAX_WIRE as u16
                    && u16::from_le((*caps).max_tx_plain) == a::SLIO_FT2_TX_MAX_PLAIN as u16
                {
                    a::SLIO_FT2_TX_MAX_WIRE as u16
                } else {
                    0
                };
            (*b).event_rx_seed = i32::from(
                u32::from_le((*caps).implemented[0]) & (1 << a::SLIO_CAP_EVENT_RX_SEED) != 0,
            );
            (*b).cached_reply_capable = u8::from(
                (*b).extended_tx_wire != 0
                    && u32::from_le((*caps).implemented[0]) & (1 << a::SLIO_CAP_FT2_CACHED_REPLY)
                        != 0,
            );
        }
        rc
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_caps_bound(caps: *const a::slio_caps) -> i32 {
    unsafe { i32::from((*caps).profile_id != 0) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_end(fd: i32, b: *mut a::sle_io_backend) -> i32 {
    unsafe {
        if (*b).session == 0 {
            return 0;
        }
        if (*b).command == u64::MAX {
            return -(a::EOVERFLOW as i32);
        }
        let bytes = size_of::<a::slio_control>();
        let mut c = a::slio_control {
            h: header(&mut *b, a::SLIO_CONTROL, bytes, 0),
            opcode: a::SLIO_END_SESSION.to_le(),
            ..Default::default()
        };
        let rc = sle_io_transfer(fd, a::IOC_SLE_IO_EXEC, (&raw mut c).cast(), bytes as u32, b);
        if rc != 0 {
            return rc;
        }
        let b = &mut *b;
        b.session = 0;
        b.epoch = 0;
        b.command = 0;
        b.next_id = 0;
        b.context = 0;
        b.previous = 0;
        b.radio_command = 0;
        b.lmac_current = 0;
        b.lmac_next = 0;
        b.lmac_next_length = 0;
        b.lmac_empty = 0;
        b.lmac_retired = 0;
        b.lmac_sequence = 0;
        b.lmac_event = 0;
        b.lmac_valid = 0;
        b.initial_sn = 0;
        b.initial_nesn = 0;
        b.initial_rx_counter = 0;
        b.initial_tx_counter = 0;
        os::explicit_bzero(
            b.lmac_payload.as_mut_ptr().cast(),
            b.lmac_payload.len() as _,
        );
        os::explicit_bzero(
            b.lmac_next_payload.as_mut_ptr().cast(),
            b.lmac_next_payload.len() as _,
        );
        b.security = Default::default();
        b.owner = Default::default();
        b.profile_gen = 0;
        b.extended_tx_wire = 0;
        b.cached_reply_capable = 0;
        b.cached_reply_active = 0;
        b.event_pending = 0;
        b.event_id = 0;
        b.event_command = 0;
        if b.retained != 0 {
            b.terminal = Default::default();
            b.disposal = Default::default();
        }
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_release_object(
    fd: i32,
    b: *mut a::sle_io_backend,
    kind: u32,
    id: u64,
) -> i32 {
    unsafe {
        let bytes = size_of::<a::slio_control>();
        let mut c = a::slio_control {
            h: header(&mut *b, a::SLIO_CONTROL, bytes, id),
            opcode: a::SLIO_RELEASE_OBJECT.to_le(),
            target: object_ref(id, kind),
            ..Default::default()
        };
        let rc = sle_io_transfer(fd, a::IOC_SLE_IO_EXEC, (&raw mut c).cast(), bytes as u32, b);
        if (*b).retained != 0 && rc == -(a::ESTALE as i32) {
            (*b).release_identity += 1;
        }
        rc
    }
}
