// SPDX-License-Identifier: AGPL-3.0-only

//! Two-peer access, resident slot ownership and event scheduling.
use sle_controller::{
    clock::BASE_SLOT_NS,
    profile::TxIndication,
    schedule::{Calendar, Connection, Overhead, PlannedEvent, Refusal},
};

use sle_crypto::{pl_abi as pl, pl_terminal_abi as terminal};

use crate::pl_security;
#[cfg(test)]
#[path = "pl_terminal_dual_tests.rs"]
mod pl_terminal_dual_tests;
pub(super) use live::{destroy, run};

const ACCESS_SLOT: u8 = 2;
const US: i64 = 1000;
const AUX_MIN: i64 = 20_000 * US;
const RSP_MIN: i64 = 12_500 * US;
// Sample-domain reservations include the access event drain.
const TX_RETIRE: i64 = 2500 * US;
const PRIMARY_STEP: i64 = 14 * BASE_SLOT_NS;
const TRAIN: i64 = 2 * PRIMARY_STEP;
const AUX_RETIRE: i64 = 5500 * US;
// The 45 ms E310 run needed 918.75 us from grant end to redispatch.
// Reserve ten 125 us slots, including RX drain, polling and PS service.
const CONNECTION_RETIRE_NS: i64 = 10 * BASE_SLOT_NS;
const AUX_SHIFTS_US: [i64; 8] = [6_000, 10_000, 4_000, 13_000, 8_000, 2_000, 15_000, 0];

#[derive(Clone, Copy)]
struct Peer {
    addr: [u8; 6],
    lid: u32,
    crc: u32,
}

impl Peer {
    fn conflicts(self, other: Self) -> bool {
        self.addr == other.addr || (self.lid == other.lid && self.crc == other.crc)
    }
}

struct Links {
    calendar: Calendar,
    peers: [Option<Peer>; 2],
    next_id: u64,
    overhead: Overhead,
}

impl Links {
    fn new(overhead: Overhead) -> Self {
        Self {
            calendar: Calendar::new(),
            peers: [None; 2],
            next_id: 1,
            overhead,
        }
    }

    fn vacant(&self) -> Option<u8> {
        self.peers.iter().position(Option::is_none).map(|i| i as u8)
    }

    fn candidate<'a>(
        &self,
        slot: u8,
        peer: Peer,
        anchor_ns: i64,
        profile: &'a TxIndication,
    ) -> Result<Connection<'a>, Refusal> {
        if self.peers.iter().flatten().any(|p| p.conflicts(peer)) {
            return Err(Refusal::Identity);
        }
        let conn = Connection {
            id: self.next_id,
            slot,
            anchor_sync_ns: anchor_ns,
            indication: profile,
            overhead: self.overhead,
        };
        self.calendar.can_admit(conn)?;
        Ok(conn)
    }

    fn admit(&mut self, conn: Connection<'_>, peer: Peer) -> Result<(), Refusal> {
        self.calendar.admit(conn)?;
        self.peers[usize::from(conn.slot)] = Some(peer);
        self.next_id += 1;
        Ok(())
    }

    fn drop_slot(&mut self, slot: u8) {
        self.calendar.remove_slot(slot);
        self.peers[usize::from(slot)] = None;
    }
}

fn access_response(
    peer: Peer,
    profile: &TxIndication,
    refusal: Option<&Refusal>,
) -> Option<sle_controller::access::ResponseInfo> {
    let reason = match refusal {
        None => 0,
        // A valid request that cannot be served locally must get a response
        // (GB/T 46803.2, 6.1.3 and table 10).
        Some(_) => 2,
    };
    Some(sle_controller::access_policy::connection_response(
        peer.addr,
        profile.first_bw,
        profile.first_frame_type,
        profile.first_pilot,
        reason,
    ))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct AccessWindow {
    start_ns: i64,
    sync_ns: i64,
    end_ns: i64,
}

#[derive(Clone, Copy)]
struct AccessPlan {
    primary: AccessWindow,
    auxiliary: AccessWindow,
    response: AccessWindow,
}

impl AccessPlan {
    fn find(
        calendar: &Calendar,
        now: i64,
        limit: i64,
        lead: i64,
        aux_shift_ns: i64,
    ) -> Result<Option<Self>, Refusal> {
        if limit - now < lead + AUX_MIN + RSP_MIN + TX_RETIRE {
            return Ok(None);
        }
        let window = |start: i64, end: i64, after: i64, grid: i64, origin: i64, shift_ns: i64| {
            if start >= end {
                return Ok(None);
            }
            // Allow one grid step for rounding the on-air timestamp up.
            let min_dur = lead + after + grid - 1;
            let gap = calendar.next_gap(start, min_dur, end)?;
            Ok::<_, Refusal>(gap.map(|gap| {
                let slack = gap.end_ns - gap.start_ns - min_dur;
                let shift = if shift_ns > 0 {
                    shift_ns.clamp(0, (slack - 1_000 * US).max(0))
                } else {
                    0
                };
                let early = gap.start_ns + shift + lead;
                // The reserved grid margin also covers rounding after the shift.
                let sync_ns = early + (origin - early).rem_euclid(grid);
                AccessWindow {
                    start_ns: sync_ns - lead,
                    sync_ns,
                    end_ns: sync_ns + after,
                }
            }))
        };
        let Some(primary) = window(now, limit, TRAIN + TX_RETIRE, US, 0, 0)? else {
            return Ok(None);
        };
        let aux_start = primary.sync_ns + AUX_MIN - lead;
        // Keep the request receiver on the AUX channel through turnaround.
        // A distant gap for the response would change the advertised offset.
        let aux = |tail| {
            window(
                aux_start,
                limit,
                tail,
                BASE_SLOT_NS,
                primary.sync_ns,
                aux_shift_ns,
            )
        };
        // Do not silently consume the requested phase shift as extra RX
        // residence. It is what separates colliding first-event anchors.
        let min_group = lead + RSP_MIN + TX_RETIRE + BASE_SLOT_NS - 1 + aux_shift_ns;
        let group =
            if aux_start < limit && calendar.next_gap(aux_start, min_group, limit)?.is_some() {
                aux(RSP_MIN + TX_RETIRE)?
            } else {
                None
            };
        let (auxiliary, response) = if let Some(mut group) = group {
            let sync_ns = group.sync_ns + RSP_MIN;
            let response = AccessWindow {
                start_ns: sync_ns - 1500 * US,
                sync_ns,
                end_ns: group.end_ns,
            };
            group.end_ns = response.start_ns;
            (group, response)
        } else {
            // Short periods can fit separate reservations for peers supporting
            // a flexible response offset.
            let Some(secondary) = aux(AUX_RETIRE)? else {
                return Ok(None);
            };
            let Some(response) = window(
                secondary.sync_ns + RSP_MIN - lead,
                limit,
                TX_RETIRE,
                US,
                secondary.sync_ns,
                0,
            )?
            else {
                return Ok(None);
            };
            (secondary, response)
        };
        let plan = Self {
            primary,
            auxiliary,
            response,
        };
        Ok(
            (plan.aux_offset() <= 4095 && plan.response_offset_us() <= i64::from(u16::MAX))
                .then_some(plan),
        )
    }

    fn aux_offset(self) -> i64 {
        (self.auxiliary.sync_ns - self.primary.sync_ns) / BASE_SLOT_NS
    }

    fn response_offset_us(self) -> i64 {
        (self.response.sync_ns - self.auxiliary.sync_ns) / US
    }
}

enum Task {
    Event(PlannedEvent),
    Access,
}

fn next_task(
    calendar: &Calendar,
    now: i64,
    access: Option<AccessWindow>,
) -> Result<Option<Task>, Refusal> {
    let event = calendar.next_event(now)?;
    Ok(match (event, access) {
        (Some(e), Some(a)) if a.end_ns <= e.dispatch_ns => Some(Task::Access),
        (Some(e), _) => Some(Task::Event(e)),
        (None, Some(_)) => Some(Task::Access),
        (None, None) => None,
    })
}

/// Bank the slot-owned PS view. Session/epoch, transport IDs, pending
/// transaction and retention accounting remain on the shared executor.
fn exchange_objects(active: &mut pl::sle_io_backend, saved: &mut pl::sle_io_backend) {
    macro_rules! swap {
        ($($field:ident),+ $(,)?) => {$(
            core::mem::swap(&mut active.$field, &mut saved.$field);
        )+};
    }
    swap!(
        context,
        previous,
        lid,
        crc,
        crc32,
        security,
        owner,
        lmac_current,
        lmac_next,
        lmac_next_length,
        lmac_next_payload,
        lmac_empty,
        lmac_retired,
        lmac_sequence,
        lmac_event,
        lmac_length,
        lmac_type,
        lmac_payload,
        lmac_bits,
        lmac_ack,
        lmac_valid,
        initial_sn,
        initial_nesn,
        initial_rx_counter,
        initial_tx_counter,
        ifs_samples,
        slot_samples,
    );
}

// The event helpers receive the leading app pointer. Its runtime, RNG callback,
// queued LL payloads and opaque handle stay at a fixed address across SELECT.
#[repr(C)]
#[derive(Default)]
pub struct Pairing {
    pub app: terminal::pl_t_app,
    pub slot: u32,
    pub handle: Option<pl_security::SecHandle>,
}

/// Only dual-peer event callbacks receive an app embedded in Pairing.
pub(crate) unsafe fn handle(p: *mut terminal::pl_t_app) -> *mut Option<pl_security::SecHandle> {
    unsafe { &raw mut (*p.cast::<Pairing>()).handle }
}

impl Pairing {
    fn revoke(
        &mut self,
        b: &mut pl::sle_io_backend,
        retire: impl FnOnce(pl_security::SecHandle) -> Result<(), i32>,
    ) -> Result<(), i32> {
        self.validate(b)?;
        if self.handle.is_some() && b.context == 0 {
            return Err(-(pl::ESTALE as i32));
        }
        if let Some(handle) = self.handle.take() {
            retire(handle)?;
            // REVOKE retires the driver's entire slot, including CONTEXT and FRAME.
            exchange_objects(b, &mut Default::default());
        }
        Ok(())
    }

    fn validate(&self, b: &pl::sle_io_backend) -> Result<(), i32> {
        if self.slot >= pl::SLIO_SEC_SLOTS
            || self.app.context_slot != self.slot
            || self.handle.is_some_and(|h| h.slot() != self.slot)
            || (b.security.id != 0
                && self.handle.map(|h| h.raw()) != Some(u64::from_le(b.security.id)))
        {
            return Err(-(pl::ESTALE as i32));
        }
        Ok(())
    }
}

// The RNG callback references pairing.rng_fd and queued frames reference pair_tx.
// Switch references so both stores stay at their original addresses.
pub struct PeerSlot<'a> {
    pub pairing: &'a mut Pairing,
    pub objects: pl::sle_io_backend,
}

