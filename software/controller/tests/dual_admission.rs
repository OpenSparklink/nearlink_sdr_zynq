// SPDX-License-Identifier: AGPL-3.0-only

use sle_controller::{
    clock::{BASE_SLOT_NS, PREAMBLE_NS},
    profile::TxIndication,
    schedule::{Calendar, Connection, DualSchedule, Gap, MAX_SLOTS, Overhead, Refusal},
};

fn link(period: u16) -> TxIndication {
    let mut map = [0; 25];
    map[0] = 6;
    TxIndication {
        sched_slot: 4,
        group_period_slots: period,
        event_period_slots: period,
        event_count: 1,
        first_pdu_max: 1,
        second_pdu_max: 1,
        first_pilot: 3,
        second_pilot: 3,
        first_feedback: 26,
        second_feedback: 7,
        first_lid: 1,
        second_lid: 1,
        hop_map: map,
        hop_map_len: 10,
        timeout_10ms: 1,
        ..Default::default()
    }
}

#[test]
fn recurring_admission_matches_interval_enumeration() {
    // The independent oracle enumerates a common cycle in 125-us units,
    // including the wrap to the first event of the next cycle.
    for pa in 5..=12 {
        for pb in 5..=12 {
            let (a, b) = (link(pa), link(pb));
            let first = Connection {
                id: 1,
                slot: 1,
                anchor_sync_ns: PREAMBLE_NS,
                indication: &a,
                overhead: Overhead {
                    handoff_ns: 0,
                    retune_settle_ns: 0,
                    submit_guard_ns: 0,
                    retire_ns: 0,
                },
            };
            for wa in 2..=4 {
                let first = Connection {
                    overhead: Overhead {
                        retire_ns: (wa - 2) * BASE_SLOT_NS,
                        ..first.overhead
                    },
                    ..first
                };
                for wb in 2..=4 {
                    for phase in 0..i64::from(pb) {
                        let second = Connection {
                            id: 2,
                            slot: 6,
                            anchor_sync_ns: PREAMBLE_NS + phase * BASE_SLOT_NS,
                            indication: &b,
                            overhead: Overhead {
                                retire_ns: (wb - 2) * BASE_SLOT_NS,
                                ..first.overhead
                            },
                        };
                        let collision = (0..=i64::from(pb)).any(|ka| {
                            let start_a = ka * i64::from(pa);
                            (0..=i64::from(pa)).any(|kb| {
                                let start_b = phase + kb * i64::from(pb);
                                start_a < start_b + wb && start_b < start_a + wa
                            })
                        });
                        assert_eq!(
                            DualSchedule::admit(first, second).err(),
                            collision.then_some(Refusal::Conflict),
                            "periods {pa}/{pb}, widths {wa}/{wb}, phase {phase}"
                        );
                    }
                }
            }
        }
    }
}

fn bounded_profile(period: u16, offset: u16) -> TxIndication {
    TxIndication {
        first_max_time_offset: offset,
        second_max_time_offset: offset,
        first_pdu_max: 17,
        second_pdu_max: 17,
        ..link(period)
    }
}

const OVERHEAD: Overhead = Overhead {
    handoff_ns: 250_000,
    retune_settle_ns: 500_000,
    submit_guard_ns: 250_000,
    retire_ns: 250_000,
};

fn fixed_pair(indication: &TxIndication) -> [Connection<'_>; 2] {
    let a = Connection {
        id: 1,
        slot: 0,
        anchor_sync_ns: 2_000_000 + PREAMBLE_NS,
        indication,
        overhead: OVERHEAD,
    };
    let b = Connection {
        id: 0x1_0000_0001,
        slot: 5,
        anchor_sync_ns: a.anchor_sync_ns + 12_500_000,
        ..a
    };
    [a, b]
}

