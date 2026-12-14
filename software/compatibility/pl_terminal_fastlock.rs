// SPDX-License-Identifier: AGPL-3.0-only

//! Rolling AD9361 profile cache for the fixed-rate connected terminal.
use crate::{
    clock::sle_ns_to_samples as ns,
    pl_connection_rate::{hardware, logical},
    pl_fastlock::{
        PinFastlock, pin_profile_home, pin_profiles_restore, timed_recall_ack, timed_recall_batch,
        timed_recall_cancel, timed_recall_query, timed_recall_terminal, timed_recall_wait,
    },
};
use sle_controller::{
    clock::{BASE_SLOT_NS, Event},
    link::Link,
};
use sle_crypto::{engine_abi as e, pl_abi as pl, pl_terminal_abi as a, runtime_abi as os};

const LOOKAHEAD: usize = 4;
const FT1_LOOKAHEAD: usize = 2;
const INVALID: i32 = -(pl::EINVAL as i32);
const STALE: i32 = -(pl::ESTALE as i32);
const TIME: i32 = -(pl::ETIME as i32);
const CANCELED: i32 = -(pl::ECANCELED as i32);
const FT1_RECALL_LEAD: i64 = 4_000 * 4;
const FT1_RETIRE_MARGIN: i64 = 500 * 4;
const FT2_MAX_READY_LEAD: i64 = 4_000 * 4;
const FIRST_FT2_READY_LEAD: i64 = 2_500 * 4;
const FT2_ANCHOR_MARGIN: i64 = 125 * 4;
const FT2_MIN_SUBMIT_NS: i64 = 500_000;
const REFILL_BUDGET_US: i64 = 5_500;
const DIRECT_PERIOD_SLOTS: u32 = 40;

// Only a protected FT2 connection with physically cached candidates can
// separate preparation from the final 400 us FIRE + 100 us guard.
pub(super) const CACHED_FIRE_GUARD: u32 = 500 * 4;

// ready_sample floors the native counter to the scheduler clock. The
// following tick is strictly after the pin change even for unaligned hops.
pub(super) fn seal_after_recall(ready: i64) -> i64 {
    ready - i64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES) / 4 + 1
}

pub(super) fn reply_guard(r: &pl::sle_radio_pl_io) -> u32 {
    let b = &r.io_backend;
    if r.connection_format == 1
        && r.connection_bw == 2
        && b.phy_profile == pl::SLIO_PHY_FT2_4M
        && b.security.id != 0
        && b.cached_reply_capable != 0
        && b.cached_reply_active != 0
    {
        CACHED_FIRE_GUARD
    } else {
        pl::SLE_PL_IO_EVENT_GUARD
    }
}

pub(super) fn event_guard(
    r: &pl::sle_radio_pl_io,
    preparation_lead: Option<i64>,
    requested_lead: i64,
) -> u32 {
    let required = requested_lead.max(i64::from(pl::SLE_PL_IO_EVENT_GUARD));
    if preparation_lead.is_some_and(|lead| lead >= required) {
        reply_guard(r)
    } else {
        pl::SLE_PL_IO_EVENT_GUARD
    }
}

pub(super) fn direct_ft2_fits(link: &Link) -> bool {
    if link.s.period_slots != DIRECT_PERIOD_SLOTS || link.s.slot_ns != BASE_SLOT_NS {
        return false;
    }
    ft2_period_fits(link, link.event_grant_ns(0), pl::SLE_PL_IO_EVENT_GUARD)
}

pub(super) fn ft2_period_fits(link: &Link, grant: i64, guard_samples: u32) -> bool {
    let period = i64::from(link.s.period_slots) * link.s.slot_ns;
    let settled = i64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES) * 1_000_000_000 / 16_000_000;
    let guard = i64::from(guard_samples) * 250 + i64::from(a::PEER_WINDOW_US) * 1_000;
    let anchor_margin = FT2_ANCHOR_MARGIN * 250;
    // Leave PS time after recall to load an offer and submit the event.
    period - grant - anchor_margin - settled - guard >= FT2_MIN_SUBMIT_NS
}

fn native_first_ft2_recall(r: &pl::sle_radio_pl_io, sync: i64) -> Option<u64> {
    hardware(
        r,
        u64::try_from(sync.checked_sub(FIRST_FT2_READY_LEAD)?).ok()?,
    )?
    .checked_sub(u64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES))
}