impl<'a> PeerSlot<'a> {
    fn exchange_confirmed(
        &mut self,
        b: &mut pl::sle_io_backend,
        current: &mut &'a mut Pairing,
        status: u32,
    ) -> Result<(), i32> {
        let selected = pl_security::active_slot(status)?;
        if status & pl::SLIO_SCHEDULE_BOUND == 0 || selected != self.pairing.slot {
            return Err(-(pl::ESTALE as i32));
        }
        exchange_objects(b, &mut self.objects);
        core::mem::swap(current, &mut self.pairing);
        Ok(())
    }

    /// Keep the outgoing state intact until SELECT has committed. While pending,
    /// the caller must poll again before submitting any work on the executor.
    pub fn select(
        &mut self,
        fd: i32,
        b: &mut pl::sle_io_backend,
        current: &mut &'a mut Pairing,
    ) -> Result<(), i32> {
        current.validate(b)?;
        self.pairing.validate(&self.objects)?;
        if b.event_pending != 0 || current.slot == self.pairing.slot {
            return Err(-(pl::EBUSY as i32));
        }
        let target = self.pairing.slot;
        let mut status = pl_security::slot_status(fd, b, None)?;
        if status & pl::SLIO_SCHEDULE_RESIDENT_SECURITY == 0 {
            return Err(-(pl::EOPNOTSUPP as i32));
        }
        if status & pl::SLIO_SCHEDULE_PENDING == 0
            && pl_security::active_slot(status)? == current.slot
        {
            status = pl_security::slot_status(fd, b, Some(target))?;
        }
        self.exchange_confirmed(b, current, status)
    }
}

fn retire_access_frame(
    b: &mut pl::sle_io_backend,
    release_frame: impl FnOnce(&mut pl::sle_io_backend, u64) -> Result<(), i32>,
) -> Result<(), i32> {
    // Access windows share one CONTEXT. The channel and seed change with the PHY
    // and EVENT; keeping the CONTEXT also keeps its resident connection owner.
    if b.previous != 0 {
        release_frame(b, b.previous)?;
        b.previous = 0;
    }
    Ok(())
}

fn end_plaintext_session(b: &pl::sle_io_backend, active_links: usize) -> bool {
    // An unacknowledged plaintext LMAC candidate cannot be released on its
    // own. END_SESSION retires it, but also affects every slot.
    active_links == 1 && b.security.id == 0 && b.lmac_current != 0
}

fn release_link_objects(
    b: &mut pl::sle_io_backend,
    mut release: impl FnMut(&mut pl::sle_io_backend, u32, u64) -> Result<(), i32>,
) -> Result<(), i32> {
    if b.security.id == 0 {
        let frames = [b.lmac_current, b.lmac_retired, b.lmac_empty, b.previous];
        for (i, &id) in frames.iter().enumerate() {
            if id != 0 && !frames[..i].contains(&id) {
                release(b, pl::SLIO_FRAME, id)?;
                for frame in [
                    &mut b.lmac_current,
                    &mut b.lmac_retired,
                    &mut b.lmac_empty,
                    &mut b.previous,
                ] {
                    if *frame == id {
                        *frame = 0;
                    }
                }
            }
        }
    }
    if b.context != 0 {
        release(b, pl::SLIO_CONTEXT, b.context)?;
        b.context = 0;
    }
    Ok(())
}

mod live {
    //! Single-radio executor. The LL, pairing and SSAP stores stay pinned per peer.
    use super::*;
    use crate::{
        iio::sle_iio_now_ns,
        pair_runtime::{terminal_runtime_bind, terminal_runtime_destroy, terminal_runtime_init_pl},
        pl_event::sle_radio_pl_io_event_submit,
        pl_objects::sle_io_bind,
        pl_radio::{reconfig_capable, reconfigure_radio},
        pl_retained::{sle_radio_pl_io_retained_finish, sle_radio_pl_io_retained_self},
        pl_security::{SecError, sec_revoke},
        pl_session::{sle_io_end, sle_io_release_object},
        pl_terminal_connection::{initialize_link, second_event},
        pl_terminal_event::pl_t_first_event,
        pl_terminal_radio::{
            build_adv, pl_t_fail, pl_t_live, pl_t_now, pl_t_pause_us, pl_t_read_frame, pl_t_tune,
            pl_t_wait_sample,
        },
        pl_terminal_service::{
            pl_t_on_sdu, pl_t_queue_pdu, pl_t_queue_sdu_fragment, pl_t_secure_pre_event,
            pl_t_terminal_poll,
        },
        pl_tx::sle_radio_pl_io_tx_samples,
        radio_core::radio_cal_observe,
    };
    use core::{ffi::CStr, mem::MaybeUninit, ptr};
    use sle_controller::clock::{ns_to_samples, samples_to_ns};
    use sle_crypto::{engine_abi as e, pl_terminal_abi as a, runtime_abi as os};

    const FS: u32 = e::RADIO_FS;
    const RETUNE_NS: i64 =
        (e::RADIO_ACCESS_RX_RETUNE_US + e::RADIO_ACCESS_TX_RETUNE_US) as i64 * US;
    const LID: u32 = 0xff_ffff;
    const CRC: u32 = 0x55_5555;
    const TIME: i32 = -(pl::ETIME as i32);
    const PROTO: i32 = -(pl::EPROTO as i32);
    const INTERRUPTED: i32 = -(pl::EINTR as i32);

    static mut PEERS: [MaybeUninit<Pairing>; 3] = [const { MaybeUninit::zeroed() }; 3];
    static mut LINK_STATE: [MaybeUninit<e::sle_link_t>; 2] = [const { MaybeUninit::zeroed() }; 2];

    macro_rules! checked {
        ($rc:expr $(,)?) => {{
            let rc = $rc;
            if rc != 0 {
                return Err(rc);
            }
        }};
    }

    #[derive(Clone, Copy)]
    struct Request {
        peer: Peer,
        profile: TxIndication,
        sample: i64,
    }

    #[derive(Clone, Copy)]
    enum Access {
        Primary(AccessPlan),
        Auxiliary(AccessPlan),
        Response(AccessPlan, Request),
    }

    impl Access {
        fn window(self) -> AccessWindow {
            match self {
                Self::Primary(p) => p.primary,
                Self::Auxiliary(p) => p.auxiliary,
                Self::Response(p, _) => p.response,
            }
        }
    }

    struct Live<'a> {
        app: *mut a::pl_t_app,
        opt: &'a a::pl_t_options,
        links: Links,
        current: &'a mut Pairing,
        parked: [PeerSlot<'a>; 2],
        access_cal: a::radio_cal,
        connection_cal: a::radio_cal,
        access: Option<Access>,
        next_adv_ns: i64,
        adv_attempt: usize,
        rate_cal_pending: [u8; 2],
        work: Option<(pl_security::PendingP256, u64, i64)>,
    }

    unsafe fn drain_radio(r: *mut pl::sle_radio_pl_io) -> Result<(), i32> {
        unsafe {
            checked!(sle_radio_pl_io_retained_finish(r));
            if (*r).io_backend.event_pending != 0
                || (*r).retained.queued != 0
                || !(*r).retained.fatal.is_null()
            {
                return Err(PROTO);
            }
            Ok(())
        }
    }

    fn sec_error(err: SecError) -> i32 {
        match err {
            SecError::Io(rc) => rc,
            SecError::Rejected(_) => PROTO,
        }
    }

    fn revoke(fd: i32, owner: &mut Pairing, b: &mut pl::sle_io_backend) -> Result<(), i32> {
        owner.revoke(b, |handle| sec_revoke(fd, handle).map_err(sec_error))
    }

    impl Live<'_> {
        fn peer(&mut self, slot: u8) -> &mut Pairing {
            let slot = u32::from(slot);
            if self.current.slot == slot {
                return self.current;
            }
            self.parked
                .iter_mut()
                .find(|s| s.pairing.slot == slot)
                .unwrap()
                .pairing
        }

        unsafe fn select(&mut self, slot: u8, deadline: i64) -> Result<(), i32> {
            unsafe {
                let r = (*self.app).r.cast::<pl::sle_radio_pl_io>();
                if self.current.slot == u32::from(slot) {
                    return Ok(());
                }
                drain_radio(r)?;
                let b = &mut (*r).io_backend;
                if self.current.slot == u32::from(ACCESS_SLOT) {
                    retire_access_frame(b, |b, id| {
                        checked!(sle_io_release_object((*r).fd, b, pl::SLIO_FRAME, id));
                        Ok(())
                    })?;
                }
                let target = self
                    .parked
                    .iter_mut()
                    .find(|s| s.pairing.slot == u32::from(slot))
                    .ok_or(PROTO)?;
                loop {
                    match target.select((*r).fd, b, &mut self.current) {
                        Err(rc) if rc == -(pl::EBUSY as i32) => {
                            if pl_t_live(self.app) == 0 {
                                return Err(INTERRUPTED);
                            }
                            if pl_t_now(self.app) >= deadline {
                                return Err(-(pl::ETIMEDOUT as i32));
                            }
                        }
                        other => break other?,
                    }
                }
                b.tx_lmac = i32::from(slot != ACCESS_SLOT);
                b.rx_lmac = b.tx_lmac;
                b.terminal = Default::default();
                Ok(())
            }
        }

        unsafe fn tune_phy(
            p: *mut a::pl_t_app,
            deadline: i64,
            mhz: i32,
            phy: pl::pl_io_phy_start2,
        ) -> Result<(), i32> {
            unsafe {
                let r = (*p).r.cast::<pl::sle_radio_pl_io>();
                if ((*r).phy_link, (*r).lid, (*r).crc_init) != (phy.link, phy.lid, phy.crc_init)
                    || ((*r).io_backend.event_rx_seed == 0
                        || phy.link == pl::PL_IO_PHY_ACCESS_16M
                        || phy.link == 0)
                        && (*r).phy_seed != phy.seed
                {
                    checked!(reconfigure_radio(
                        r,
                        phy.seed,
                        phy.link,
                        phy.lid,
                        phy.crc_init,
                        false
                    ));
                }
                checked!(pl_t_tune(p, 0, mhz));
                checked!(pl_t_tune(p, 1, mhz));
                if pl_t_now(p) > deadline {
                    os::printf(
                        c"dual_retune_late slot=%u connection=%llu mhz=%d deadline=%lld\n".as_ptr(),
                        (*p).context_slot,
                        (*p).connection_id,
                        mhz,
                        deadline,
                    );
                    return Err(TIME);
                }
                Ok(())
            }
        }