#[test]
fn fixed_pair_alternates_and_rejects_late_handoff() {
    let wide = bounded_profile(200, 40);
    let [a, b] = fixed_pair(&wide);
    let pair = DualSchedule::admit(a, b).unwrap();
    assert_eq!(pair.next([0, 0], 1_000_001).err(), Some(Refusal::Late));

    // The first handoff is still allowed exactly at its deadline.
    let mut now = 1_000_000;
    let mut indices = [0, 0];
    for n in 0..400 {
        let e = pair.next(indices, now).unwrap();
        assert_eq!(e.stream, n % 2);
        assert_eq!(e.event.k, indices[e.stream]);
        assert_eq!(e.event.t_ns, e.air_start_ns + PREAMBLE_NS);
        assert_eq!(e.end_ns - e.air_start_ns, 10_250_000);
        assert_eq!(e.released_ns - e.dispatch_ns, 11_500_000);
        assert_eq!(e.dispatch_ns - now, if n == 0 { 0 } else { 1_000_000 });
        indices[e.stream] += 1;
        now = e.released_ns;
    }
}

#[test]
fn fixed_pair_admission_boundaries() {
    let wide = bounded_profile(200, 40);
    let drifting = bounded_profile(201, 40);
    let [a, b] = fixed_pair(&wide);
    let refusal = |other| DualSchedule::admit(a, other).err();
    // A 25 ms cycle leaves room for either edge of the half-open reservations to touch.
    let phase = |ns| Connection {
        anchor_sync_ns: a.anchor_sync_ns + ns,
        ..b
    };
    for ns in [0, 11_499_999, 13_500_001] {
        assert_eq!(refusal(phase(ns)), Some(Refusal::Conflict), "phase {ns}");
    }
    assert_eq!(refusal(phase(11_500_000)), None);
    assert_eq!(refusal(phase(13_500_000)), None);
    assert_eq!(
        refusal(Connection {
            indication: &drifting,
            ..b
        }),
        Some(Refusal::Conflict)
    );
    let mut slow = b;
    slow.overhead.handoff_ns = 1_250_001;
    assert_eq!(refusal(slow), Some(Refusal::Conflict));
    let mut over_budget = b;
    over_budget.overhead.retire_ns = 25_000_000;
    assert_eq!(refusal(over_budget), Some(Refusal::OverBudget));
    assert_eq!(
        refusal(Connection { id: a.id, ..b }),
        Some(Refusal::Identity)
    );
    assert_eq!(
        refusal(Connection { slot: a.slot, ..b }),
        Some(Refusal::Identity)
    );
}

#[test]
fn removing_slot_opens_gap_before_next_cycle() {
    let mut cal = Calendar::new();
    for (i, slot) in [0, 2, 5].into_iter().enumerate() {
        let profile = TxIndication {
            base_slot: 13 + i as u32,
            ..bounded_profile(64, 4)
        };
        cal.admit(Connection {
            id: (u64::from(slot) << 32) | 1,
            slot,
            anchor_sync_ns: 2_000_000 + PREAMBLE_NS + i as i64 * 2_500_000,
            indication: &profile,
            overhead: OVERHEAD,
        })
        .unwrap();
    }
    let mut now = 0;
    for slot in [0, 2, 5] {
        let e = cal.next_event(now).unwrap().unwrap();
        assert_eq!(e.context_slot, slot);
        cal.commit(slot, e.event.k).unwrap();
        now = e.released_ns;
    }
    assert_eq!(cal.next_gap(now, 2_500_000, 20_000_000), Ok(None));
    assert!(cal.remove_slot(5));
    assert_eq!(
        cal.next_gap(now, 2_500_000, 20_000_000),
        Ok(Some(Gap {
            start_ns: 14_000_000,
            end_ns: 17_000_000,
        }))
    );
}

