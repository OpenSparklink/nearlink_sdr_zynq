// SPDX-License-Identifier: AGPL-3.0-only

//! PS admission and calendar planning for up to eight periodic connections
//! sharing one PL executor. Times are nanoseconds on the same monotonic clock
//! as the link schedule.
use super::{
    admission,
    clock::{BASE_SLOT_NS, Event, PREAMBLE_NS, Schedule},
    profile::TxIndication,
};

pub const MAX_SLOTS: usize = 8;

/// Worst-case time per event, including changes between connections.
#[derive(Clone, Copy)]
pub struct Overhead {
    pub handoff_ns: i64,
    pub retune_settle_ns: i64,
    pub submit_guard_ns: i64,
    pub retire_ns: i64,
}

#[derive(Clone, Copy)]
pub struct Connection<'a> {
    pub id: u64,
    pub slot: u8,
    pub anchor_sync_ns: i64,
    pub indication: &'a TxIndication,
    pub overhead: Overhead,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Refusal {
    Profile(i32),
    Identity,
    Range,
    OverBudget,
    Conflict,
    Late,
}

/// Half-open `[start_ns, end_ns)` interval free of all periodic reservations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Gap {
    pub start_ns: i64,
    pub end_ns: i64,
}

#[derive(Clone, Copy)]
struct Reservation {
    id: u64,
    slot: u8,
    link: Schedule,
    period: i64,
    first_dispatch: i64,
    lead: i64,
    guard: i64,
    first_window: i64,
    window: i64,
    occupied: i64,
}

impl Reservation {
    fn new(c: Connection<'_>) -> Result<Self, Refusal> {
        let p = c.indication;
        let rc = admission::admit(p, 1);
        if rc != admission::OK {
            return Err(Refusal::Profile(rc));
        }
        if c.id == 0 || usize::from(c.slot) >= MAX_SLOTS {
            return Err(Refusal::Identity);
        }
        let h = c.overhead;
        if c.anchor_sync_ns < 0
            || [
                h.handoff_ns,
                h.retune_settle_ns,
                h.submit_guard_ns,
                h.retire_ns,
            ]
            .iter()
            .any(|&x| x < 0)
        {
            return Err(Refusal::Range);
        }
        let first_sync = c
            .anchor_sync_ns
            .checked_add(i64::from(p.start_offset_us) * 1000)
            .ok_or(Refusal::Range)?;
        let lead = h
            .handoff_ns
            .checked_add(h.retune_settle_ns)
            .and_then(|n| n.checked_add(h.submit_guard_ns))
            .ok_or(Refusal::Range)?;
        let first_dispatch = first_sync
            .checked_sub(PREAMBLE_NS)
            .and_then(|n| n.checked_sub(lead))
            .filter(|&n| n >= 0)
            .ok_or(Refusal::Range)?;
        let window = (i64::from(p.first_max_time_offset) + i64::from(p.second_max_time_offset) + 2)
            * BASE_SLOT_NS;
        let occupied = lead
            .checked_add(window)
            .and_then(|n| n.checked_add(h.retire_ns))
            .ok_or(Refusal::Range)?;
        let mut link = Schedule::default();
        if link.init(c.anchor_sync_ns, p) != 0 {
            return Err(Refusal::Range);
        }
        let period = i64::from(link.period_slots) * link.slot_ns;
        if occupied > period {
            return Err(Refusal::OverBudget);
        }
        first_dispatch.checked_add(occupied).ok_or(Refusal::Range)?;
        Ok(Self {
            id: c.id,
            slot: c.slot,
            link,
            period,
            first_dispatch,
            lead,
            guard: h.submit_guard_ns,
            first_window: (1 + i64::from(p.first_max_time_offset)) * BASE_SLOT_NS,
            window,
            occupied,
        })
    }

    fn dispatch_at(&self, k: u32) -> Result<i64, Refusal> {
        self.period
            .checked_mul(i64::from(k))
            .and_then(|n| self.first_dispatch.checked_add(n))
            .ok_or(Refusal::Range)
    }

    fn first_event_ending_after(&self, t_ns: i64) -> Result<u32, Refusal> {
        let first_end = self.first_dispatch + self.occupied;
        if first_end > t_ns {
            return Ok(0);
        }
        let delta = t_ns - first_end;
        let k = (delta / self.period).checked_add(1).ok_or(Refusal::Range)?;
        u32::try_from(k).map_err(|_| Refusal::Range)
    }

    fn plan(&self, stream: usize, k: u32, dispatch_ns: i64) -> Result<PlannedEvent, Refusal> {
        let released_ns = dispatch_ns
            .checked_add(self.occupied)
            .ok_or(Refusal::Range)?;
        let air_start_ns = dispatch_ns + self.lead;
        Ok(PlannedEvent {
            stream,
            connection: self.id,
            context_slot: self.slot,
            event: self.link.event(k),
            dispatch_ns,
            submit_by_ns: air_start_ns - self.guard,
            air_start_ns,
            first_window_end_ns: air_start_ns + self.first_window,
            end_ns: air_start_ns + self.window,
            released_ns,
        })
    }
}