pub(super) fn ft2_handoff_event(link: &Link, current_k: i64, cal_sample: i64) -> Option<i64> {
    // Do not reserve with an old calendar across a negotiated change.
    if link.pend_param.active != 0 || link.pend_map.active != 0 {
        return None;
    }
    let next = current_k.checked_add(1)?;
    let sync = ns(link.event(next).t_ns, e::RADIO_FS);
    let end = sync.checked_add(ns(link.event_grant_ns(next), e::RADIO_FS))?;
    let age = end.checked_sub(cal_sample)?;
    // Allow a missed first ACK or echo while retaining the existing expiry.
    (0..i64::from(a::CAL_TTL) / 2)
        .contains(&age)
        .then_some(next)
}

fn recall_times(
    r: &pl::sle_radio_pl_io,
    sync: i64,
    grant: i64,
    previous_end: Option<u64>,
) -> Result<(u64, u64, u64), i32> {
    let native = |at| hardware(r, u64::try_from(at).map_err(|_| TIME)?).ok_or(TIME);
    let settle = u64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES);
    let (recall, end) = if r.connection_format == 1 {
        let desired = native(sync - FT2_MAX_READY_LEAD)?
            .checked_sub(settle)
            .ok_or(TIME)?;
        let recall = desired.max(previous_end.unwrap_or(0));
        let submit = native(sync - i64::from(reply_guard(r)) - i64::from(a::PEER_WINDOW_US) * 4)?;
        if recall.checked_add(settle).ok_or(TIME)? >= submit {
            return Err(INVALID);
        }
        (recall, native(sync + grant + FT2_ANCHOR_MARGIN)?)
    } else {
        (
            native(sync - FT1_RECALL_LEAD)?,
            native(sync + grant + FT1_RETIRE_MARGIN)?,
        )
    };
    Ok((recall, recall.checked_add(settle).ok_or(TIME)?, end))
}

#[derive(Clone, Copy)]
struct Slot {
    mhz: i32,
    generation: u32,
}

#[derive(Clone, Copy)]
struct Hop {
    event: Event,
    slot: usize,
    id: u64,
    recall: u64,
    end: u64,
}

fn allow_arm_install(connection_format: u8, index: usize, current_submit: i64, now: i64) -> bool {
    connection_format != 1 || index == 0 || current_submit - now >= REFILL_BUDGET_US * 4
}

// OBSERVE rounds down to logical ticks. Only skip a cold head if even that
// lower bound has reached APPLY. The driver still checks the native guard.
fn recall_elapsed(r: &pl::sle_radio_pl_io, now: i64, recall: u64) -> bool {
    u64::try_from(now)
        .ok()
        .and_then(|sample| hardware(r, sample))
        .is_some_and(|earliest| earliest >= recall)
}

fn queued_mask(selected: Option<usize>, queued: &[Option<Hop>]) -> u8 {
    let mut mask = selected
        .filter(|&slot| slot < 8)
        .map_or(0, |slot| 1u8 << slot);
    for hop in queued.iter().flatten() {
        if hop.slot < 8 {
            mask |= 1u8 << hop.slot;
        }
    }
    mask
}

fn select_eviction_slot(
    slots_len: usize,
    next_slot: usize,
    starting_ft2: bool,
    protected_mask: u8,
) -> Result<usize, i32> {
    if starting_ft2 {
        return Ok(0);
    }
    (0..slots_len)
        .map(|i| (next_slot + i) % slots_len)
        .find(|&slot| (protected_mask & (1u8 << slot)) == 0)
        .ok_or(-(pl::ENOBUFS as i32))
}

// Rank only the spare slots. Frequency predicts reuse, never eligibility:
// cached_slot still checks both synthesizers against the actual predecessor.
fn protect_upcoming(
    slots: &[Option<Slot>; 8],
    mut protected: u8,
    upcoming: impl Iterator<Item = i32>,
) -> u8 {
    for mhz in upcoming.take(slots.len()) {
        if protected.count_zeros() <= 1 {
            break;
        }
        let mut matches = 0u8;
        for (index, slot) in slots.iter().enumerate() {
            if slot.is_some_and(|s| s.mhz == mhz) {
                matches |= 1 << index;
            }
        }
        // Keep the last choice available, including ties between ALC variants.
        if protected | matches == u8::MAX {
            break;
        }
        protected |= matches;
    }
    protected
}