#[test]
fn eight_slot_dynamic_lifecycle_and_capacity() {
    let overhead = OVERHEAD;
    // 25 ms period with 40/40 offset occupies 11.5 ms: 2 links fit, a 3rd cannot.
    let wide = bounded_profile(200, 40);
    let mut cal2 = Calendar::new();
    for i in 0..2u8 {
        cal2.admit(Connection {
            id: u64::from(i) + 1,
            slot: i,
            anchor_sync_ns: 2_000_000 + PREAMBLE_NS + i64::from(i) * 12_500_000,
            indication: &wide,
            overhead,
        })
        .unwrap();
    }
    for phase_ms in 0..25 {
        assert_eq!(
            cal2.can_admit(Connection {
                id: 99,
                slot: 2,
                anchor_sync_ns: 2_000_000 + PREAMBLE_NS + phase_ms * 1_000_000,
                indication: &wide,
                overhead,
            }),
            Err(Refusal::Conflict)
        );
    }

    // 40 ms period with 10/10 offset occupies 4.0 ms: all 8 slots fit with 1.0 ms slack.
    let compact = bounded_profile(320, 10);
    let mut cal = Calendar::new();
    for slot in 0..MAX_SLOTS as u8 {
        cal.admit(Connection {
            id: (u64::from(slot) << 32) | 1,
            slot,
            anchor_sync_ns: 2_000_000 + PREAMBLE_NS + i64::from(slot) * 5_000_000,
            indication: &compact,
            overhead,
        })
        .unwrap();
    }
    assert_eq!(cal.active_count(), 8);
    assert_eq!(
        cal.admit(Connection {
            id: 0x99,
            slot: 0,
            anchor_sync_ns: 2_000_000 + PREAMBLE_NS,
            indication: &compact,
            overhead,
        }),
        Err(Refusal::Identity)
    );

    let mut now = 0i64;
    for step in 0..80usize {
        let e = cal.next_event(now).unwrap().unwrap();
        assert_eq!(e.context_slot as usize, step % 8);
        assert_eq!(e.stream, step % 8);
        assert_eq!(e.event.k as usize, step / 8);
        assert_eq!(e.released_ns - e.dispatch_ns, 4_000_000);
        if step > 0 {
            assert_eq!(e.dispatch_ns - now, 1_000_000);
        }
        assert_eq!(
            cal.commit(e.context_slot, e.event.k + 1),
            Err(Refusal::Identity)
        );
        cal.commit(e.context_slot, e.event.k).unwrap();
        now = e.released_ns;
    }

    // Drop slots 3 and 6; remaining 6 links stay continuous, then slot 3 re-admits.
    assert!(cal.remove_slot(3));
    assert!(!cal.remove_slot(3));
    assert_eq!(cal.remove_connection((6u64 << 32) | 1), Some(6));
    assert_eq!(cal.active_count(), 6);
    assert_eq!(cal.slot_connection(3), None);
    assert_eq!(cal.next_ordinal(0), Some(10));

    let mut seen_slots = [0u32; MAX_SLOTS];
    for _ in 0..18 {
        let e = cal.next_event(now).unwrap().unwrap();
        assert!(e.context_slot != 3 && e.context_slot != 6);
        seen_slots[usize::from(e.context_slot)] += 1;
        cal.commit(e.context_slot, e.event.k).unwrap();
        now = e.released_ns;
    }
    for (slot, &count) in seen_slots.iter().enumerate() {
        assert_eq!(count, if slot == 3 || slot == 6 { 0 } else { 3 });
    }

    // Re-admit a fresh connection into freed slot 3 aligned with the future phase.
    let anchor_slot3 = 2_000_000 + PREAMBLE_NS + 13 * 40_000_000 + 3 * 5_000_000;
    cal.admit(Connection {
        id: 0x300_0000_0001,
        slot: 3,
        anchor_sync_ns: anchor_slot3,
        indication: &compact,
        overhead,
    })
    .unwrap();
    assert_eq!(cal.active_count(), 7);
    assert_eq!(cal.next_ordinal(3), Some(0));
    let mut saw_new_slot3 = false;
    for _ in 0..7 {
        let e = cal.next_event(now).unwrap().unwrap();
        if e.context_slot == 3 {
            assert_eq!(e.connection, 0x300_0000_0001);
            assert_eq!(e.event.k, 0);
            saw_new_slot3 = true;
        }
        cal.commit(e.context_slot, e.event.k).unwrap();
        now = e.released_ns;
    }
    assert!(saw_new_slot3);
}

