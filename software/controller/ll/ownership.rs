// SPDX-License-Identifier: AGPL-3.0-only

//! The PS owns the identity of the active connection; PL owns its live state
//! until END_SESSION. The installed hardware exposes one active owner.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ConnectionOwner {
    pub connection: u64,
    pub session: u64,
    pub epoch: u64,
    pub profile_gen: u32,
    pub secure: u32,
}

#[derive(Clone, Copy)]
pub struct Binding {
    pub session: u64,
    pub epoch: u64,
    pub profile_gen: u32,
}

impl ConnectionOwner {
    /// Select the owner carried by CONTEXT. Installing an immutable object
    /// does not publish ownership until its driver receipt has been accepted.
    pub fn prepare(self, binding: Binding) -> Option<u64> {
        if binding.session == 0 || binding.epoch == 0 || binding.profile_gen == 0 {
            return None;
        }
        if self.connection != 0
            && (self.connection != binding.epoch
                || self.session != binding.session
                || self.epoch != binding.epoch
                || self.profile_gen != binding.profile_gen
                || self.secure != 0)
        {
            return None;
        }
        Some(binding.epoch)
    }

    pub fn confirmed(binding: Binding, connection: u64, secure: bool) -> Self {
        Self {
            connection,
            session: binding.session,
            epoch: binding.epoch,
            profile_gen: binding.profile_gen,
            secure: u32::from(secure),
        }
    }
}