fn prestage_queued(queue: &[Option<Hop>; LOOKAHEAD], k: i64, link: &Link) -> Option<usize> {
    if i64::from(queue[0]?.event.k) != k {
        return None;
    }
    // A newly received instant may fall inside an already reserved batch.
    // Protect the entire batch until cancellation, but predict only from
    // the prefix that precedes the instant.
    let count = queue
        .iter()
        .take_while(|entry| entry.is_some_and(|hop| !link.pending_map_applies(hop.event.slot)))
        .count();
    (count > 0).then_some(count)
}

pub(super) struct RollingFastlock {
    cache: PinFastlock,
    slots: [Option<Slot>; 8],
    queue: [Option<Hop>; LOOKAHEAD],
    selected: Option<usize>,
    generation: u64,
    next_slot: usize,
    batch: u64,
    first_k: i64,
    pub(super) prestage_install_ns: u64,
    pub(super) prestage_wait_ns: u64,
}

impl RollingFastlock {
    pub(super) fn prepare(owner_cpu: i32) -> Result<Self, i32> {
        let home = pin_profile_home()?;
        let mut cache = PinFastlock::new()?;
        let skip_readback = unsafe { a::pl_t_options_value.rolling_fastlock }
            == crate::pl_terminal_cli::ROLLING_SKIP_READBACK;
        cache.enable_prestage(owner_cpu, skip_readback)?;
        let channels =
            core::array::from_fn::<_, 76, _>(|i| sle_controller::clock::phys_to_rf(i as i32) as u8);
        let calibrated = cache.calibrate(&channels);
        pin_profiles_restore(home)?;
        calibrated?;
        Ok(Self {
            cache,
            slots: [None; 8],
            queue: [None; LOOKAHEAD],
            selected: None,
            generation: 0,
            next_slot: 0,
            batch: 0,
            first_k: -1,
            prestage_install_ns: 0,
            prestage_wait_ns: 0,
        })
    }

    pub(super) fn active(&self) -> bool {
        self.selected.is_some()
    }

    fn cached_slot(
        &self,
        starting_ft2: bool,
        event: Event,
        previous: Option<usize>,
    ) -> Option<usize> {
        self.slots.iter().enumerate().position(|(i, slot)| {
            (!starting_ft2 || i == 0)
                && slot.is_some_and(|s| s.mhz == event.mhz)
                && previous.is_none_or(|from| self.cache.can_follow(i, from))
        })
    }

    fn install_slot(
        &mut self,
        r: &pl::sle_radio_pl_io,
        event: Event,
        previous: Option<usize>,
        starting_ft2: bool,
        protected_mask: u8,
    ) -> Result<usize, i32> {
        let slot = select_eviction_slot(
            self.slots.len(),
            self.next_slot,
            starting_ft2,
            protected_mask,
        )?;
        let channel = u8::try_from(event.mhz - 2402).map_err(|_| INVALID)?;
        let generation = self
            .cache
            .install(r.fd, &r.io_backend, slot, channel, previous)?;
        self.slots[slot] = Some(Slot {
            mhz: event.mhz,
            generation,
        });
        self.next_slot = (slot + 1) % self.slots.len();
        Ok(slot)
    }

    fn cancel(&mut self, r: &pl::sle_radio_pl_io) -> Result<(), i32> {
        if self.queue[0].is_some() {
            timed_recall_cancel(r.fd, &timed_recall_query(r.fd)?)?;
        }
        for hop in self.queue.iter().flatten().copied() {
            let receipt = timed_recall_terminal(r.fd, &r.io_backend, hop.id, 5)?;
            if discard_receipt(&hop, &receipt)? {
                // CANCEL drains the tail, but cannot undo a recall which
                // already started and settled. Track the actual selected slot.
                self.selected = Some(hop.slot);
            }
            let rc = timed_recall_ack(r.fd, &r.io_backend, hop.id);
            if rc != 0 {
                return Err(rc);
            }
        }
        self.queue.fill(None);
        Ok(())
    }