        unsafe fn init_runtime(&mut self, slot: u8) -> Result<(), i32> {
            unsafe {
                let p = ptr::from_mut(self.peer(slot)).cast::<a::pl_t_app>();
                p.write_bytes(0, 1);
                (*p).r = (*self.app).r;
                (*p).log = (*self.app).log;
                (*p).deadline_ns = (*self.app).deadline_ns;
                (*p).context_slot = u32::from(slot);
                // Only the calendar may commit an anchor shift for a resident peer.
                (*p).phy_anchor_frozen = 1;
                checked!(terminal_runtime_init_pl(
                    (*(*p).r).fd,
                    (&raw mut (*p).pairing).cast(),
                    self.opt.local.as_ptr()
                ));
                Ok(())
            }
        }

        // Only one peer can still be pairing: advertising resumes after the
        // survivor is encrypted. Keep servicing its EVENTs while P-256 runs.
        unsafe fn start_work(&mut self) -> Result<(), i32> {
            unsafe {
                let p = &mut self.current.app;
                let radio = &*p.r;
                if self.work.is_some() || radio.io_backend.context == 0 || p.valid == 0 {
                    return Ok(());
                }
                use sle_crypto::pairing_abi::terminal_pair_t_state_TERMINAL_T_WAIT_WORK as WAIT_WORK;
                let ecdh = match self.current.handle {
                    None => None,
                    Some(h) if p.pairing.pair.state == WAIT_WORK => {
                        Some((h, &p.pairing.pair.g_public))
                    }
                    Some(_) => return Ok(()),
                };
                let start = sle_iio_now_ns();
                let is_ecdh = ecdh.is_some();
                let job = pl_security::PendingP256::start(radio.fd, p.context_slot, ecdh)
                    .map_err(sec_error)?;
                self.work = Some((job, p.connection_id, start));
                a::pl_t_record(
                    p,
                    c"p256_begin".as_ptr(),
                    c",\"ecdh\":%d".as_ptr(),
                    i32::from(is_ecdh),
                );
                Ok(())
            }
        }

        unsafe fn collect_work(&mut self, closing: bool) -> Result<(), i32> {
            unsafe {
                let Some((job, connection, start)) = self.work.as_mut() else {
                    return Ok(());
                };
                let slot = job.slot() as u8;
                let id = *connection;
                let fd = (*(*self.app).r).fd;
                let result = loop {
                    match job.collect(fd) {
                        Err(SecError::Io(rc)) if rc == -libc::EAGAIN => {
                            if sle_iio_now_ns() - *start >= 100_000 * US {
                                return Err(-libc::ETIMEDOUT);
                            }
                            if !closing {
                                return Ok(());
                            }
                            libc::usleep(100);
                        }
                        v => break v.map_err(sec_error)?,
                    }
                };
                let elapsed = (sle_iio_now_ns() - *start) / US;
                self.work = None;
                let owner = self.peer(slot);
                let p = &mut owner.app;
                if p.connection_id != id || p.context_slot != u32::from(slot) {
                    return Err(-libc::ESTALE);
                }
                a::pl_t_record(
                    p,
                    c"p256_collect".as_ptr(),
                    c",\"ecdh\":%d,\"elapsed_us\":%lld".as_ptr(),
                    i32::from(result.is_none()),
                    elapsed,
                );
                if let Some((handle, public)) = result {
                    p.pairing.pair.public_le = public;
                    sle_crypto::crypto::wipe(&mut p.pairing.pair.private_be);
                    owner.handle = Some(handle);
                } else if !closing {
                    let mut security = crate::pl_terminal_main::pair_security(p);
                    security.ecdh = crate::pair_runtime::Ecdh::Complete;
                    checked!(crate::pair_runtime::terminal_runtime_poll_pl(
                        (&raw mut p.pairing).cast(),
                        (sle_iio_now_ns() / 1_000_000) as u64,
                        security
                    ));
                }
                Ok(())
            }
        }

        unsafe fn start(&mut self) -> Result<(), i32> {
            unsafe {
                let p = self.app;
                let r = (*p).r.cast::<pl::sle_radio_pl_io>();
                reconfig_capable((*r).fd)?;
                if pl_security::sec_caps((*r).fd)
                    .map_err(sec_error)?
                    .capabilities
                    & pl::SLIO_SEC_CAP_ASYNC_P256
                    == 0
                {
                    return Err(-libc::EOPNOTSUPP);
                }
                self.init_runtime(0)?;
                self.init_runtime(1)?;
                checked!(a::pl_t_calibrate(p));
                checked!(a::pl_t_advertise(p));
                (*p).tx_active = ptr::null_mut();
                (*p).context_slot = u32::from(ACCESS_SLOT);
                self.access_cal = (*p).cal;
                self.connection_cal = self.access_cal;
                // End only the bootstrap A1 binding. Keep its PHY clock and epoch.
                drain_radio(r)?;
                checked!(sle_io_end((*r).fd, &raw mut (*r).io_backend));
                self.bind()?;
                let profile = (&raw const (*p).txi).cast::<TxIndication>().read();
                self.admit(
                    0,
                    Request {
                        peer: Peer {
                            addr: (*p).peer,
                            lid: profile.first_lid,
                            crc: profile.first_crc_init & 0xffffff,
                        },
                        profile,
                        sample: (*p).request_sample,
                    },
                )
            }
        }

        unsafe fn bind(&mut self) -> Result<(), i32> {
            unsafe {
                let r = (*self.app).r.cast::<pl::sle_radio_pl_io>();
                let b = &mut (*r).io_backend;
                b.resident_lmac = 1;
                b.tx_lmac = 1;
                b.rx_lmac = 1;
                checked!(sle_io_bind(
                    (*r).fd,
                    b,
                    &pl::pl_io_phy_tx_load {
                        epoch: (*r).epoch,
                        flags: pl::PL_IO_PHY_TX_CONNECT,
                        ..Default::default()
                    }
                ));
                let target = self.current.slot;
                let mut status = pl_security::slot_status((*r).fd, b, None)?;
                if status & pl::SLIO_SCHEDULE_RESIDENT_SECURITY == 0 {
                    return Err(-(pl::EOPNOTSUPP as i32));
                }
                if status & pl::SLIO_SCHEDULE_BOUND == 0
                    || pl_security::active_slot(status)? != target
                {
                    status = pl_security::slot_status((*r).fd, b, Some(target))?;
                }
                let deadline = sle_iio_now_ns() + i64::from(self.opt.recover_us) * US;
                while status & pl::SLIO_SCHEDULE_PENDING != 0 {
                    if sle_iio_now_ns() >= deadline {
                        return Err(TIME);
                    }
                    status = pl_security::slot_status((*r).fd, b, None)?;
                }
                if status & pl::SLIO_SCHEDULE_BOUND == 0
                    || pl_security::active_slot(status)? != target
                {
                    return Err(PROTO);
                }
                Ok(())
            }
        }

        unsafe fn admit(&mut self, slot: u8, req: Request) -> Result<(), i32> {
            unsafe {
                let conn = self
                    .links
                    .candidate(slot, req.peer, samples_to_ns(req.sample, FS), &req.profile)
                    .map_err(|_| PROTO)?;
                let p = ptr::from_mut(self.peer(slot)).cast::<a::pl_t_app>();
                let link = (&raw mut LINK_STATE)
                    .cast::<e::sle_link_t>()
                    .add(usize::from(slot));
                (*p).connection_id = conn.id;
                (*p).link = link.cast();
                (*p).peer = req.peer.addr;
                (*p).request_sample = req.sample;
                crate::access::write_tx_indication((&raw mut (*p).txi).cast(), req.profile);
                let mut sched = e::sle_conn_sched_t::default();
                checked!(e::sle_conn_sched_init(
                    &mut sched,
                    conn.anchor_sync_ns,
                    (&raw const (*p).txi).cast()
                ));
                checked!(initialize_link(
                    link,
                    &sched,
                    &*(&raw const (*p).txi).cast()
                ));
                self.rate_cal_pending[usize::from(slot)] = u8::from(req.profile.first_bw != 0);
                (*p).peer_bound =
                    (ns_to_samples(i64::from(sched.period_slots) * sched.slot_ns, FS) / 2
                        - i64::from(a::PEER_WINDOW_US) * 4)
                        .max(i64::from(a::PEER_WINDOW_US) * 4);
                e::sle_sdu_rx_init((&raw mut (*p).sdu).cast(), e::SLE_SDU_MAX as usize);
                e::terminal_ssap_server_init((&raw mut (*p).ssap).cast(), 520);
                checked!(terminal_runtime_bind(
                    (&raw mut (*p).pairing).cast(),
                    req.peer.addr.as_ptr(),
                    sched.sync32
                ));
                (*p).pairing.pair.cfg.t_first = u8::from(req.profile.first_second == 0);
                let mut q = [0; e::SLE_CMTC_REQ_SDU_LEN as usize + 2];
                let mut len = 0;
                checked!(e::sle_cmtc_capability_request(
                    0,
                    q.as_mut_ptr().add(2),
                    q.len() - 2,
                    &mut len
                ));
                q[0] = ((len & 0x1f) << 3) as u8;
                q[1] = ((len >> 5) & 0x3f) as u8;
                checked!(pl_t_queue_pdu(p, q.as_ptr(), len + 2));
                self.links.admit(conn, req.peer).map_err(|_| PROTO)?;
                os::printf(
                    c"dual_connected slot=%u connection=%llu lid=%06x crc=%06x period_slots=%u\n"
                        .as_ptr(),
                    u32::from(slot),
                    conn.id,
                    req.peer.lid,
                    req.peer.crc,
                    u32::from(req.profile.group_period_slots),
                );
                os::fflush(os::stdout);
                Ok(())
            }
        }

        unsafe fn counters(owner: &Pairing, reason: &CStr) {
            unsafe {
                let p = &owner.app;
                let pairing = &p.pairing;
                let bound = if owner.handle.is_some() {
                    c"true"
                } else {
                    c"false"
                };
                os::printf(
                    c"dual_link slot=%u connection=%llu reason=%s pl_handle=%s events=%u valid=%u writes=%llu write_confirms=%llu notifications=%llu mic_ok=%llu mic_failed=%llu protected_tx_acked=%llu protected_rx=%llu\n".as_ptr(),
                    owner.slot, p.connection_id, reason.as_ptr(), bound.as_ptr(),
                    p.events, p.valid, p.ssap.writes, p.write_confirms, p.ssap.notifications,
                    pairing.mic_ok, pairing.mic_failed, pairing.protected_tx_acked, pairing.protected_rx,
                );
                os::fflush(os::stdout);
            }
        }

