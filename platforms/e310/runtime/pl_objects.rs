// SPDX-License-Identifier: AGPL-3.0-only

//! OBJECTS binding, FRAME ownership and the one-way security handoff.
use sle_crypto::{engine_abi as e, pl_abi as a, runtime_abi as os};

use crate::pl_owner::{connection_for_context, sle_io_connection_commit};
use crate::pl_radio::cmd;
use crate::pl_receipts::sle_io_transfer;
use crate::pl_security::{self, SecError, SecHandle, SecResult};
use crate::pl_session::{sle_io_caps, sle_io_release_object};
use crate::pl_transport_event::{header, object_ref};

const INVALID: i32 = -(a::EINVAL as i32);
const BUSY: i32 = -(a::EBUSY as i32);
const STALE: i32 = -(a::ESTALE as i32);
const PROTO: i32 = -(a::EPROTO as i32);
const UNSUPPORTED: i32 = -(a::EOPNOTSUPP as i32);
const OVERFLOW: i32 = -(a::EOVERFLOW as i32);

unsafe extern "C" {
    fn sle_pl_mirror_install(connection: u64);
}

fn check(rc: i32) -> Result<(), i32> {
    if rc == 0 { Ok(()) } else { Err(rc) }
}

unsafe fn exec<T>(fd: i32, value: &mut T, b: *mut a::sle_io_backend) -> i32 {
    unsafe {
        sle_io_transfer(
            fd,
            a::IOC_SLE_IO_EXEC,
            (value as *mut T).cast(),
            size_of::<T>() as u32,
            b,
        )
    }
}

fn mode(b: &a::sle_io_backend) -> u32 {
    if b.tx_lmac != 0 {
        a::SLIO_IO_MODE_LMAC_BIDIRECTIONAL
    } else if b.rx_lmac != 0 {
        a::SLIO_IO_MODE_LMAC_RX
    } else {
        a::SLIO_IO_MODE_RETAINED
    }
}