    pub(super) fn arm(
        &mut self,
        r: &mut pl::sle_radio_pl_io,
        link: &Link,
        k: i64,
        observe: bool,
    ) -> Result<bool, i32> {
        self.prestage_install_ns = 0;
        self.prestage_wait_ns = 0;
        let current = link.event(k);
        let starting_ft2 = r.connection_format == 1 && !self.active();
        if self.queue[0].is_some_and(|hop| {
            self.generation != link.config_generation
                || hop.event.k != current.k
                || hop.event.mhz != current.mhz
                || hop.event.slot != current.slot
        }) {
            self.cancel(r)?;
        }
        self.generation = link.config_generation;
        let first = self.queue.iter().flatten().count();
        // The handoff already staged its first FT2 hop. Service it before
        // spending time on the next IIO slot loads.
        if r.connection_format == 1 && k == self.first_k && first != 0 {
            return Ok(true);
        }
        let depth = if self.first_k < 0 {
            1
        } else if r.connection_format == 1 {
            // Grow the queue without spending several IIO profile loads
            // before the event which is already due.
            LOOKAHEAD.min(first + 2)
        } else {
            FT1_LOOKAHEAD
        };
        let mut pending = self.queue;
        let mut entries = [pl::slio_radio_batch_entry::default(); LOOKAHEAD];
        let mut staged = first;
        let current_submit = ns(current.t_ns, e::RADIO_FS)
            - i64::from(pl::SLE_PL_IO_EVENT_GUARD)
            - i64::from(a::PEER_WINDOW_US) * 4;
        for (i, entry) in entries.iter_mut().enumerate().take(depth).skip(first) {
            let event = link.event(k + i as i64);
            // Keep old-generation reservations strictly before the instant.
            // Only prestage may look beyond it, without issuing a recall.
            if r.connection_format == 1 && i > 0 && link.pending_map_applies(event.slot) {
                break;
            }
            let previous = i
                .checked_sub(1)
                .and_then(|j| pending[j])
                .map(|hop| hop.slot)
                .or(self.selected);
            let cached = self.cached_slot(starting_ft2, event, previous);
            if cached.is_none() && r.connection_format == 1 && i > 0 {
                let mut now = 0;
                let rc = unsafe { crate::pl_radio::sle_radio_pl_io_now(r, &mut now) };
                if rc != 0 {
                    return Err(rc);
                }
                if !allow_arm_install(r.connection_format, i, current_submit, now) {
                    break;
                }
            }
            let sync = ns(event.t_ns, e::RADIO_FS);
            let grant = ns(link.event_grant_ns(k + i as i64), e::RADIO_FS);
            let previous_end = i.checked_sub(1).and_then(|j| pending[j]).map(|hop| hop.end);
            let previous_end = if r.connection_format == 1 && previous_end.is_none() {
                if k + i as i64 == 0 {
                    // The first slot is installed and enabled after the A1 reply.
                    Some(native_first_ft2_recall(r, sync).ok_or(TIME)?)
                } else {
                    let k = k + i as i64 - 1;
                    let prior_end = ns(link.event(k).t_ns, e::RADIO_FS)
                        + ns(link.event_grant_ns(k), e::RADIO_FS)
                        + FT2_ANCHOR_MARGIN;
                    Some(hardware(r, u64::try_from(prior_end).map_err(|_| TIME)?).ok_or(TIME)?)
                }
            } else {
                previous_end
            };
            let (recall, ready, end) = recall_times(r, sync, grant, previous_end)?;
            if i == 0 && cached.is_none() && r.connection_format == 1 && !starting_ft2 {
                let mut now = 0;
                let rc = unsafe { crate::pl_radio::sle_radio_pl_io_now(r, &mut now) };
                if rc != 0 {
                    return Err(rc);
                }
                if recall_elapsed(r, now, recall) {
                    return Ok(false);
                }
            }
            if i > 0 && pending[i - 1].is_some_and(|hop| recall < hop.end) {
                // Do not program a profile over an outstanding receive/reply
                // window. This is an admission failure, not a shorter guard.
                return Err(INVALID);
            }
            let slot = match cached {
                Some(slot) => slot,
                None => self.install_slot(
                    r,
                    event,
                    previous,
                    starting_ft2,
                    queued_mask(self.selected, &pending),
                )?,
            };
            if !self.active() && !starting_ft2 {
                if slot != 0 {
                    return Err(INVALID);
                }
                // STOP must restore ordinary LO even if pin setup fails partway.
                self.selected = Some(slot);
                self.cache.enable((event.mhz - 2402) as u8)?;
            }
            let id = r
                .io_backend
                .radio_command
                .checked_add(1)
                .ok_or(-(pl::EOVERFLOW as i32))?;
            r.io_backend.radio_command = id;
            *entry = pl::slio_radio_batch_entry {
                event_id: id.to_le(),
                recall_at: recall.to_le(),
                ready_by: ready.to_le(),
                event_end: end.to_le(),
                slot_gen: self.slots[slot].ok_or(STALE)?.generation.to_le(),
                slot: slot as u8,
                rf_channel: (event.mhz - 2402) as u8,
                reserved: 0,
            };
            pending[i] = Some(Hop {
                event,
                slot,
                id,
                recall,
                end,
            });
            staged += 1;
        }
        if first < staged {
            self.batch += 1;
            match timed_recall_batch(
                r.fd,
                &r.io_backend,
                self.batch,
                self.generation,
                &entries[first..staged],
            ) {
                Ok(()) => self.queue = pending,
                Err(TIME) if first == 0 => return Ok(false),
                Err(TIME) => (),
                Err(rc) => return Err(rc),
            }
        }
        if starting_ft2 {
            // An uncommitted reservation must leave both LOs in ordinary mode.
            // From this point cleanup owns the switch even if IIO fails halfway.
            self.selected = Some(0);
            self.cache.enable_loaded_slot_zero()?;
        }
        if self.first_k < 0 {
            self.first_k = k;
        }
        if observe && k - self.first_k < 40 {
            let event = current;
            let hop = self.queue[0].ok_or(STALE)?;
            let mut now = 0;
            let before = crate::pl_radio::mono_ns();
            let rc = unsafe { crate::pl_radio::sle_radio_pl_io_now(r, &mut now) };
            let host_sample_time = before + (crate::pl_radio::mono_ns() - before) / 2;
            if rc != 0 {
                return Err(rc);
            }
            unsafe {
                if k == self.first_k {
                    os::printf(
                        c"observer_sequence k=%lld mono_ns=%llu until_us=%lld period_us=%lld channels=".as_ptr(),
                        k,
                        host_sample_time,
                        (ns(event.t_ns, e::RADIO_FS) - now) / 4,
                        i64::from(link.s.period_slots) * link.s.slot_ns / 1000,
                    );
                    for i in 0..40 {
                        os::printf(c" %d".as_ptr(), link.event(k + i).mhz);
                    }
                    os::printf(c"\n".as_ptr());
                }
            }
            unsafe {
                os::printf(
                    c"observer_hop k=%lld mhz=%d seed=%u lid=%06x crc=%06x until_us=%lld apply=%llu slot=%u slot_gen=%u\n".as_ptr(),
                    k, event.mhz, u32::from(event.white_seed), link.s.lid, link.crc_init & 0xffffff,
                    (ns(event.t_ns, e::RADIO_FS) - now) / 4, hop.recall,
                    hop.slot as u32, self.slots[hop.slot].ok_or(STALE)?.generation,
                );
                os::fflush(os::stdout);
            }
        }
        Ok(true)
    }