#[test]
fn three_link_non_uniform_periods_match_oracle() {
    let zero = Overhead {
        handoff_ns: 0,
        retune_settle_ns: 0,
        submit_guard_ns: 0,
        retire_ns: 0,
    };
    let (p1, p2, p3) = (link(6), link(12), link(8));
    let mut cal = Calendar::new();
    cal.admit(Connection {
        id: 1,
        slot: 0,
        anchor_sync_ns: PREAMBLE_NS,
        indication: &p1,
        overhead: zero,
    })
    .unwrap();
    cal.admit(Connection {
        id: 2,
        slot: 1,
        anchor_sync_ns: PREAMBLE_NS + 3 * BASE_SLOT_NS,
        indication: &p2,
        overhead: zero,
    })
    .unwrap();
    // LCM(6, 12, 8) = 24 slots; each link occupies 2 slots.
    for phase in 0..8i64 {
        let cand = Connection {
            id: 3,
            slot: 2,
            anchor_sync_ns: PREAMBLE_NS + phase * BASE_SLOT_NS,
            indication: &p3,
            overhead: zero,
        };
        let mut occupied = [false; 24];
        for s in (0..24).step_by(6) {
            occupied[s] = true;
            occupied[(s + 1) % 24] = true;
        }
        for s in (3..24).step_by(12) {
            occupied[s] = true;
            occupied[(s + 1) % 24] = true;
        }
        let collision = (0..3).any(|k| {
            let s = ((phase + k * 8) as usize) % 24;
            occupied[s] || occupied[(s + 1) % 24]
        });
        assert_eq!(
            cal.can_admit(cand).err(),
            collision.then_some(Refusal::Conflict),
            "phase {phase}"
        );
    }
}

#[test]
fn broadcast_gap_search_respects_all_reservations() {
    let overhead = OVERHEAD;
    let mut cal = Calendar::new();
    assert_eq!(
        cal.next_gap(100, 500, 1000),
        Ok(Some(Gap {
            start_ns: 100,
            end_ns: 1000,
        }))
    );
    assert_eq!(cal.next_gap(-1, 500, 1000), Err(Refusal::Range));
    assert_eq!(cal.next_gap(100, 0, 1000), Err(Refusal::Range));

    // Dual 25 ms links (11.5 ms occupied each, 12.5 ms apart) leave 1.0 ms gaps.
    let wide = bounded_profile(200, 40);
    for conn in fixed_pair(&wide) {
        cal.admit(conn).unwrap();
    }
    // Link 0 first dispatch = 1.0 ms..12.5 ms; Link 5 = 13.5 ms..25.0 ms.
    assert_eq!(
        cal.next_gap(1_500_000, 1_000_000, 100_000_000),
        Ok(Some(Gap {
            start_ns: 12_500_000,
            end_ns: 13_500_000,
        }))
    );
    assert_eq!(cal.next_gap(1_500_000, 1_000_001, 100_000_000), Ok(None));

    // Non-uniform periods: skip a narrow gap to find the first wider window.
    let (short_a, short_b) = (bounded_profile(80, 2), bounded_profile(160, 2));
    let mut mixed = Calendar::new();
    // Occupied = 1.25 ms + 0.75 ms = 2.0 ms; periods = 10 ms and 20 ms.
    mixed
        .admit(Connection {
            id: 10,
            slot: 1,
            anchor_sync_ns: 1_000_000 + PREAMBLE_NS, // dispatch 0..2 ms, 10..12 ms, 20..22 ms
            indication: &short_a,
            overhead,
        })
        .unwrap();
    mixed
        .admit(Connection {
            id: 20,
            slot: 2,
            anchor_sync_ns: 5_000_000 + PREAMBLE_NS, // dispatch 4..6 ms, 24..26 ms
            indication: &short_b,
            overhead,
        })
        .unwrap();
    // Gaps after t=0: [2,4)=2ms, [6,10)=4ms, [12,20)=8ms.
    let gap = mixed
        .next_gap(500_000, 6_000_000, 40_000_000)
        .unwrap()
        .unwrap();
    assert_eq!(
        gap,
        Gap {
            start_ns: 12_000_000,
            end_ns: 20_000_000,
        }
    );
}
