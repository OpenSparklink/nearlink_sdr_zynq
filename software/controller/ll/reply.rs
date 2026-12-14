// SPDX-License-Identifier: AGPL-3.0-only

//! RX-conditioned second-sender release and checked sample-domain timing.

#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct Gate {
    group: i64,
    event: i64,
    active: i32,
    closed: i32,
    received: i32,
    taken: i32,
}
impl Gate {
    fn current(&self, group: i64, event: i64) -> bool {
        self.active != 0 && self.group == group && self.event == event
    }
    pub fn begin(&mut self, group: i64, event: i64) -> i32 {
        if group < 0
            || event < 0
            || (self.active != 0
                && (group < self.group || (group == self.group && event <= self.event)))
        {
            return -1;
        }
        if self.active == 0 || group > self.group {
            self.closed = 0;
        } else if self.received == 0 {
            self.closed = 1;
        }
        self.group = group;
        self.event = event;
        self.active = 1;
        self.received = 0;
        self.taken = 0;
        0
    }
    pub fn fail(&mut self, group: i64, event: i64) {
        if self.current(group, event) {
            self.closed = 1;
            self.received = 0;
        }
    }
    pub fn receive(&mut self, group: i64, event: i64, crc_ok: bool) -> i32 {
        if !self.current(group, event) || self.closed != 0 {
            return -1;
        }
        if crc_ok {
            self.received = 1;
        } else {
            self.fail(group, event);
        }
        0
    }
    pub fn take(&mut self, group: i64, event: i64) -> i32 {
        if !self.current(group, event) || self.closed != 0 || self.received == 0 || self.taken != 0
        {
            return -1;
        }
        self.taken = 1;
        0
    }
}

#[repr(C)]
pub struct Timing {
    pub rx_sync: i64,
    pub frame_air: i64,
    pub gap: i64,
    pub slot: i64,
    pub cal_offset: i64,
    pub sync_in_wave: i64,
    pub tx_head: i64,
}
#[repr(C)]
#[derive(Default)]
pub struct Release {
    pub rx_target: i64,
    pub tx_start: i64,
    pub queue_margin: i64,
}
pub fn first_slot(input: &Timing, out: &mut Release) -> i32 {
    *out = Release::default();
    if input.rx_sync < 0
        || input.frame_air <= 0
        || input.gap < 0
        || input.slot <= 0
        || input.sync_in_wave < 0
        || input.tx_head < 0
        || input.cal_offset == i64::MIN
    {
        return -1;
    }
    let Some(need) = input.frame_air.checked_add(input.gap) else {
        return -1;
    };
    let slots = need / input.slot + i64::from(need % input.slot != 0);
    let Some(offset) = slots.checked_mul(input.slot) else {
        return -1;
    };
    let Some(target) = input.rx_sync.checked_add(offset) else {
        return -1;
    };
    out.rx_target = target;
    let Some(start) = target.checked_sub(input.cal_offset) else {
        return -1;
    };
    out.tx_start = start;
    let Some(start) = start.checked_sub(input.sync_in_wave) else {
        return -1;
    };
    out.tx_start = start;
    let Some(margin) = start.checked_sub(input.tx_head) else {
        return -1;
    };
    out.queue_margin = margin;
    i32::from(margin <= 0 || start < 0)
}