        unsafe fn drop_link(&mut self, slot: u8, reason: &CStr) -> Result<(), i32> {
            unsafe {
                let r = (*self.app).r.cast::<pl::sle_radio_pl_io>();
                drain_radio(r)?;
                let b = &mut (*r).io_backend;
                if self.current.slot != u32::from(slot) {
                    return Err(PROTO);
                }
                if self
                    .work
                    .as_ref()
                    .is_some_and(|(job, _, _)| job.slot() == u32::from(slot))
                {
                    self.collect_work(false)?;
                    if self.work.is_some() {
                        return Err(-libc::EBUSY);
                    }
                }
                Self::counters(self.current, reason);
                self.current.validate(b)?;
                if self.current.handle.is_some() {
                    revoke((*r).fd, self.current, b)?;
                } else if end_plaintext_session(b, self.links.calendar.active_count()) {
                    let next_id = b.next_id;
                    checked!(sle_io_end((*r).fd, b));
                    b.next_id = next_id;
                    for saved in &mut self.parked {
                        saved.objects = Default::default();
                    }
                    self.bind()?;
                } else {
                    release_link_objects(b, |b, kind, id| {
                        checked!(sle_io_release_object((*r).fd, b, kind, id));
                        Ok(())
                    })?;
                    exchange_objects(b, &mut Default::default());
                }
                self.links.drop_slot(slot);
                self.access = None;
                let p = &mut self.current.app;
                e::sle_link_event_cancel(p.link.cast());
                checked!(terminal_runtime_destroy((&raw mut p.pairing).cast()));
                self.init_runtime(slot)
            }
        }

        unsafe fn business_complete(&mut self) -> bool {
            unsafe {
                self.links.calendar.active_count() == 2
                    && (0..2).all(|slot| {
                        let peer = self.peer(slot);
                        let p = &peer.app;
                        peer.handle.is_some()
                            && p.pairing.pair.external_cipher != 0
                            && crate::pair_runtime::terminal_runtime_encrypted(
                                (&raw const p.pairing).cast(),
                            ) != 0
                            && p.pairing.mic_ok > 0
                            && p.pairing.mic_failed == 0
                            && p.pairing.protected_tx_acked > 0
                            && p.ssap.writes > 0
                            && p.write_confirms == p.ssap.writes
                            && p.ssap.notifications == p.ssap.writes
                            && e::sle_link_idle(p.link.cast()) != 0
                            && crate::terminal::terminal_sdu_queue_count(
                                (&raw const p.terminal_tx).cast(),
                            ) == 0
                    })
            }
        }

        unsafe fn connection_event(&mut self, ev: PlannedEvent) -> Result<(), i32> {
            unsafe {
                let slot = ev.context_slot;
                let shared = self.app;
                let r = (*shared).r;
                checked!(pl_t_wait_sample(shared, ns_to_samples(ev.dispatch_ns, FS)));
                self.collect_work(false)?;
                self.select(slot, ns_to_samples(ev.submit_by_ns, FS))?;
                let p = ptr::from_mut(&mut *self.current).cast::<a::pl_t_app>();
                if (*p).connection_id != ev.connection || (*p).context_slot != u32::from(slot) {
                    return Err(PROTO);
                }
                (*p).cal = if self.access_cal.last_sample > self.connection_cal.last_sample {
                    self.access_cal
                } else {
                    self.connection_cal
                };
                (*r).retained.cal = &raw const (*p).cal;
                (*r).retained_trace_ctx = p.cast();
                (*r).rate_cal_pending = self.rate_cal_pending[usize::from(slot)];
                let valid_before = (*p).valid;
                let rc = Self::run_event(p, &ev);
                self.rate_cal_pending[usize::from(slot)] = (*r).rate_cal_pending;
                (*r).rate_cal_pending = 0;
                if (*p).cal.last_sample > self.connection_cal.last_sample {
                    self.connection_cal = (*p).cal;
                }
                (*r).retained.cal = &raw const (*shared).cal;
                (*r).retained_trace_ctx = shared.cast();
                if (*p).err != 0 {
                    (*shared).err = (*p).err;
                    (*shared).reason = (*p).reason;
                    return Err(PROTO);
                }
                if !(*p).reason.is_null() {
                    let why = CStr::from_ptr((*p).reason);
                    if rc.is_ok()
                        || [c"pair_rx", c"pair_tx", c"calibration_interval_expired"].contains(&why)
                    {
                        return self.drop_link(slot, why);
                    }
                    (*shared).reason = (*p).reason;
                }
                rc?;
                if e::sle_link_is_down((*p).link.cast()) != 0 {
                    return self.drop_link(
                        slot,
                        if e::sle_link_down_reason((*p).link.cast())
                            == e::SLE_LINK_REASON_TIMEOUT as u8
                        {
                            c"supervision_timeout"
                        } else {
                            c"peer_disconnect"
                        },
                    );
                }
                self.links
                    .calendar
                    .commit(slot, ev.event.k)
                    .map_err(|_| PROTO)?;
                if (*p).valid > valid_before && (*p).txi.first_second != 0 {
                    let delta_ns = (*p).last_peer_ns - ev.event.t_ns;
                    if delta_ns != 0
                        && self.access.is_none()
                        && self.links.calendar.adjust_anchor(slot, delta_ns).is_ok()
                    {
                        e::sle_link_adjust_anchor((*p).link.cast(), delta_ns);
                    }
                }
                drain_radio(r.cast())?;
                self.collect_work(false)?;
                self.start_work()?;
                let rc = pl_t_secure_pre_event(p, (*p).link);
                if rc != 0 {
                    os::printf(
                        c"dual_pair_error slot=%u connection=%llu error=%d\n".as_ptr(),
                        (*p).context_slot,
                        ev.connection,
                        rc,
                    );
                    return self.drop_link(slot, c"pair_pre_event");
                }
                Ok(())
            }
        }

        unsafe fn run_event(p: *mut a::pl_t_app, ev: &PlannedEvent) -> Result<(), i32> {
            unsafe {
                let link = (*p).link.cast::<e::sle_link_t>();
                let mut tx = e::sle_link_tx_t::default();
                if e::sle_link_event_prepare(link, 0, 0, &mut tx) != 0 {
                    return if e::sle_link_is_down(link) != 0 {
                        Ok(())
                    } else {
                        Err(PROTO)
                    };
                }
                let mut cfg = e::sle_link_configuration::default();
                let mut sched = e::sle_conn_sched_t::default();
                let mut rd = e::sle_link_direction_t::default();
                let mut td = e::sle_link_direction_t::default();
                e::sle_link_get_configuration(link, &mut cfg);
                e::sle_link_get_schedule(link, &mut sched);
                e::sle_link_direction(link, 0, &mut rd);
                e::sle_link_direction(link, 1, &mut td);
                let profile = &(*p).txi;
                if tx.k != i64::from(ev.event.k)
                    || tx.ev.t_ns != ev.event.t_ns
                    || (rd.lid, rd.crc_init & 0xffffff)
                        != (profile.first_lid, profile.first_crc_init & 0xffffff)
                    || tx.apply[..tx.n_apply as usize]
                        .iter()
                        .any(|change| change.what != 2)
                {
                    (*p).reason = c"dual_schedule_changed".as_ptr();
                    return Ok(());
                }
                if !pl_t_queue_sdu_fragment(p, false) {
                    return Ok(());
                }
                // Hop-map instants may change the LL channel within the grant.
                Self::tune_phy(
                    p,
                    ns_to_samples(ev.submit_by_ns, FS),
                    tx.ev.mhz,
                    pl::pl_io_phy_start2 {
                        seed: u32::from(tx.ev.white_seed),
                        link: if profile.first_bw == 1 {
                            pl::PL_IO_PHY_RX_2M | pl::PL_IO_PHY_ACTIVE | pl::PL_IO_PHY_LINK_CONNECT
                        } else {
                            pl::PL_IO_PHY_LINK_CONNECT
                        },
                        lid: rd.lid,
                        crc_init: rd.crc_init & 0xffffff,
                        ..Default::default()
                    },
                )?;
                let mut out = e::sle_link_rx_out_t::default();
                let mut seen = [e::sle_found_frame_t::default(); 4];
                let mut first = e::sle_frame_t::default();
                if cfg.order == e::sle_link_order_t_SLE_LINK_FIRST {
                    checked!(pl_t_first_event(p, link, &mut tx, &mut first, &mut out));
                } else {
                    second_event(
                        p,
                        link,
                        &tx,
                        &rd,
                        &td,
                        pl_t_now(p),
                        ns_to_samples(sched.intra_gap_ns, FS),
                        ns_to_samples(sched.slot_ns, FS),
                        &mut seen,
                        &mut out,
                        None,
                        None,
                        None,
                    )
                    .map_err(|_| PROTO)?;
                }
                if out.deliver != 0 && u32::from(out.ptype) == e::SLE_PTYPE_DATA && out.len != 0 {
                    checked!(e::sle_sdu_rx_feed(
                        (&raw mut (*p).sdu).cast(),
                        out.data,
                        usize::from(out.len),
                        Some(pl_t_on_sdu),
                        p.cast()
                    ));
                }
                if (*p).reason.is_null() {
                    pl_t_terminal_poll(p);
                }
                Ok(())
            }
        }