unsafe fn bind(fd: i32, b: *mut a::sle_io_backend, tx: &a::pl_io_phy_tx_load) -> Result<(), i32> {
    unsafe {
        if ((*b).rx_lmac != 0 && ((*b).retained == 0 || (*b).event_selected == 0))
            || ((*b).event_selected != 0 && (*b).selected == 0)
        {
            return Err(INVALID);
        }
        if (*b).event_pending != 0 {
            return Err(BUSY);
        }
        if (*b).selected == 0 || ((*b).event_selected != 0 && (*b).retained == 0) {
            return Err(UNSUPPORTED);
        }
        if tx.length > 2047 || tx.flags & !(a::PL_IO_PHY_TX_CONNECT | a::PL_IO_PHY_TX_CRC32) != 0 {
            return Err(INVALID);
        }
        if (*b).command > u64::MAX - 8 || (*b).next_id > u64::MAX - 2 {
            return Err(OVERFLOW);
        }
        if (*b).session == 0 {
            let selected_mode = mode(&*b);
            let phy = (*b).phy_profile.max(1);
            if (*b).event_selected != 0 {
                let mut request = a::slio_mode {
                    size: size_of::<a::slio_mode>() as u32,
                    mode: selected_mode,
                    ..Default::default()
                };
                check(cmd(fd, a::IOC_SLE_IO_MODE, &mut request))?;
            }
            let mut caps = a::slio_caps::default();
            check(sle_io_caps(fd, &mut caps, b))?;
            if u16::from_le(caps.tx_candidates) != 2
                || u32::from_le(caps.max_object_bytes) != 2208
                || ((*b).retained != 0
                    && (u32::from_le(caps.selected_mode) != selected_mode
                        || u16::from_le(caps.event_slots) != 1
                        || u16::from_le(caps.rx_results) != 4
                        || u16::from_le(caps.rx_slots) != 4))
            {
                return Err(UNSUPPORTED);
            }
            (*b).session = u64::from_le(caps.h.session_id);
            (*b).epoch = tx.epoch;
            let mut request = a::slio_control {
                h: header(&mut *b, a::SLIO_CONTROL, size_of::<a::slio_control>(), 0),
                opcode: a::SLIO_BIND_PROFILE.to_le(),
                op_flags: a::SLIO_MODE_ACTIVE.to_le(),
                argument: u64::from(phy).to_le(),
                ..Default::default()
            };
            let rc = exec(fd, &mut request, b);
            if rc != 0 {
                (*b).session = 0;
                return Err(rc);
            }
            check(sle_io_caps(fd, &mut caps, b))?;
            (*b).profile_gen = u32::from_le(caps.h.profile_gen);
            if u32::from_le(caps.profile_id) != phy
                || (*b).profile_gen == 0
                || u64::from_le(caps.h.epoch) != tx.epoch
            {
                return Err(PROTO);
            }
        }
        if (*b).epoch != tx.epoch {
            return Err(STALE);
        }
        Ok(())
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_bind(
    fd: i32,
    b: *mut a::sle_io_backend,
    tx: *const a::pl_io_phy_tx_load,
) -> i32 {
    unsafe { bind(fd, b, &*tx).err().unwrap_or(0) }
}

pub(super) fn context_object(
    b: &mut a::sle_io_backend,
    tx: &a::pl_io_phy_tx_load,
    id: u64,
    connection: u64,
) -> a::slio_context {
    let crc = if tx.flags & a::PL_IO_PHY_TX_CRC32 != 0 {
        a::SLIO_CRC32
    } else {
        a::SLIO_CRC24
    } as u8;
    let sample_scale = b.sample_scale.max(1);
    let ft2 = b.phy_profile >> 8 != 0;
    let rx_lmac = b.rx_lmac != 0;
    let tx_lmac = b.tx_lmac != 0;
    let event = b.event_selected != 0;
    let rx_wire = if rx_lmac || b.resident_lmac != 0 {
        255u16
    } else {
        2047
    };
    let tx_wire = if tx_lmac && b.role == a::SLIO_ROLE_T && b.extended_tx_wire != 0 {
        b.extended_tx_wire
    } else if tx_lmac || b.resident_lmac != 0 {
        255u16
    } else if rx_lmac {
        0
    } else {
        2047
    };
    a::slio_context {
        h: header(b, a::SLIO_CONTEXT, size_of::<a::slio_context>(), id),
        connection_id: connection.to_le(),
        last_event: u64::MAX.to_le(),
        mode: (a::SLIO_MODE_ACTIVE as u16).to_le(),
        role: (if b.role != 0 { b.role } else { a::SLIO_ROLE_G } as u16).to_le(),
        phy_profile: b.phy_profile.max(1).to_le(),
        rx_lid: tx.lid.to_le(),
        tx_lid: tx.lid.to_le(),
        rx_crc_init: tx.crc_init.to_le(),
        tx_crc_init: tx.crc_init.to_le(),
        rx_crc: crc,
        tx_crc: crc,
        initial_sn: b.initial_sn,
        initial_nesn: b.initial_nesn,
        max_rx_wire: rx_wire.to_le(),
        max_tx_wire: tx_wire.to_le(),
        max_rx_plain: rx_wire.to_le(),
        max_tx_plain: tx_wire.to_le(),
        ifs_samples: if ft2 {
            2000
        } else if event {
            b.ifs_samples * sample_scale
        } else {
            0
        }
        .to_le(),
        slot_samples: if event {
            b.slot_samples * sample_scale
        } else {
            0
        }
        .to_le(),
        max_rx_age_samples: if event { b.max_rx_age_samples } else { 0 }.to_le(),
        context_flags: a::SLIO_NEW_CONNECTION.to_le(),
        ..Default::default()
    }
}

unsafe fn context(
    fd: i32,
    b: *mut a::sle_io_backend,
    tx: &a::pl_io_phy_tx_load,
) -> Result<(), i32> {
    unsafe {
        bind(fd, b, tx)?;
        let crc32 = u32::from(tx.flags & a::PL_IO_PHY_TX_CRC32 != 0);
        if (*b).context != 0 && ((*b).lid, (*b).crc, (*b).crc32) != (tx.lid, tx.crc_init, crc32) {
            if (*b).security.id != 0 {
                return Err(UNSUPPORTED);
            }
            if (*b).previous != 0 {
                check(sle_io_release_object(fd, b, a::SLIO_FRAME, (*b).previous))?;
            }
            (*b).previous = 0;
            check(sle_io_release_object(fd, b, a::SLIO_CONTEXT, (*b).context))?;
            (*b).context = 0;
        }
        if (*b).context == 0 {
            let connection = connection_for_context(&*b)?;
            (*b).next_id += 1;
            let id = (*b).next_id;
            let mut c = context_object(&mut *b, tx, id, connection);
            let rx_counter = (*b).initial_rx_counter;
            let tx_counter = (*b).initial_tx_counter;
            if (rx_counter | tx_counter) != 0 {
                c.h.bytes = (size_of::<a::slio_context_resume>() as u32).to_le();
                let mut resume = a::slio_context_resume {
                    context: c,
                    rx_counter: rx_counter.to_le(),
                    tx_counter: tx_counter.to_le(),
                };
                check(exec(fd, &mut resume, b))?;
                (*b).initial_rx_counter = 0;
                (*b).initial_tx_counter = 0;
            } else {
                check(exec(fd, &mut c, b))?;
            }
            (*b).context = id;
            sle_io_connection_commit(b, connection);
            if (*b).tx_lmac != 0 && (*b).resident_lmac == 0 {
                sle_pl_mirror_install(connection);
            }
            (*b).lid = tx.lid;
            (*b).crc = tx.crc_init;
            (*b).crc32 = crc32;
        }
        Ok(())
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_context(
    fd: i32,
    b: *mut a::sle_io_backend,
    tx: *const a::pl_io_phy_tx_load,
) -> i32 {
    unsafe { context(fd, b, &*tx).err().unwrap_or(0) }
}

unsafe fn release_frame(fd: i32, b: *mut a::sle_io_backend, id: *mut u64) -> Result<(), i32> {
    unsafe {
        if *id != 0 {
            check(sle_io_release_object(fd, b, a::SLIO_FRAME, *id))?;
            *id = 0;
        }
        Ok(())
    }
}

unsafe fn drain_security_frames(
    fd: i32,
    b: *mut a::sle_io_backend,
    retain_start: bool,
) -> Result<(), i32> {
    unsafe {
        let start_held = retain_start
            && (*b).lmac_type == e::SLE_PTYPE_CTRL
            && (*b).lmac_length == 3
            && (&(*b).lmac_payload)[..3] == [6, 0, 0];
        if (*b).context == 0
            || (*b).owner.connection == 0
            || (*b).event_pending != 0
            || (*b).security.id != 0
            || ((*b).lmac_current != 0 && !start_held)
        {
            return Err(BUSY);
        }
        release_frame(fd, b, &raw mut (*b).lmac_retired)?;
        release_frame(fd, b, &raw mut (*b).lmac_empty)?;
        (*b).previous = 0;
        Ok(())
    }
}

pub(crate) unsafe fn sle_io_activate_sec_handle(
    fd: i32,
    b: *mut a::sle_io_backend,
    handle: SecHandle,
    context: &[u8; 28],
    retain_start: bool,
) -> SecResult<()> {
    unsafe {
        let slot = pl_security::slot_status(fd, &*b, None)
            .and_then(pl_security::active_slot)
            .map_err(SecError::Io)?;
        if handle.slot() != slot {
            return Err(SecError::Io(STALE));
        }
        drain_security_frames(fd, b, retain_start).map_err(SecError::Io)?;
        pl_security::sec_derive_sk(fd, handle, context)?;
        (*b).security = object_ref(handle.raw(), a::SLIO_SECURITY);
        sle_io_connection_commit(b, (*b).owner.connection);
        Ok(())
    }
}

#[repr(C)]
struct Frame {
    f: a::slio_frame,
    payload: [u8; 2048],
}

const _: () = assert!(core::mem::offset_of!(Frame, payload) == 160);

unsafe fn put_frame(
    fd: i32,
    b: *mut a::sle_io_backend,
    tx: &a::pl_io_phy_tx_load,
) -> Result<u64, i32> {
    unsafe {
        let n = tx.length;
        if n > 2047 {
            return Err(INVALID);
        }
        let Some(id) = (*b)
            .next_id
            .checked_add(1)
            .filter(|_| (*b).command != u64::MAX)
        else {
            return Err(OVERFLOW);
        };
        (*b).next_id = id;
        let storage = (n + 7) & !7;
        let bytes = 160 + storage;
        let connect = tx.flags & a::PL_IO_PHY_TX_CONNECT != 0;
        let kind = if !connect {
            a::SLIO_A1
        } else if n == 0 {
            a::SLIO_EMPTY_A2
        } else if tx.rawinfo & 3 != 0 {
            a::SLIO_LL_DATA
        } else {
            a::SLIO_LL_CONTROL
        };
        let mut object = Frame {
            f: a::slio_frame {
                security_ref: (*b).security,
                h: header(&mut *b, a::SLIO_FRAME, bytes as usize, id),
                context_ref: object_ref((*b).context, a::SLIO_CONTEXT),
                data_offset: 160u32.to_le(),
                data_bytes: n.to_le(),
                wire_bytes: (n + if (*b).security.id != 0 && n != 0 {
                    4
                } else {
                    0
                })
                .to_le(),
                storage_bytes: storage.to_le(),
                direction: (a::SLIO_TX as u16).to_le(),
                representation: a::SLIO_TX_PLAIN.to_le(),
                packet_class: (kind as u16).to_le(),
                a1_type: if connect {
                    0
                } else {
                    (tx.rawinfo & 7) | ((tx.rawinfo >> 3 & 7) << 8)
                }
                .to_le(),
                ..Default::default()
            },
            payload: [0; 2048],
        };
        object.payload[..n as usize].copy_from_slice(&tx.payload[..n as usize]);
        let rc = sle_io_transfer(fd, a::IOC_SLE_IO_EXEC, (&raw mut object).cast(), bytes, b);
        os::explicit_bzero((&raw mut object).cast(), size_of::<Frame>() as _);
        check(rc)?;
        Ok(id)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_put_frame(
    fd: i32,
    b: *mut a::sle_io_backend,
    tx: *const a::pl_io_phy_tx_load,
    stored: *mut u64,
) -> i32 {
    unsafe {
        match put_frame(fd, b, &*tx) {
            Ok(id) => {
                stored.write(id);
                0
            }
            Err(e) => e,
        }
    }
}

fn tx_plain_limit(b: &a::sle_io_backend, kind: u32) -> usize {
    if b.security.id == 0 {
        255
    } else if kind == e::SLE_PTYPE_DATA
        && b.role == a::SLIO_ROLE_T
        && b.phy_profile == a::SLIO_PHY_FT2_4M
        && b.extended_tx_wire == a::SLIO_FT2_TX_MAX_WIRE as u16
    {
        a::SLIO_FT2_TX_MAX_PLAIN as usize
    } else {
        251
    }
}

/// Validate the selected pair and release only the already acknowledged
/// FRAME. The caller may wait for the pin change before starting CCM.
pub(super) unsafe fn prepare_lmac_bank(
    r: &mut a::sle_radio_pl_io,
    current: Option<&[u8]>,
    queued: &[u8],
) -> Result<bool, i32> {
    let b = &mut r.io_backend;
    if r.running == 0
        || r.connection_format != 1
        || r.connection_bw != 2
        || !r.retained.fatal.is_null()
        || r.retained.queued != 0
        || b.selected == 0
        || b.event_selected == 0
        || b.event_pending != 0
        || b.tx_lmac == 0
        || b.retained == 0
        || b.lmac_next != 0
        || queued.is_empty()
        || queued.len() > tx_plain_limit(b, e::SLE_PTYPE_DATA)
        || b.security.id == 0
        || b.context == 0
        || b.epoch != r.epoch
        || b.owner.connection == 0
        || b.owner.secure == 0
        || (b.session, b.epoch, b.profile_gen)
            != (b.owner.session, b.owner.epoch, b.owner.profile_gen)
    {
        return Ok(false);
    }
    if let Some(data) = current {
        if b.lmac_current == 0
            || b.lmac_type != e::SLE_PTYPE_DATA
            || b.lmac_length as usize != data.len()
            || b.lmac_payload.get(..data.len()) != Some(data)
        {
            return Ok(false);
        }
    } else if b.lmac_current != 0 || b.lmac_empty == 0 {
        return Ok(false);
    }
    unsafe { release_frame(r.fd, b, &raw mut b.lmac_retired)? };
    Ok(true)
}

/// Stage the validated DATA object under the same exclusive owner.
/// event_submit still binds the context and verifies both payloads.
pub(super) unsafe fn preload_lmac_data(
    r: &mut a::sle_radio_pl_io,
    primary: bool,
    queued: &[u8],
) -> Result<u64, i32> {
    let b = &mut r.io_backend;
    let mut tx = a::pl_io_phy_tx_load {
        flags: a::PL_IO_PHY_TX_CONNECT,
        ..Default::default()
    };
    unsafe {
        if !primary {
            load_lmac_next(r.fd, b, &tx, queued)?;
            return Ok(b.lmac_next);
        }
        // The empty ACK branch remains resident. Install only the DATA
        // object in the free bank. EVENT still owns selection and binding.
        tx.length = queued.len() as u32;
        tx.rawinfo = e::SLE_PTYPE_DATA | (tx.length << 9);
        tx.payload[..queued.len()].copy_from_slice(queued);
        let result = ensure_lmac_current(r.fd, b, &tx);
        os::explicit_bzero(tx.payload.as_mut_ptr().cast(), queued.len() as _);
        result?;
        Ok(b.lmac_current)
    }
}

pub(super) unsafe fn load_lmac_next(
    fd: i32,
    b: *mut a::sle_io_backend,
    tx: &a::pl_io_phy_tx_load,
    next: &[u8],
) -> Result<(), i32> {
    unsafe {
        let n = next.len();
        if n == 0
            || n > tx_plain_limit(&*b, e::SLE_PTYPE_DATA)
            || (*b).lmac_current == 0
            || (*b).security.id == 0
        {
            return Err(INVALID);
        }
        if (*b).lmac_next != 0 {
            return if (*b).lmac_next_length as usize == n && (&(*b).lmac_next_payload)[..n] == *next
            {
                Ok(())
            } else {
                Err(STALE)
            };
        }
        let mut offer = a::pl_io_phy_tx_load {
            length: n as u32,
            rawinfo: e::SLE_PTYPE_DATA | ((n as u32) << 9),
            ..*tx
        };
        offer.payload[..n].copy_from_slice(next);
        release_frame(fd, b, &raw mut (*b).lmac_empty)?;
        let id = put_frame(fd, b, &offer);
        os::explicit_bzero(offer.payload.as_mut_ptr().cast(), n as _);
        (*b).lmac_next = id?;
        (*b).lmac_next_length = n as u32;
        (&mut (*b).lmac_next_payload)[..n].copy_from_slice(next);
        Ok(())
    }
}

unsafe fn ensure_lmac_current(
    fd: i32,
    b: &mut a::sle_io_backend,
    tx: &a::pl_io_phy_tx_load,
) -> Result<(), i32> {
    let n = tx.length as usize;
    let ptype = tx.rawinfo & 3;
    if b.lmac_current == 0 {
        b.lmac_current = unsafe { put_frame(fd, b, tx)? };
        b.lmac_length = tx.length;
        b.lmac_type = ptype;
        b.lmac_payload[..n].copy_from_slice(&tx.payload[..n]);
    } else if b.lmac_length != tx.length
        || b.lmac_type != ptype
        || b.lmac_payload[..n] != tx.payload[..n]
    {
        return Err(STALE);
    }
    Ok(())
}

unsafe fn load(fd: i32, b: *mut a::sle_io_backend, tx: &a::pl_io_phy_tx_load) -> Result<(), i32> {
    unsafe {
        if (*b).event_selected == 0 || (*b).selected == 0 {
            return Err(UNSUPPORTED);
        }
        context(fd, b, tx)?;
        if (*b).tx_lmac != 0 {
            let n = tx.length as usize;
            if n > tx_plain_limit(&*b, tx.rawinfo & 3) {
                return Err(-(a::EMSGSIZE as i32));
            }
            release_frame(fd, b, &raw mut (*b).lmac_retired)?;
            if n != 0 {
                ensure_lmac_current(fd, &mut *b, tx)?;
            }
            (*b).previous = if (*b).lmac_current != 0 {
                (*b).lmac_current
            } else {
                ensure_lmac_empty(fd, b, tx)?;
                (*b).lmac_empty
            };
            return Ok(());
        }
        let previous = (*b).previous;
        let id = put_frame(fd, b, tx)?;
        (*b).previous = id;
        if previous != 0 {
            check(sle_io_release_object(fd, b, a::SLIO_FRAME, previous))?;
        }
        Ok(())
    }
}

pub(super) unsafe fn ensure_lmac_empty(
    fd: i32,
    b: *mut a::sle_io_backend,
    tx: &a::pl_io_phy_tx_load,
) -> Result<(), i32> {
    unsafe {
        if (*b).lmac_empty == 0 {
            let empty = a::pl_io_phy_tx_load {
                length: 0,
                rawinfo: 4,
                ..*tx
            };
            (*b).lmac_empty = put_frame(fd, b, &empty)?;
        }
        Ok(())
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_io_load(
    fd: i32,
    b: *mut a::sle_io_backend,
    tx: *const a::pl_io_phy_tx_load,
) -> i32 {
    unsafe { load(fd, b, &*tx).err().unwrap_or(0) }
}
