// SPDX-License-Identifier: AGPL-3.0-only

//! PS connection ownership at the driver CONTEXT transaction boundary.
use sle_controller::ownership::{Binding, ConnectionOwner};
use sle_crypto::pl_abi as a;

fn binding(b: &a::sle_io_backend) -> Binding {
    Binding {
        session: b.session,
        epoch: b.epoch,
        profile_gen: b.profile_gen,
    }
}

pub(super) fn connection_for_context(b: &a::sle_io_backend) -> Result<u64, i32> {
    // An SEC handle is committed onto the existing context by hardware.
    if b.security.id != 0 {
        return Err(-(a::ESTALE as i32));
    }
    let old = b.owner;
    if b.resident_lmac != 0 && old.connection == 0 {
        let id = b.next_id.checked_add(1).ok_or(-(a::EOVERFLOW as i32))?;
        // Epoch is shared across slots. Include the session-wide CONTEXT ID.
        return Ok(b.epoch.wrapping_add(id).max(1));
    }
    let owner = ConnectionOwner {
        connection: old.connection,
        session: old.session,
        epoch: old.epoch,
        profile_gen: old.profile_gen,
        secure: old.secure,
    };
    owner.prepare(binding(b)).ok_or(-(a::ESTALE as i32))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_connection_commit(b: *mut a::sle_io_backend, connection: u64) {
    unsafe {
        let b = &mut *b;
        let owner = ConnectionOwner::confirmed(binding(b), connection, b.security.id != 0);
        b.owner = a::sle_io_connection_owner {
            connection: owner.connection,
            session: owner.session,
            epoch: owner.epoch,
            profile_gen: owner.profile_gen,
            secure: owner.secure,
        };
    }
}