        unsafe fn access_window(&mut self, access: Access) -> Result<(), i32> {
            unsafe {
                let p = self.app;
                let window = access.window();
                let (mhz, seed) = if matches!(access, Access::Primary(_)) {
                    (2424, 77)
                } else {
                    (2426, 22)
                };
                let sync = ns_to_samples(window.sync_ns, FS);
                let end = ns_to_samples(window.end_ns, FS);
                let target = sync - crate::wave::radio_sync_in_wave() - self.access_cal.offset;
                checked!(pl_t_wait_sample(p, ns_to_samples(window.start_ns, FS)));
                self.select(
                    ACCESS_SLOT,
                    target - i64::from(pl::SLE_PL_IO_EVENT_A1_GUARD),
                )?;
                Self::tune_phy(
                    p,
                    target - i64::from(pl::SLE_PL_IO_EVENT_A1_GUARD),
                    mhz,
                    pl::pl_io_phy_start2 {
                        seed,
                        link: if self.opt.connection_bw == 1 {
                            pl::PL_IO_PHY_ACCESS_16M
                        } else {
                            0
                        },
                        lid: LID,
                        crc_init: CRC,
                        ..Default::default()
                    },
                )?;
                match access {
                    Access::Primary(plan) | Access::Auxiliary(plan) => {
                        let (mut primary, mut auxiliary) = ([0; 256], [0; 256]);
                        let (mut np, mut na) = (0, 0);
                        let is_primary = matches!(access, Access::Primary(_));
                        let count = if is_primary { 3 } else { 1 };
                        for i in 0..count {
                            // FT1 primaries on the same channel point to the same AUX.
                            let delay = i * PRIMARY_STEP;
                            checked!(build_adv(
                                primary.as_mut_ptr(),
                                &mut np,
                                auxiliary.as_mut_ptr(),
                                &mut na,
                                (plan.aux_offset() - delay / BASE_SLOT_NS) as u16,
                                plan.response_offset_us() as u16
                            ));
                            if is_primary {
                                self.send_a1(
                                    mhz,
                                    seed,
                                    target + ns_to_samples(delay, FS),
                                    0,
                                    &primary[..np],
                                    end,
                                )?;
                                (*p).adverts += 1;
                            }
                        }
                        if is_primary {
                            self.access = Some(Access::Auxiliary(plan));
                        } else {
                            self.send_a1(mhz, seed, target, 1, &auxiliary[..na], end)?;
                            self.access = self
                                .listen(sync, mhz, seed, end)?
                                .map(|req| Access::Response(plan, req));
                        }
                    }
                    Access::Response(_, req) => {
                        let slot = self.links.vacant().unwrap();
                        let rate = self.opt.connection_bw as u8;
                        let profile = &req.profile;
                        let candidate = if (
                            profile.first_frame_type,
                            profile.second_frame_type,
                            profile.first_bw,
                            profile.second_bw,
                        ) != (0, 0, rate, rate)
                        {
                            Err(Refusal::Profile(sle_controller::admission::PHY))
                        } else {
                            self.links.candidate(
                                slot,
                                req.peer,
                                samples_to_ns(req.sample, FS),
                                profile,
                            )
                        };
                        let overhead = self.links.overhead;
                        let lead = overhead.handoff_ns
                            + overhead.retune_settle_ns
                            + overhead.submit_guard_ns;
                        let first_dispatch = samples_to_ns(req.sample, FS)
                            + i64::from(req.profile.start_offset_us) * US
                            - sle_controller::clock::PREAMBLE_NS
                            - lead;
                        let refusal = candidate
                            .err()
                            .or_else(|| (first_dispatch < window.end_ns).then_some(Refusal::Late));
                        let mut address = [0; 13];
                        let existing = self.links.peers[usize::from(slot ^ 1)];
                        crate::g_engine::hex(&mut address, req.peer.addr.as_ptr(), 6);
                        a::pl_t_record(
                            p,
                            c"dual_request".as_ptr(),
                            c",\"peer\":\"%s\",\"lid\":%u,\"crc\":%u,\"same_address\":%d,\"same_radio_id\":%d".as_ptr(),
                            address.as_ptr(),
                            req.peer.lid,
                            req.peer.crc,
                            i32::from(existing.is_some_and(|old| old.addr == req.peer.addr)),
                            i32::from(existing.is_some_and(|old| {
                                (old.lid, old.crc) == (req.peer.lid, req.peer.crc)
                            })),
                        );
                        if let Some(refusal) = &refusal {
                            let reason = match refusal {
                                Refusal::Conflict => c"conflict",
                                Refusal::Identity => c"identity",
                                Refusal::OverBudget => c"over_budget",
                                Refusal::Range => c"range",
                                Refusal::Profile(_) => c"profile",
                                Refusal::Late => c"late",
                            };
                            os::printf(
                                c"dual_admission_refused slot=%u lid=%06x crc=%06x reason=%s first_dispatch_ns=%lld window_end_ns=%lld start_offset_us=%u event_period_slots=%u\n".as_ptr(),
                                u32::from(slot),
                                req.peer.lid,
                                req.peer.crc,
                                reason.as_ptr(),
                                first_dispatch,
                                window.end_ns,
                                req.profile.start_offset_us,
                                u32::from(req.profile.event_period_slots),
                            );
                            a::pl_t_record(
                                p,
                                c"dual_admission_refused".as_ptr(),
                                c",\"slot\":%u,\"lid\":%u,\"crc\":%u,\"reason\":\"%s\",\"first_dispatch_ns\":%lld,\"window_end_ns\":%lld,\"start_offset_us\":%u,\"event_period_slots\":%u".as_ptr(),
                                u32::from(slot),
                                req.peer.lid,
                                req.peer.crc,
                                reason.as_ptr(),
                                first_dispatch,
                                window.end_ns,
                                req.profile.start_offset_us,
                                u32::from(req.profile.event_period_slots),
                            );
                        }
                        if let Some(response) =
                            access_response(req.peer, &req.profile, refusal.as_ref())
                        {
                            let mut data = [0; 64];
                            let n = sle_controller::access::response_build(
                                &self.opt.local,
                                &response,
                                &mut data,
                            );
                            if n == 0 {
                                return Err(PROTO);
                            }
                            let witness = self.send_a1(
                                mhz,
                                seed,
                                target,
                                e::SLE_PTYPE_ACCESS_RSP,
                                &data[..n],
                                end,
                            )?;
                            let other_dispatch = self
                                .links
                                .calendar
                                .next_event(0)
                                .map_err(|_| PROTO)?
                                .map_or(0, |event| event.dispatch_ns);
                            a::pl_t_record(p, c"dual_access_response".as_ptr(),
                                c",\"slot\":%u,\"rsp_type\":%u,\"first_dispatch_ns\":%lld,\"other_dispatch_ns\":%lld,\"tx_sample\":%lld,\"self_sample\":%lld".as_ptr(),
                                u32::from(slot), u32::from(response.unit[0].rsp_type),
                                first_dispatch, other_dispatch, target, witness.unwrap_or(-1));
                            if refusal.is_none() {
                                self.admit(slot, req)?;
                            }
                        }
                        self.access = None;
                    }
                }
                Ok(())
            }
        }

        unsafe fn send_a1(
            &mut self,
            mhz: i32,
            seed: u32,
            target: i64,
            packet: u32,
            data: &[u8],
            end: i64,
        ) -> Result<Option<i64>, i32> {
            unsafe {
                let r = (*self.app).r.cast::<pl::sle_radio_pl_io>();
                let event_end = target
                    + sle_radio_pl_io_tx_samples(data.len())
                    + i64::from((*r).event_tail + pl::SLE_PL_IO_RETAINED_END_MARGIN);
                let guard = pl::SLE_PL_IO_EVENT_A1_GUARD;
                if event_end >= end {
                    return Err(TIME);
                }
                let by = target - i64::from(guard);
                let event = pl::slio_event {
                    slot_origin_sample: (target as u64).to_le(),
                    tx_target_sample: (target as u64).to_le(),
                    event_end_sample: (event_end as u64).to_le(),
                    submit_by_sample: (by as u64).to_le(),
                    radio_ready_by_sample: (by as u64).to_le(),
                    frequency_hz: (mhz as u64 * 1_000_000).to_le(),
                    tx_seed: (seed as u16).to_le(),
                    time_valid: 9u32.to_le(),
                    schedule_gen: 1u64.to_le(),
                    action: (pl::SLIO_TX_ONLY as u16).to_le(),
                    rx_limit: 1u16.to_le(),
                    radio_mode: 1u16.to_le(),
                    guard_samples: guard.to_le(),
                    ..Default::default()
                };
                let info = 1 | packet << 3 | (data.len() as u32) << 12;
                let meta = pl::slio_event_metadata {
                    info,
                    flags: pl::SLIO_PS_RADIO_READY | pl::SLIO_PS_CAL_VALID,
                    calibration_gen: 1,
                    epoch_base: (*r).base,
                    calibration_start: target as u64,
                    calibration_end: event_end as u64,
                    ..Default::default()
                };
                checked!(sle_radio_pl_io_event_submit(
                    r,
                    &event,
                    &meta,
                    LID,
                    CRC,
                    seed,
                    info,
                    data.as_ptr(),
                    data.len()
                ));
                let mut witness = None;
                self.drain(end, |f| {
                    let stamp = f.sample_index as i64;
                    let frame = &f.frame;
                    if f.lmac_valid == 0
                        && frame.kind == e::sle_frame_kind_t_SLE_FRAME_BROADCAST
                        && u32::from(frame.packet_type) == packet
                        && usize::from(frame.payload_len) == data.len()
                        && frame.payload[..data.len()] == *data
                        && sle_radio_pl_io_retained_self(
                            r,
                            (&raw const self.access_cal).cast(),
                            stamp,
                        ) != 0
                    {
                        witness = Some(stamp);
                    }
                })?;
                if (*r).tx_state != pl::SLE_PL_IO_TX_DONE as i32 || (*r).tx_actual != target {
                    return Err(PROTO);
                }
                if let Some(stamp) = witness {
                    checked!(radio_cal_observe(
                        (&raw mut self.access_cal).cast(),
                        target + crate::wave::radio_sync_in_wave(),
                        stamp,
                    ));
                    if self.access_cal.last_sample > self.connection_cal.last_sample {
                        self.connection_cal = self.access_cal;
                    }
                }
                Ok(witness)
            }
        }

        unsafe fn listen(
            &mut self,
            sync: i64,
            mhz: i32,
            seed: u32,
            end: i64,
        ) -> Result<Option<Request>, i32> {
            unsafe {
                let p = self.app;
                let r = (*p).r.cast::<pl::sle_radio_pl_io>();
                let req_sync = sync + i64::from(a::T_REQ_US) * 4;
                let open = req_sync - i64::from(e::SLE_ACCESS_TOL_US) * 4;
                let guard = pl::SLE_PL_IO_EVENT_A1_GUARD;
                // rx_close bounds sync detection. Reserve the complete maximum
                // request and CRC, then leave the PS its normal retirement time.
                let event_end = end - ns_to_samples(CONNECTION_RETIRE_NS, FS);
                let close = event_end
                    - ns_to_samples(
                        sle_controller::clock::frame_air_ns(
                            sle_controller::access_policy::ACCESS_REQUEST_MAX.into(),
                            false,
                        ),
                        FS,
                    )
                    - i64::from(pl::SLE_PL_IO_RETAINED_END_MARGIN);
                let by = open - i64::from(guard);
                if close <= req_sync || event_end >= end {
                    return Err(TIME);
                }
                let ev = pl::slio_event {
                    slot_origin_sample: (open as u64).to_le(),
                    rx_open_sample: (open as u64).to_le(),
                    rx_close_sample: (close as u64).to_le(),
                    event_end_sample: (event_end as u64).to_le(),
                    submit_by_sample: (by as u64).to_le(),
                    frequency_hz: (mhz as u64 * 1_000_000).to_le(),
                    rx_seed: (seed as u16).to_le(),
                    time_valid: 2u32.to_le(),
                    schedule_gen: 1u64.to_le(),
                    action: (pl::SLIO_RX_ONLY as u16).to_le(),
                    rx_limit: 1u16.to_le(),
                    guard_samples: guard.to_le(),
                    ..Default::default()
                };
                checked!(sle_radio_pl_io_event_submit(
                    r,
                    &ev,
                    &Default::default(),
                    LID,
                    CRC,
                    seed,
                    0,
                    ptr::null(),
                    0
                ));
                let mut request = None;
                let opt = self.opt;
                self.drain(end, |f| {
                    let stamp = f.sample_index as i64;
                    if !(open..close).contains(&stamp)
                        || u32::from(f.frame.packet_type) != e::SLE_PTYPE_ACCESS_REQ
                    {
                        return;
                    }
                    let mut req = e::sle_bcast_pdu_t::default();
                    if !e::radio_request_validate(
                        opt.local.as_ptr(),
                        ptr::from_ref(f).cast(),
                        &mut req,
                    )
                    .is_null()
                    {
                        return;
                    }
                    let mut len = 0;
                    let indication =
                        e::sle_bcast_pdu_find_tlv(&req, e::SLE_TLV_TX_INDICATION as u8, &mut len);
                    let mut profile = TxIndication::default();
                    if indication.is_null()
                        || profile.parse(core::slice::from_raw_parts(indication, len)) != 0
                    {
                        return;
                    }
                    if opt.connection_bw == 0 && req.present == 0x11 {
                        let Some(bounded) =
                            sle_controller::access_policy::compact_terminal_profile(&profile)
                        else {
                            return;
                        };
                        profile = bounded;
                    }
                    request = Some(Request {
                        peer: Peer {
                            addr: req.local_id,
                            lid: profile.first_lid,
                            crc: profile.first_crc_init & 0xffffff,
                        },
                        profile,
                        sample: stamp,
                    });
                })?;
                if request.is_some() {
                    (*p).requests += 1;
                }
                Ok(request)
            }
        }