// Differences between starts cover one residue class modulo gcd(periods).
// Checking both directions includes the next cycle without expanding an LCM.
fn overlap(a: i64, pa: i64, wa: i64, b: i64, pb: i64, wb: i64) -> bool {
    let (mut g, mut r) = (pa, pb);
    while r != 0 {
        (g, r) = (r, g % r);
    }
    let phase = (b - a).rem_euclid(g);
    phase < wa || g - phase < wb
}

struct Entry {
    reservation: Reservation,
    next_k: u32,
}

/// Dynamic periodic calendar covering up to eight PL context slots.
#[derive(Default)]
pub struct Calendar {
    slots: [Option<Entry>; MAX_SLOTS],
}

impl Calendar {
    pub const fn new() -> Self {
        Self {
            slots: [const { None }; MAX_SLOTS],
        }
    }

    pub fn active_count(&self) -> usize {
        self.slots.iter().filter(|e| e.is_some()).count()
    }

    pub fn slot_connection(&self, slot: u8) -> Option<u64> {
        self.slots
            .get(usize::from(slot))
            .and_then(|e| e.as_ref().map(|x| x.reservation.id))
    }

    pub fn next_ordinal(&self, slot: u8) -> Option<u32> {
        self.slots
            .get(usize::from(slot))
            .and_then(|e| e.as_ref().map(|x| x.next_k))
    }

    fn validate_candidate(&self, conn: Connection<'_>) -> Result<Reservation, Refusal> {
        let candidate = Reservation::new(conn)?;
        if self.slots[usize::from(candidate.slot)].is_some() {
            return Err(Refusal::Identity);
        }
        for existing in self.slots.iter().flatten() {
            let r = &existing.reservation;
            if r.id == candidate.id {
                return Err(Refusal::Identity);
            }
            if overlap(
                r.first_dispatch,
                r.period,
                r.occupied,
                candidate.first_dispatch,
                candidate.period,
                candidate.occupied,
            ) {
                return Err(Refusal::Conflict);
            }
        }
        Ok(candidate)
    }

    /// Check whether a new periodic connection fits alongside all active links
    /// without mutating the calendar.
    pub fn can_admit(&self, conn: Connection<'_>) -> Result<(), Refusal> {
        self.validate_candidate(conn).map(|_| ())
    }

    /// Admit a new periodic connection into its declared PL context slot.
    pub fn admit(&mut self, conn: Connection<'_>) -> Result<(), Refusal> {
        let reservation = self.validate_candidate(conn)?;
        let slot = usize::from(reservation.slot);
        self.slots[slot] = Some(Entry {
            reservation,
            next_k: 0,
        });
        Ok(())
    }

    /// Remove one link by PL context slot without disturbing other links.
    pub fn remove_slot(&mut self, slot: u8) -> bool {
        self.slots
            .get_mut(usize::from(slot))
            .and_then(Option::take)
            .is_some()
    }

    /// Remove one link by connection ID and return its freed slot.
    pub fn remove_connection(&mut self, id: u64) -> Option<u8> {
        for (idx, entry) in self.slots.iter_mut().enumerate() {
            if entry.as_ref().is_some_and(|e| e.reservation.id == id) {
                *entry = None;
                return Some(idx as u8);
            }
        }
        None
    }

    /// Peek at the earliest pending handoff across all active slots.
    /// `PlannedEvent::stream` holds the PL context slot index `0..8`.
    pub fn next_event(&self, now_ns: i64) -> Result<Option<PlannedEvent>, Refusal> {
        if now_ns < 0 {
            return Err(Refusal::Range);
        }
        let mut earliest: Option<(usize, i64)> = None;
        for (slot, entry) in self.slots.iter().enumerate() {
            let Some(e) = entry else {
                continue;
            };
            let dispatch = e.reservation.dispatch_at(e.next_k)?;
            if earliest.is_none_or(|(_, best)| dispatch < best) {
                earliest = Some((slot, dispatch));
            }
        }
        let Some((slot, dispatch_ns)) = earliest else {
            return Ok(None);
        };
        if now_ns > dispatch_ns {
            return Err(Refusal::Late);
        }
        let entry = self.slots[slot].as_ref().unwrap();
        entry
            .reservation
            .plan(slot, entry.next_k, dispatch_ns)
            .map(Some)
    }

    /// Advance one slot's event ordinal after the executor accepts that event.
    pub fn commit(&mut self, slot: u8, event_k: u32) -> Result<(), Refusal> {
        let entry = self
            .slots
            .get_mut(usize::from(slot))
            .and_then(Option::as_mut)
            .ok_or(Refusal::Identity)?;
        if entry.next_k != event_k {
            return Err(Refusal::Identity);
        }
        entry.next_k = entry.next_k.checked_add(1).ok_or(Refusal::Range)?;
        Ok(())
    }