    pub(super) fn prestage(
        &mut self,
        r: &pl::sle_radio_pl_io,
        link: &Link,
        k: i64,
    ) -> Result<bool, i32> {
        if r.connection_format != 1 || !self.active() || self.generation != link.config_generation {
            return Ok(false);
        }
        let Some(queued) = prestage_queued(&self.queue, k, link) else {
            return Ok(false);
        };
        let mut previous = self.queue[queued - 1].map(|hop| hop.slot).or(self.selected);
        let mut protected = queued_mask(self.selected, &self.queue);
        for i in queued..=LOOKAHEAD {
            let event = link.profile_event(k + i as i64);
            if let Some(slot) = self.cached_slot(false, event, previous) {
                protected |= 1u8 << slot;
                previous = Some(slot);
                continue;
            }
            // A pending update can invalidate the prediction. Never pin a
            // speculative frequency across that change or add a reservation.
            if link.pend_map.active == 0 && link.pend_param.active == 0 && link.phy_pending == 0 {
                let future = (1..=self.slots.len()).map(|j| link.event(k + (i + j) as i64).mhz);
                protected = protect_upcoming(&self.slots, protected, future);
            }
            let slot = select_eviction_slot(self.slots.len(), self.next_slot, false, protected)?;
            let channel = u8::try_from(event.mhz - 2402).map_err(|_| INVALID)?;
            self.cache
                .start_install(r.fd, &r.io_backend, slot, channel, previous)?;
            self.slots[slot] = None;
            return Ok(true);
        }
        Ok(false)
    }