        unsafe fn drain(
            &self,
            end: i64,
            mut observe: impl FnMut(&a::sle_found_frame_t),
        ) -> Result<(), i32> {
            unsafe {
                let p = self.app;
                (*p).rx_min = 0;
                loop {
                    if (*(*p).r).io_backend.event_pending == 0 && (*(*p).r).retained.queued == 0 {
                        return Ok(());
                    }
                    if pl_t_live(p) == 0 {
                        return Err(INTERRUPTED);
                    }
                    let overdue = pl_t_now(p) >= end;
                    if overdue && (*(*p).r).io_backend.event_pending != 0 {
                        let radio = (*p).r.cast::<pl::sle_radio_pl_io>();
                        let rc = crate::pl_retained::retained_collect_at_deadline(radio);
                        if rc < 0 {
                            return Err(rc);
                        }
                        if (*radio).io_backend.event_pending != 0 {
                            a::pl_t_record(
                                p,
                                c"access_retire_timeout".as_ptr(),
                                c",\"deadline\":%lld,\"now\":%lld,\"stage\":%d,\"queued\":%u"
                                    .as_ptr(),
                                end,
                                pl_t_now(p),
                                (*radio).retained.stage,
                                (*radio).retained.queued,
                            );
                            return Err(TIME);
                        }
                    }
                    let mut frame = a::sle_found_frame_t::default();
                    let got = pl_t_read_frame(p, &mut frame);
                    if got < 0 {
                        return Err(got);
                    } else if got != 0 {
                        observe(&frame);
                    } else if (*(*p).r).io_backend.event_pending != 0 {
                        pl_t_pause_us(p, 50);
                    }
                }
            }
        }

        unsafe fn serve(&mut self) -> Result<bool, i32> {
            unsafe {
                let p = self.app;
                let deadline = (*p)
                    .deadline_ns
                    .min(sle_iio_now_ns() + i64::from(self.opt.connect_seconds) * 1_000_000_000);
                (*p).deadline_ns = deadline;
                for slot in 0..2 {
                    self.peer(slot).app.deadline_ns = deadline;
                }
                let lead = i64::from(self.opt.prepare_us + self.opt.tx_lead_us + self.opt.guard_us)
                    * US
                    + RETUNE_NS;
                let mut baseline = None;
                while pl_t_live(p) != 0 {
                    let now = samples_to_ns(pl_t_now(p), FS);
                    let limit = now + (deadline - sle_iio_now_ns()).max(0);
                    if self.access.is_none()
                        && now >= self.next_adv_ns
                        && let Some(vacant) = self.links.vacant()
                    {
                        let empty = self.links.calendar.active_count() == 0;
                        let ready = empty || {
                            let peer = &self.peer(vacant ^ 1).app;
                            peer.pairing.pair.external_cipher != 0
                                && crate::pair_runtime::terminal_runtime_encrypted(
                                    (&raw const peer.pairing).cast(),
                                ) != 0
                                && e::sle_link_idle(peer.link.cast()) != 0
                        };
                        if ready {
                            let shift = if empty {
                                0
                            } else {
                                AUX_SHIFTS_US[self.adv_attempt % AUX_SHIFTS_US.len()] * US
                            };
                            self.access =
                                AccessPlan::find(&self.links.calendar, now, limit, lead, shift)
                                    .map_err(|_| PROTO)?
                                    .filter(|plan| {
                                        self.opt.connection_bw == 0
                                            || plan.response_offset_us() == RSP_MIN / US
                                    })
                                    .map(Access::Primary);
                            if self.access.is_none() {
                                self.next_adv_ns = now + 70_000 * US;
                                self.adv_attempt = self.adv_attempt.wrapping_add(1);
                            }
                        }
                    }
                    match next_task(&self.links.calendar, now, self.access.map(Access::window))
                        .map_err(|_| TIME)?
                    {
                        Some(Task::Event(ev)) if ev.released_ns < limit => {
                            self.connection_event(ev)?;
                            if baseline.is_some() && self.links.calendar.active_count() != 2 {
                                (*p).reason = c"dual_link_lost".as_ptr();
                                return Ok(false);
                            }
                            if self.business_complete() {
                                let counts = [self.peer(0).app.events, self.peer(1).app.events];
                                let first = baseline.get_or_insert_with(|| {
                                    os::printf(
                                        c"dual_window start=%u,%u requested=%d\n".as_ptr(),
                                        counts[0],
                                        counts[1],
                                        self.opt.dual_events,
                                    );
                                    os::fflush(os::stdout);
                                    counts
                                });
                                if (0..2)
                                    .all(|i| counts[i] - first[i] >= self.opt.dual_events as u32)
                                {
                                    os::printf(
                                        c"dual_window completed=%u,%u\n".as_ptr(),
                                        counts[0] - first[0],
                                        counts[1] - first[1],
                                    );
                                    return Ok(true);
                                }
                            }
                        }
                        Some(Task::Event(_)) => break,
                        Some(Task::Access) => {
                            let access = self.access.unwrap();
                            if let Err(rc) = self.access_window(access) {
                                let r = &*(*p).r;
                                if ![TIME, -(pl::ENOBUFS as i32)].contains(&rc)
                                    || r.io_backend.event_pending != 0
                                    || r.retained.queued != 0
                                    || !r.retained.fatal.is_null()
                                {
                                    return Err(rc);
                                }
                                self.access = None;
                                os::printf(c"dual_access_deferred slot=2 error=%d\n".as_ptr(), rc);
                            }
                            if self.access.is_none() {
                                self.next_adv_ns = access.window().sync_ns + 70_000 * US;
                                self.adv_attempt = self.adv_attempt.wrapping_add(1);
                            }
                        }
                        None => pl_t_pause_us(p, 1000),
                    }
                }
                Ok(false)
            }
        }