    /// Shift one link's timing while preserving disjoint periodic reservations.
    pub fn adjust_anchor(&mut self, slot: u8, delta_ns: i64) -> Result<(), Refusal> {
        let slot = usize::from(slot);
        let entry = self
            .slots
            .get(slot)
            .and_then(Option::as_ref)
            .ok_or(Refusal::Identity)?;
        let mut r = entry.reservation;
        r.first_dispatch = r
            .first_dispatch
            .checked_add(delta_ns)
            .filter(|&n| n >= 0)
            .ok_or(Refusal::Range)?;
        r.link.t0_ns = r.link.t0_ns.checked_add(delta_ns).ok_or(Refusal::Range)?;
        r.first_dispatch
            .checked_add(r.occupied)
            .ok_or(Refusal::Range)?;
        r.dispatch_at(entry.next_k)?
            .checked_add(r.occupied)
            .ok_or(Refusal::Range)?;
        for other in self.slots.iter().flatten() {
            let o = &other.reservation;
            if o.slot != r.slot
                && overlap(
                    r.first_dispatch,
                    r.period,
                    r.occupied,
                    o.first_dispatch,
                    o.period,
                    o.occupied,
                )
            {
                return Err(Refusal::Conflict);
            }
        }
        self.slots[slot].as_mut().unwrap().reservation = r;
        Ok(())
    }

    /// Find the earliest half-open gap in `[now_ns, limit_ns]` of at least
    /// `min_duration_ns` that overlaps no periodic reservation (for example,
    /// to insert an advertising/access window while links are active).
    pub fn next_gap(
        &self,
        now_ns: i64,
        min_duration_ns: i64,
        limit_ns: i64,
    ) -> Result<Option<Gap>, Refusal> {
        if now_ns < 0 || min_duration_ns <= 0 || limit_ns < now_ns {
            return Err(Refusal::Range);
        }
        let mut cursor = now_ns;
        loop {
            if limit_ns - cursor < min_duration_ns {
                return Ok(None);
            }
            let mut pushed = false;
            let mut next_busy: Option<(i64, i64)> = None;
            for entry in self.slots.iter().flatten() {
                let r = &entry.reservation;
                let k = r.first_event_ending_after(cursor)?;
                let start = r.dispatch_at(k)?;
                let end = start.checked_add(r.occupied).ok_or(Refusal::Range)?;
                if start <= cursor {
                    cursor = end;
                    pushed = true;
                } else if next_busy.is_none_or(|(best_start, _)| start < best_start) {
                    next_busy = Some((start, end));
                }
            }
            if pushed {
                continue;
            }
            let gap_end = match next_busy {
                Some((start, _)) if start < limit_ns => start,
                _ => limit_ns,
            };
            if gap_end - cursor >= min_duration_ns {
                return Ok(Some(Gap {
                    start_ns: cursor,
                    end_ns: gap_end,
                }));
            }
            match next_busy {
                Some((_, end)) if end <= limit_ns => cursor = end,
                _ => return Ok(None),
            }
        }
    }
}

pub struct DualSchedule {
    links: [Reservation; 2],
}

pub struct PlannedEvent {
    pub stream: usize,
    pub connection: u64,
    pub context_slot: u8,
    pub event: Event,
    pub dispatch_ns: i64,
    pub submit_by_ns: i64,
    pub air_start_ns: i64,
    pub first_window_end_ns: i64,
    pub end_ns: i64,
    pub released_ns: i64,
}

impl DualSchedule {
    pub fn admit(first: Connection<'_>, second: Connection<'_>) -> Result<Self, Refusal> {
        if first.id == second.id || first.slot == second.slot {
            return Err(Refusal::Identity);
        }
        let a = Reservation::new(first)?;
        let b = Reservation::new(second)?;
        if overlap(
            a.first_dispatch,
            a.period,
            a.occupied,
            b.first_dispatch,
            b.period,
            b.occupied,
        ) {
            return Err(Refusal::Conflict);
        }
        Ok(Self { links: [a, b] })
    }

    /// Peek at the next required handoff. The caller advances only the
    /// returned stream's index after admission by the executor.
    pub fn next(&self, indices: [u32; 2], now_ns: i64) -> Result<PlannedEvent, Refusal> {
        if now_ns < 0 {
            return Err(Refusal::Range);
        }
        let starts = [
            self.links[0].dispatch_at(indices[0])?,
            self.links[1].dispatch_at(indices[1])?,
        ];
        let stream = usize::from(starts[1] < starts[0]);
        let r = &self.links[stream];
        let dispatch_ns = starts[stream];
        if now_ns > dispatch_ns {
            return Err(Refusal::Late);
        }
        r.plan(stream, indices[stream], dispatch_ns)
    }
}