    pub(super) fn finish_prestage(&mut self, fd: i32, commit: bool) -> Result<(), i32> {
        let start = crate::pl_radio::mono_ns();
        if let Some((slot, mhz, generation, elapsed)) = self.cache.finish_install(fd, commit)? {
            self.prestage_install_ns = elapsed;
            self.prestage_wait_ns = crate::pl_radio::mono_ns().saturating_sub(start);
            self.slots[slot] = Some(Slot { mhz, generation });
            self.next_slot = (slot + 1) % self.slots.len();
        }
        Ok(())
    }

    pub(super) fn ready_sample(&self, r: &pl::sle_radio_pl_io) -> Result<i64, i32> {
        let hop = self.queue[0].ok_or(STALE)?;
        let ready = hop.recall + u64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES);
        Ok(logical(r, ready as i64))
    }

    pub(super) fn ready(
        &mut self,
        r: &mut pl::sle_radio_pl_io,
    ) -> Result<Option<pl::slio_radio>, i32> {
        let hop = self.queue[0].ok_or(STALE)?;
        let receipt = match timed_recall_wait(r.fd, &r.io_backend, hop.id, hop.recall, false, 12) {
            Ok(receipt) => receipt,
            Err(TIME) => {
                let late = timed_recall_query(r.fd)?;
                if late.command_id != hop.id || late.error != TIME || late.started != 0 {
                    return Err(TIME);
                }
                self.finish_prestage(r.fd, false)?;
                self.retire(r, &late)?;
                return Ok(None);
            }
            Err(error) => return Err(error),
        };
        if receipt.rx_slot as usize != hop.slot || receipt.tx_slot as usize != hop.slot {
            return Err(STALE);
        }
        self.selected = Some(hop.slot);
        r.rx_mhz = hop.event.mhz;
        r.tx_mhz = hop.event.mhz;
        Ok(Some(receipt))
    }

    pub(super) fn retire(
        &mut self,
        r: &pl::sle_radio_pl_io,
        receipt: &pl::slio_radio,
    ) -> Result<(), i32> {
        let rc = timed_recall_ack(r.fd, &r.io_backend, receipt.command_id);
        if rc != 0 {
            return Err(rc);
        }
        self.queue.rotate_left(1);
        self.queue[LOOKAHEAD - 1] = None;
        Ok(())
    }
}

fn discard_receipt(hop: &Hop, receipt: &pl::slio_radio) -> Result<bool, i32> {
    if receipt.started == 0 && matches!(receipt.error, TIME | CANCELED) {
        return Ok(false);
    }
    if receipt.started == 1
        && receipt.error == 0
        && receipt.first_sample == hop.recall
        && receipt.last_sample == hop.recall + u64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES)
        && receipt.rx_slot as usize == hop.slot
        && receipt.tx_slot as usize == hop.slot
    {
        return Ok(true);
    }
    Err(if receipt.error == 0 {
        -(pl::EIO as i32)
    } else {
        receipt.error
    })
}

pub(super) fn apply_receipt(
    r: &pl::sle_radio_pl_io,
    event: &mut pl::slio_event,
    receipt: &pl::slio_radio,
) {
    let hz = u64::from_le(event.frequency_hz);
    crate::pl_fastlock::timed_event_fields(event, receipt, hz);
    // The reservation retains its native timestamp through a small tracking
    // correction to the next event's logical anchor.
    event.hop_start_sample = (logical(r, receipt.hop_start_sample as i64) as u64).to_le();
    event.radio_ready_by_sample = (logical(r, receipt.deadline_sample as i64) as u64).to_le();
}

pub(super) unsafe fn stop(r: &mut pl::sle_radio_pl_io) -> i32 {
    unsafe {
        if r.io_backend.session == 0 {
            return 0;
        }
        let mut held = pl::slio_stop::default();
        let rc = crate::pl_probe_recovery::recovery_stop(r.fd, &mut r.io_backend, &mut held);
        if rc != 0 {
            return rc;
        }
        crate::pl_receipts::sle_io_retained_dispose(
            r.fd,
            &mut r.io_backend,
            pl::SLIO_CONSUME_STOP,
            pl::slio_ref {
                id: held.h.command_id,
                generation: 1u32.to_le(),
                kind: (pl::SLIO_STOP as u16).to_le(),
                ..Default::default()
            },
        )
    }
}

pub(super) unsafe fn restore(r: &mut a::sle_radio_pl_io) -> i32 {
    match pin_profiles_restore([r.initial_rx_hz, r.initial_tx_hz]) {
        Ok(()) => {
            r.restore_lo = 0;
            0
        }
        Err(rc) => rc,
    }
}