        unsafe fn shutdown(&mut self) -> Result<(), i32> {
            unsafe {
                let r = (*self.app).r.cast::<pl::sle_radio_pl_io>();
                for slot in 0..2 {
                    if self.links.peers[slot as usize].is_some() {
                        Self::counters(self.peer(slot), c"end");
                    }
                }
                drain_radio(r)?;
                self.collect_work(true)?;
                // SEC_OP names an explicit slot. The inactive contexts stay sealed
                // until their own REVOKE, so no final SELECT or radio retune is needed.
                let mut result = revoke((*r).fd, self.current, &mut (*r).io_backend);
                for saved in &mut self.parked {
                    result = result.and(revoke((*r).fd, saved.pairing, &mut saved.objects));
                }
                result
            }
        }
    }

    pub(crate) unsafe fn run(p: *mut a::pl_t_app, opt: &a::pl_t_options) -> i32 {
        unsafe {
            let owners = (&raw mut PEERS).cast::<Pairing>();
            for slot in 0..3 {
                // The embedded C app has zeroed static storage. Initialize the Rust
                // fields explicitly before borrowing the owners.
                let owner = owners.add(slot);
                (&raw mut (*owner).slot).write(slot as u32);
                (&raw mut (*owner).app.context_slot).write(slot as u32);
                (&raw mut (*owner).handle).write(None);
            }
            let [first, second, access] = &mut *owners.cast::<[Pairing; 3]>();
            let mut live = Live {
                app: p,
                opt,
                links: Links::new(Overhead {
                    handoff_ns: i64::from(opt.prepare_us) * US,
                    retune_settle_ns: RETUNE_NS,
                    submit_guard_ns: i64::from(
                        opt.prepare_us + opt.fire_us + opt.guard_us + a::PEER_WINDOW_US as i32,
                    ) * US,
                    retire_ns: CONNECTION_RETIRE_NS,
                }),
                current: first,
                parked: [second, access].map(|pairing| PeerSlot {
                    pairing,
                    objects: Default::default(),
                }),
                access_cal: Default::default(),
                connection_cal: Default::default(),
                access: None,
                next_adv_ns: 0,
                adv_attempt: 0,
                rate_cal_pending: [0; 2],
                work: None,
            };
            let result = live.start().and_then(|()| live.serve());
            if let Err(rc) = live.shutdown() {
                pl_t_fail(p, c"dual_cleanup".as_ptr(), rc);
                return 1;
            }
            if let Err(rc) = result
                && pl_t_live(p) != 0
            {
                os::printf(
                    c"dual_executor_error rc=%d slot=%u access=%d\n".as_ptr(),
                    rc,
                    live.current.slot,
                    i32::from(live.access.is_some()),
                );
                os::fflush(os::stdout);
                pl_t_fail(p, c"dual_executor".as_ptr(), rc);
            }
            let accepted = result == Ok(true) && (*p).err == 0 && (*p).reason.is_null();
            if (*p).reason.is_null() {
                (*p).reason = if accepted {
                    c"dual_business_complete"
                } else {
                    c"dual_business_incomplete"
                }
                .as_ptr();
            }
            i32::from(!accepted)
        }
    }

    /// Called after STOP, including initialization failures.
    pub(crate) unsafe fn destroy() -> i32 {
        unsafe {
            let mut rc = 0;
            for slot in 0..2 {
                let p = (&raw mut PEERS).cast::<Pairing>().add(slot);
                rc |= terminal_runtime_destroy((&raw mut (*p).app.pairing).cast());
            }
            rc
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn indicate(peer: Peer) -> TxIndication {
        let mut hop_map = [0; 25];
        hop_map[0] = 6;
        TxIndication {
            group_period_slots: 100,
            event_period_slots: 100,
            event_count: 1,
            sched_slot: 4,
            first_lid: peer.lid,
            second_lid: peer.lid,
            first_crc_init: peer.crc,
            second_crc_init: peer.crc,
            first_bw: 1,
            second_bw: 1,
            first_pilot: 3,
            second_pilot: 3,
            first_feedback: 26,
            second_feedback: 7,
            first_pdu_max: 24,
            second_pdu_max: 24,
            first_max_time_offset: 8,
            second_max_time_offset: 8,
            timeout_10ms: 100,
            hop_map_len: 10,
            hop_map,
            ..Default::default()
        }
    }

    fn peer(id: u8) -> Peer {
        Peer {
            addr: [id; 6],
            lid: 0x66a200 + u32::from(id),
            crc: 0x551200 + u32::from(id),
        }
    }

    fn links() -> Links {
        Links::new(Overhead {
            handoff_ns: 1000 * US,
            retune_settle_ns: 0,
            submit_guard_ns: 500 * US,
            retire_ns: 400 * US,
        })
    }

    fn admit(links: &mut Links, slot: u8, id: u8, anchor: i64) -> u64 {
        let p = peer(id);
        let profile = indicate(p);
        let conn = links.candidate(slot, p, anchor, &profile).unwrap();
        links.admit(conn, p).unwrap();
        conn.id
    }

    fn take_event(links: &mut Links, now: i64) -> PlannedEvent {
        let Some(Task::Event(e)) = next_task(&links.calendar, now, None).unwrap() else {
            panic!("expected a connection event");
        };
        links.calendar.commit(e.context_slot, e.event.k).unwrap();
        e
    }

    #[test]
    fn access_handoff_retires_frame_and_restores_context_with_its_owner() {
        let mut executor = pl::sle_io_backend {
            context: 62,
            previous: 63,
            next_id: 63,
            owner: pl::sle_io_connection_owner {
                connection: 73,
                epoch: 11,
                ..Default::default()
            },
            ..Default::default()
        };
        retire_access_frame(&mut executor, |_, id| {
            assert_eq!(id, 63);
            Ok(())
        })
        .unwrap();
        let mut access = pl::sle_io_backend::default();
        let mut link = pl::sle_io_backend {
            context: 54,
            ..Default::default()
        };
        exchange_objects(&mut executor, &mut access);
        exchange_objects(&mut executor, &mut link);
        assert_eq!(executor.context, 54);
        executor.next_id += 2;
        exchange_objects(&mut executor, &mut link);
        exchange_objects(&mut executor, &mut access);
        assert_eq!(executor.context, 62);
        assert_eq!(executor.owner.connection, 73);
        assert_eq!(executor.previous, 0);
        assert_eq!(executor.next_id, 65);
    }

    #[test]
    fn slot_handoffs_preserve_security_and_receipts_without_rewinding_transport() {
        let mut executor = pl::sle_io_backend {
            session: 7,
            epoch: 11,
            command: 120,
            next_id: 83,
            context: 54,
            lmac_sequence: 19,
            lmac_current: 79,
            security: pl::slio_ref {
                id: 50u64.to_le(),
                ..Default::default()
            },
            ..Default::default()
        };
        let mut a = pl::sle_io_backend::default();
        let mut b = pl::sle_io_backend {
            context: 62,
            lmac_sequence: 3,
            lmac_current: 81,
            security: pl::slio_ref {
                id: 61u64.to_le(),
                ..Default::default()
            },
            ..Default::default()
        };
        exchange_objects(&mut executor, &mut a);
        exchange_objects(&mut executor, &mut b);
        assert_eq!(
            (
                executor.context,
                executor.lmac_sequence,
                executor.lmac_current
            ),
            (62, 3, 81)
        );
        assert_eq!(u64::from_le(executor.security.id), 61);
        executor.command += 4;
        executor.next_id += 2;
        exchange_objects(&mut executor, &mut b);
        exchange_objects(&mut executor, &mut a);
        assert_eq!(
            (
                executor.context,
                executor.lmac_sequence,
                executor.lmac_current
            ),
            (54, 19, 79)
        );
        assert_eq!(u64::from_le(executor.security.id), 50);
        assert_eq!(
            (
                executor.session,
                executor.epoch,
                executor.command,
                executor.next_id
            ),
            (7, 11, 124, 85)
        );
    }

    #[test]
    fn pinned_plaintext_ends_session_only_for_the_last_link() {
        let mut b = pl::sle_io_backend {
            lmac_current: 41,
            ..Default::default()
        };
        assert!(end_plaintext_session(&b, 1));
        assert!(!end_plaintext_session(&b, 2));
        b.security.id = 40u64.to_le();
        assert!(!end_plaintext_session(&b, 1));
        b.security.id = 0;
        b.lmac_current = 0;
        assert!(!end_plaintext_session(&b, 1));
    }

    #[test]
    fn plaintext_release_retires_frames_once_before_context() {
        let mut b = pl::sle_io_backend {
            lmac_current: 41,
            previous: 41,
            lmac_empty: 42,
            context: 40,
            ..Default::default()
        };
        let mut expected = [
            (pl::SLIO_FRAME, 41),
            (pl::SLIO_FRAME, 42),
            (pl::SLIO_CONTEXT, 40),
        ]
        .into_iter();
        release_link_objects(&mut b, |_, kind, id| {
            assert_eq!(expected.next(), Some((kind, id)));
            Ok(())
        })
        .unwrap();
        assert_eq!(expected.next(), None);
        assert_eq!(
            (b.context, b.previous, b.lmac_current, b.lmac_empty),
            (0, 0, 0, 0)
        );

        b.previous = 43;
        release_link_objects(&mut b, |_, kind, id| {
            assert_eq!((kind, id), (pl::SLIO_FRAME, 43));
            Ok(())
        })
        .unwrap();
        assert_eq!(b.previous, 0);
    }

    #[test]
    fn secure_release_leaves_pinned_frames_to_context() {
        let mut b = pl::sle_io_backend {
            security: pl::slio_ref {
                id: 40u64.to_le(),
                ..Default::default()
            },
            context: 41,
            lmac_current: 42,
            lmac_empty: 43,
            ..Default::default()
        };
        release_link_objects(&mut b, |_, kind, id| {
            assert_eq!((kind, id), (pl::SLIO_CONTEXT, 41));
            Ok(())
        })
        .unwrap();
        assert_eq!(b.context, 0);
    }

    #[test]
    fn access_in_gaps_returns_to_connection_events() {
        let mut state = links();
        admit(&mut state, 0, 1, 10_000 * US);
        let first = take_event(&mut state, 0);
        let lead = 2100 * US;
        let plan = AccessPlan::find(&state.calendar, first.released_ns, 100_000 * US, lead, 0)
            .unwrap()
            .unwrap();
        assert_eq!(ACCESS_SLOT, 2);
        assert!(plan.aux_offset() >= 160);
        assert!(plan.response_offset_us() >= 12_500);
        let mut now = first.released_ns;
        for phase in [plan.primary, plan.auxiliary, plan.response] {
            loop {
                match next_task(&state.calendar, now, Some(phase))
                    .unwrap()
                    .unwrap()
                {
                    Task::Event(e) => {
                        assert_eq!(e.context_slot, 0);
                        assert!(e.released_ns <= phase.start_ns);
                        state.calendar.commit(0, e.event.k).unwrap();
                        now = e.released_ns;
                    }
                    Task::Access => {
                        assert!(phase.start_ns >= now);
                        assert_eq!(
                            state
                                .calendar
                                .next_gap(
                                    phase.start_ns,
                                    phase.end_ns - phase.start_ns,
                                    phase.end_ns
                                )
                                .unwrap()
                                .unwrap()
                                .start_ns,
                            phase.start_ns
                        );
                        now = phase.end_ns;
                        break;
                    }
                }
            }
        }
        assert!(state.calendar.next_ordinal(0).unwrap() > 1);
        assert!(
            AccessPlan::find(&state.calendar, now, now + 1000 * US, lead, 0)
                .unwrap()
                .is_none()
        );
    }

    fn ws63_links() -> (Links, i64) {
        use sle_crypto::{engine_abi as e, pl_terminal_abi as a};

        let retune = i64::from(e::RADIO_ACCESS_RX_RETUNE_US + e::RADIO_ACCESS_TX_RETUNE_US) * US;
        let overhead = Overhead {
            handoff_ns: 1000 * US,
            retune_settle_ns: retune,
            submit_guard_ns: (1500 + i64::from(a::PEER_WINDOW_US)) * US,
            retire_ns: CONNECTION_RETIRE_NS,
        };
        (Links::new(overhead), 1500 * US + retune)
    }

    fn ws63_profile(p: Peer, period_slots: u16) -> TxIndication {
        TxIndication {
            group_period_slots: period_slots,
            event_period_slots: period_slots,
            // Nominal SDK start delay plus the four groups added by the E310 profile.
            start_offset_us: 10_000 + u32::from(period_slots) * 500,
            first_second: 1,
            first_pdu_max: 255,
            second_pdu_max: 255,
            first_max_time_offset: 40,
            second_max_time_offset: 40,
            ..indicate(p)
        }
    }

    #[test]
    fn anchor_adjustment_moves_next_event_and_rejects_collision() {
        let mut state = links();
        admit(&mut state, 0, 1, 10_000 * US);
        admit(&mut state, 1, 2, 16_000 * US);
        let first = take_event(&mut state, 0);
        let other = take_event(&mut state, first.released_ns);
        let before = state
            .calendar
            .next_event(other.released_ns)
            .unwrap()
            .unwrap();
        assert_eq!((before.context_slot, before.event.k), (0, 1));
        let mut total = 0;
        for delta in [1100, 900, -250] {
            state.calendar.adjust_anchor(0, delta).unwrap();
            total += delta;
            let next = state
                .calendar
                .next_event(other.released_ns)
                .unwrap()
                .unwrap();
            assert_eq!(next.event.t_ns, before.event.t_ns + total);
            assert_eq!(next.dispatch_ns, before.dispatch_ns + total);
        }
        assert_eq!(
            state.calendar.adjust_anchor(0, 4000 * US),
            Err(Refusal::Conflict)
        );
        let next = state
            .calendar
            .next_event(other.released_ns)
            .unwrap()
            .unwrap();
        assert_eq!((next.context_slot, next.event.k), (0, 1));
        assert_eq!(next.event.t_ns, before.event.t_ns + total);
        assert_eq!(next.dispatch_ns, before.dispatch_ns + total);
    }

    #[test]
    fn radio_conflict_encodes_resource_refusal_without_capability() {
        let peer = peer(2);
        let profile = ws63_profile(peer, 720);
        let mut body = [0; 32];
        let response = access_response(peer, &profile, Some(&Refusal::Conflict)).unwrap();
        let n = response.build(&mut body);
        assert_eq!(&body[..n], &[1, 2, 2, 2, 2, 2, 2, 2]);
        let identity = access_response(peer, &profile, Some(&Refusal::Identity)).unwrap();
        assert_eq!(identity.unit[0].rsp_type, 2);
        assert_eq!(identity.unit[0].peer_id, peer.addr);
        let agree = access_response(peer, &profile, None).unwrap();
        assert_eq!(agree.build(&mut body), 14);
        assert_eq!(body[7], 1 << 6);
    }

    #[test]
    fn eight_slot_ft1_reservations_with_measured_radio_budget() {
        let (links, _) = ws63_links();
        // Equal phase spacing. The last two cases exercise the wide HIL window
        // beyond the current WS63 application's maximum period of 800 slots.
        for (period_slots, max_offset, fits) in [
            (720, 10, true),
            (720, 11, false),
            (800, 15, true),
            (800, 16, false),
            (1200, 40, true),
            (1192, 40, false),
        ] {
            let mut calendar = Calendar::new();
            let spacing_ns = i64::from(period_slots) * BASE_SLOT_NS / 8;
            for slot in 0..8 {
                let profile = TxIndication {
                    first_max_time_offset: max_offset,
                    second_max_time_offset: max_offset,
                    ..ws63_profile(peer(slot + 1), period_slots)
                };
                let result = calendar.admit(Connection {
                    id: u64::from(slot) + 1,
                    slot,
                    anchor_sync_ns: 100_000 * US + i64::from(slot) * spacing_ns,
                    indication: &profile,
                    overhead: links.overhead,
                });
                if !fits && slot == 1 {
                    assert_eq!(result, Err(Refusal::Conflict));
                    break;
                }
                result.unwrap();
            }
            if fits {
                let mut now = 0;
                for i in 0..16 {
                    let event = calendar.next_event(now).unwrap().unwrap();
                    assert_eq!(
                        (event.context_slot, event.event.k),
                        (i % 8, u32::from(i / 8))
                    );
                    now = event.released_ns;
                    calendar.commit(event.context_slot, event.event.k).unwrap();
                }
            }
        }
    }

    #[test]
    fn full_ws63_rx_window_reserves_service_before_next_dispatch() {
        let (mut state, _) = ws63_links();
        let a = peer(1);
        let b = peer(2);
        let pa = ws63_profile(a, 360);
        let pb = ws63_profile(b, 360);
        let anchor = 100_000 * US;
        let conn = state.candidate(0, a, anchor, &pa).unwrap();
        state.admit(conn, a).unwrap();
        let first = take_event(&mut state, 0);
        assert_eq!(first.end_ns - first.air_start_ns, 10_250 * US);
        let grant = first.end_ns - first.dispatch_ns;
        assert!(matches!(
            state.candidate(1, b, anchor + grant + 400 * US, &pb),
            Err(Refusal::Conflict)
        ));
        let conn = state
            .candidate(1, b, anchor + grant + CONNECTION_RETIRE_NS, &pb)
            .unwrap();
        state.admit(conn, b).unwrap();
        let next = take_event(&mut state, first.released_ns);
        assert_eq!(
            (next.context_slot, next.dispatch_ns),
            (1, first.released_ns)
        );
        assert!(next.dispatch_ns >= first.end_ns + 918_750);
    }

    #[test]
    fn pairing_needs_room_after_the_new_event_for_synchronous_ecdh() {
        let (mut state, _) = ws63_links();
        let profile = ws63_profile(peer(1), 720);
        let a = state.candidate(0, peer(1), 100_000 * US, &profile).unwrap();
        state.admit(a, peer(1)).unwrap();
        let other = ws63_profile(peer(2), 720);
        let check = |phase: i64| {
            let mut synchronous = state
                .candidate(1, peer(2), (100_000 + phase) * US, &other)
                .unwrap();
            synchronous.overhead.retire_ns += 25_000 * US;
            state.calendar.can_admit(synchronous)
        };
        assert_eq!(check(40_000i64), Ok(()));
        assert_eq!(check(60_000i64), Err(Refusal::Conflict));
    }

    #[test]
    fn ws63_staggered_auxiliary_admits_second_link() {
        use sle_crypto::pl_terminal_abi as a;

        for (period_slots, start_offset_us, shift_us) in [
            (320, 195_210, AUX_SHIFTS_US[0]),
            (360, 217_510, AUX_SHIFTS_US[1]),
        ] {
            let (mut state, lead) = ws63_links();
            let first_peer = peer(1);
            let first_profile = ws63_profile(first_peer, period_slots);
            let first = state
                .candidate(0, first_peer, 100_000 * US, &first_profile)
                .unwrap();
            state.admit(first, first_peer).unwrap();
            let now = take_event(&mut state, 0).released_ns;
            let limit = now + 3 * i64::from(period_slots) * BASE_SLOT_NS;
            let second_peer = peer(2);
            // Reproduce the colliding dispatch phase reported for each period.
            let profile = TxIndication {
                start_offset_us,
                ..ws63_profile(second_peer, period_slots)
            };
            let candidate = |shift| {
                let plan = AccessPlan::find(&state.calendar, now, limit, lead, shift)
                    .unwrap()
                    .unwrap();
                let sync = plan.auxiliary.sync_ns + i64::from(a::T_REQ_US) * US;
                state.candidate(1, second_peer, sync, &profile)
            };
            assert!(matches!(candidate(0), Err(Refusal::Conflict)));
            let conn = candidate(shift_us * US).unwrap();
            state.admit(conn, second_peer).unwrap();
            assert_eq!(state.calendar.active_count(), 2);
        }
    }

    #[test]
    fn ws63_50ms_access_admission_and_readmission() {
        use sle_crypto::pl_terminal_abi as a;

        let period_slots = 400;
        let period = i64::from(period_slots) * BASE_SLOT_NS;
        let (_, access_lead) = ws63_links();
        let profile = |p| ws63_profile(p, period_slots);
        let connect = |state: &mut Links, p: Peer, after: PlannedEvent| {
            // Exercise a feasible access phase relative to the running link.
            let mut now = after.released_ns + 1000 * US;
            let plan = AccessPlan::find(&state.calendar, now, now + 3 * period, access_lead, 0)
                .unwrap()
                .unwrap();
            for phase in [plan.primary, plan.auxiliary, plan.response] {
                while let Some(Task::Event(ev)) =
                    next_task(&state.calendar, now, Some(phase)).unwrap()
                {
                    assert_eq!(ev.connection, after.connection);
                    assert!(ev.released_ns <= phase.start_ns);
                    state.calendar.commit(ev.context_slot, ev.event.k).unwrap();
                    now = ev.released_ns;
                }
                assert!(now <= phase.start_ns);
                now = phase.end_ns;
            }
            assert!(state.calendar.next_ordinal(after.context_slot).unwrap() > after.event.k + 1);
            let request_sync = plan.auxiliary.sync_ns + i64::from(a::T_REQ_US) * US;
            let profile = profile(p);
            let conn = state
                .candidate(state.vacant().unwrap(), p, request_sync, &profile)
                .unwrap();
            state.admit(conn, p).unwrap();
            let next_k = state.calendar.next_ordinal(after.context_slot).unwrap();
            for survivor_k in next_k..=next_k + 5 {
                let event = take_event(state, now);
                now = event.released_ns;
                if event.connection == conn.id {
                    assert_eq!((event.context_slot, event.event.k), (conn.slot, 0));
                    assert!(survivor_k > next_k);
                    return (conn.id, now);
                }
                assert_eq!(
                    (event.connection, event.event.k),
                    (after.connection, survivor_k)
                );
            }
            panic!("new connection did not reach its first event");
        };

        for dropped in 0..2 {
            let (mut state, _) = ws63_links();
            let first_peer = peer(1);
            let first_profile = profile(first_peer);
            let first = state
                .candidate(0, first_peer, 100_000 * US, &first_profile)
                .unwrap();
            state.admit(first, first_peer).unwrap();
            let released = take_event(&mut state, 0);
            assert_eq!(released.released_ns - released.dispatch_ns, 18_700 * US);
            let (second_id, now) = connect(&mut state, peer(2), released);

            let survivor = 1 - dropped;
            let survivor_id = [first.id, second_id][usize::from(survivor)];
            let next_k = state.calendar.next_ordinal(survivor).unwrap();
            state.drop_slot(dropped);
            assert_eq!(state.vacant(), Some(dropped));
            let event = take_event(&mut state, now);
            assert_eq!((event.connection, event.event.k), (survivor_id, next_k));

            let (new_id, _) = connect(&mut state, peer(dropped + 1), event);
            assert_ne!(new_id, [first.id, second_id][usize::from(dropped)]);
        }
    }

    #[test]
    fn distinct_peers_interleave_and_a_drop_preserves_the_survivor() {
        let mut state = links();
        let a = admit(&mut state, 0, 1, 10_000 * US);
        let b = admit(&mut state, 1, 2, 16_250 * US);
        for (slot, ordinal) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
            let e = take_event(&mut state, 0);
            assert_eq!((e.context_slot, e.event.k), (slot, ordinal));
        }
        state.drop_slot(1);
        assert_eq!(state.vacant(), Some(1));
        assert_eq!(state.calendar.slot_connection(0), Some(a));
        assert_eq!(take_event(&mut state, 0).event.k, 2);

        let next_a = state.calendar.next_event(0).unwrap().unwrap();
        let c = admit(&mut state, 1, 3, next_a.event.t_ns - 6_250 * US);
        assert_ne!(b, c);
        let fresh = take_event(&mut state, 0);
        assert_eq!(
            (fresh.context_slot, fresh.connection, fresh.event.k),
            (1, c, 0)
        );
        let survivor = take_event(&mut state, fresh.released_ns);
        assert_eq!(
            (survivor.context_slot, survivor.connection, survivor.event.k),
            (0, a, 3)
        );

        state.drop_slot(0);
        assert_eq!(state.vacant(), Some(0));
        assert_eq!(take_event(&mut state, 0).connection, c);
    }

    #[test]
    fn duplicate_identity_and_overlapping_reservations_leave_a_intact() {
        let mut state = links();
        let a = admit(&mut state, 0, 1, 10_000 * US);
        let allowed = peer(2);
        let profile = indicate(allowed);
        let original = peer(1);
        for distinct in [
            Peer {
                lid: original.lid,
                ..allowed
            },
            Peer {
                crc: original.crc,
                ..allowed
            },
        ] {
            assert!(
                state
                    .candidate(1, distinct, 16_250 * US, &indicate(distinct))
                    .is_ok()
            );
        }
        for p in [
            Peer {
                addr: original.addr,
                ..allowed
            },
            Peer {
                addr: allowed.addr,
                ..original
            },
            original,
        ] {
            assert_eq!(
                state.candidate(1, p, 16_250 * US, &indicate(p)).err(),
                Some(Refusal::Identity)
            );
        }
        assert_eq!(
            state.candidate(1, allowed, 10_000 * US, &profile).err(),
            Some(Refusal::Conflict)
        );
        assert_eq!(state.calendar.slot_connection(0), Some(a));
        assert_eq!(state.calendar.next_ordinal(0), Some(0));
        assert_eq!(state.vacant(), Some(1));
    }
}