pub(super) unsafe fn pair_ready(p: *mut a::pl_t_app) -> bool {
    unsafe {
        crate::pair_runtime::terminal_runtime_encrypted((&raw const (*p).pairing).cast()) != 0
    }
}

#[cfg(test)]
mod tests {
    extern crate std;

    use super::*;
    use std::boxed::Box;

    #[test]
    fn cancel_drains_a_settled_head_without_reusing_its_slot() {
        let hop = Hop {
            event: Event::default(),
            slot: 3,
            id: 7,
            recall: 100_000,
            end: 160_000,
        };
        let mut receipt = pl::slio_radio {
            started: 1,
            first_sample: hop.recall,
            last_sample: hop.recall + u64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES),
            rx_slot: 3,
            tx_slot: 3,
            ..Default::default()
        };
        assert_eq!(discard_receipt(&hop, &receipt), Ok(true));
        receipt.tx_slot = 4;
        assert!(discard_receipt(&hop, &receipt).is_err());
        receipt.started = 0;
        receipt.error = CANCELED;
        assert_eq!(discard_receipt(&hop, &receipt), Ok(false));
        receipt.error = TIME;
        assert_eq!(discard_receipt(&hop, &receipt), Ok(false));
        receipt.started = 1;
        assert_eq!(discard_receipt(&hop, &receipt), Err(TIME));
    }

    #[test]
    fn seal_starts_after_the_recall_idle_check_for_every_sample_phase() {
        for phase in 0..4 {
            let apply = 320_000 + phase;
            let ready = apply + i64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES);
            let seal = seal_after_recall(ready / 4) * 4;
            assert!((1..=4).contains(&(seal - apply)));
            assert!(seal < ready);
        }
    }

    #[test]
    fn cached_reply_needs_a_full_preparation_lead_and_a_bound_session() {
        let mut radio = unsafe { Box::<pl::sle_radio_pl_io>::new_zeroed().assume_init() };
        radio.connection_format = 1;
        radio.connection_bw = 2;
        radio.io_backend.phy_profile = pl::SLIO_PHY_FT2_4M;
        radio.io_backend.security.id = 1;
        radio.io_backend.cached_reply_active = 1;
        let full = pl::SLE_PL_IO_EVENT_GUARD;
        let lead = i64::from(full);
        assert_eq!(event_guard(&radio, Some(lead), lead), full);
        radio.io_backend.cached_reply_capable = 1;
        assert_eq!(event_guard(&radio, None, lead), full);
        assert_eq!(event_guard(&radio, Some(lead - 1), lead), full);
        assert_eq!(event_guard(&radio, Some(lead), lead + 1), full);
        assert_eq!(event_guard(&radio, Some(lead), lead), CACHED_FIRE_GUARD);
        radio.io_backend.security.id = 0;
        assert_eq!(event_guard(&radio, Some(lead), lead), full);
        let mut link = unsafe { Box::<Link>::new_zeroed().assume_init() };
        link.s.slot_ns = BASE_SLOT_NS;
        link.s.period_slots = 42;
        assert!(!ft2_period_fits(&link, 3_000_000, full));
        assert!(ft2_period_fits(&link, 3_000_000, CACHED_FIRE_GUARD));
        link.s.period_slots = 41;
        assert!(!ft2_period_fits(&link, 3_000_000, CACHED_FIRE_GUARD));
    }

    #[test]
    fn ft2_keeps_the_radio_guard_and_room_to_submit() {
        let mut radio = unsafe { Box::<pl::sle_radio_pl_io>::new_zeroed().assume_init() };
        radio.io_backend.sample_scale = 4;
        let sync = 100_000;
        let grant = 3_500;
        let (ft1, ready, end) = recall_times(&radio, sync, grant, None).unwrap();
        assert_eq!((ft1, ready, end), (336_000, 352_000, 422_000));
        radio.connection_format = 1;
        let (start, ready, end) = recall_times(&radio, sync, grant, None).unwrap();
        let (next_start, next_ready, _) =
            recall_times(&radio, sync + 5_000 * 4, grant, Some(end)).unwrap();
        assert_eq!((start, ready, end), (320_000, 336_000, 416_000));
        assert_eq!(next_start, end);
        assert_eq!(next_ready - next_start, 16_000);
        let submit =
            sync as u64 - u64::from(pl::SLE_PL_IO_EVENT_GUARD) - u64::from(a::PEER_WINDOW_US) * 4;
        assert!(ready < 4 * submit);
        assert!(next_ready < 4 * (submit + 5_000 * 4));
        assert_eq!(
            recall_times(&radio, sync + 2_500 * 4, grant, Some(end)),
            Err(INVALID)
        );
    }

    #[test]
    fn next_hop_handoff_has_time_for_the_initial_slot_load() {
        let mut radio = unsafe { Box::<pl::sle_radio_pl_io>::new_zeroed().assume_init() };
        radio.io_backend.sample_scale = 4;
        radio.connection_format = 1;
        let sync = 100_000;
        // The old path could have less than one measured profile-load
        // budget before its requested recall. Retarget without shrinking it.
        let (current, _, _) = recall_times(&radio, sync, 4_500, None).unwrap();
        let now = current - 3_000 * 16;
        let budget = REFILL_BUDGET_US as u64 * 16;
        assert!(current - now < budget);
        let (next, ready, _) = recall_times(&radio, sync + 12_500 * 4, 4_500, None).unwrap();
        assert!(next - now > budget);
        assert_eq!(ready - next, u64::from(pl::SLIO_FASTLOCK_SETTLE_SAMPLES));
    }

    #[test]
    fn stale_head_check_keeps_unaligned_and_future_recalls() {
        let mut radio = unsafe { Box::<pl::sle_radio_pl_io>::new_zeroed().assume_init() };
        radio.io_backend.sample_scale = 4;
        radio.logical_bias = 7;
        assert!(!recall_elapsed(&radio, 92, 400));
        assert!(recall_elapsed(&radio, 93, 400));
        assert!(!recall_elapsed(&radio, 93, 401));
        assert!(recall_elapsed(&radio, 94, 401));
        assert!(!recall_elapsed(&radio, 94, 401 + 5375 * 16));
    }

    #[test]
    fn ft2_arm_gates_cache_miss_installs_after_head() {
        let submit = 100_000;
        assert!(allow_arm_install(1, 0, submit, submit - 2_400 * 4));
        assert!(!allow_arm_install(1, 1, submit, submit - 2_400 * 4));
        assert!(allow_arm_install(
            1,
            1,
            submit,
            submit - REFILL_BUDGET_US * 4
        ));
        assert!(allow_arm_install(0, 1, submit, submit - 2_400 * 4));
    }

    #[test]
    fn prefetch_keeps_nearest_reuse_without_starving_install() {
        let slots = core::array::from_fn(|i| {
            Some(Slot {
                mhz: 2402 + i as i32,
                generation: 1,
            })
        });
        let near = [2405, 2403, 2406, 2404];
        let mask = protect_upcoming(&slots, 0b1110_0001, near.into_iter());
        assert_eq!(select_eviction_slot(8, 1, false, mask), Ok(2));
        for pinned in 0..=u8::MAX {
            let mask = protect_upcoming(&slots, pinned, (2402..2410).rev());
            assert_eq!(mask & pinned, pinned);
            assert_eq!(mask == u8::MAX, pinned == u8::MAX);
        }
    }

    #[test]
    fn prestage_protects_selected_queued_and_cached_slots() {
        let mut queue = [None; LOOKAHEAD];
        let mut link = unsafe { Box::<Link>::new_zeroed().assume_init() };
        assert_eq!(prestage_queued(&queue, 42, &link), None);
        let hop = |k, slot| {
            Some(Hop {
                event: Event {
                    k,
                    slot: k * 40,
                    ..Default::default()
                },
                slot,
                id: 0,
                recall: 0,
                end: 0,
            })
        };
        queue[0] = hop(42, 7);
        queue[1] = hop(43, 0);
        assert_eq!(prestage_queued(&queue, 41, &link), None);
        assert_eq!(prestage_queued(&queue, 42, &link), Some(2));
        link.pend_map.active = 1;
        link.pend_map.instant = 43 * 40;
        assert_eq!(prestage_queued(&queue, 42, &link), Some(1));
        assert_eq!(queued_mask(Some(6), &queue), 0b1100_0001);
        let protected = queued_mask(Some(6), &queue) | (1u8 << 1);
        assert_eq!(select_eviction_slot(8, 6, false, protected), Ok(2));
        assert_eq!(
            select_eviction_slot(8, 0, false, 0xff),
            Err(-(pl::ENOBUFS as i32))
        );
    }
}
