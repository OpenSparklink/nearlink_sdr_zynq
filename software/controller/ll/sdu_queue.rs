// SPDX-License-Identifier: AGPL-3.0-only

//! Bounded SDU queue. A fragment is retained until its consumer accepts it.
use crate::sdu::{HEADER_LEN, MAX, fragment};

const DEPTH: usize = 32;
#[repr(C)]
pub struct Entry {
    data: [u8; MAX],
    len: usize,
    offset: usize,
}
impl Default for Entry {
    fn default() -> Self {
        Self {
            data: [0; MAX],
            len: 0,
            offset: 0,
        }
    }
}

#[repr(C)]
#[derive(Default)]
pub struct Queue {
    entries: [Entry; DEPTH],
    head: u32,
    count: u32,
    offered: usize,
}

impl Queue {
    pub fn len(&self) -> usize {
        self.count as usize
    }
    pub fn is_empty(&self) -> bool {
        self.count == 0
    }

    pub fn push(&mut self, data: &[u8]) -> bool {
        if self.len() == DEPTH || data.is_empty() || data.len() > MAX {
            return false;
        }
        let i = (self.head as usize + self.len()) % DEPTH;
        self.entries[i].data[..data.len()].copy_from_slice(data);
        self.entries[i].len = data.len();
        self.entries[i].offset = 0;
        self.count += 1;
        true
    }

    pub fn offer(&mut self, max_data: usize, out: &mut [u8]) -> usize {
        self.offered = 0;
        if self.is_empty() {
            return 0;
        }
        let current = &self.entries[self.head as usize];
        let mut offset = current.offset;
        let n = fragment(&current.data[..current.len], &mut offset, max_data, out);
        if n != 0 {
            self.offered = offset - current.offset;
        }
        n
    }

    /// GB/T 46803.2 §6.3.3.1. The first record has the same budget as
    /// offer(). Subsequent records each pay for their own segment header.
    /// Never split a new SDU just to use up the tail of the current PDU.
    pub fn offer_aggregate(&mut self, max_data: usize, out: &mut [u8]) -> usize {
        let mut used = self.offer(max_data, out);
        if used == 0 {
            return 0;
        }
        let capacity = out.len().min(max_data + HEADER_LEN);
        for i in 1..self.len() {
            let next = &self.entries[(self.head as usize + i) % DEPTH];
            if next.len + HEADER_LEN > capacity - used {
                break;
            }
            let mut offset = 0;
            used += fragment(
                &next.data[..next.len],
                &mut offset,
                next.len,
                &mut out[used..],
            );
            self.offered += offset;
        }
        used
    }

    pub fn accept(&mut self) -> bool {
        if self.offered == 0 {
            return false;
        }
        // offered counts only queued data, excluding all on-wire headers.
        while self.offered != 0 {
            let current = &mut self.entries[self.head as usize];
            let n = self.offered.min(current.len - current.offset);
            current.offset += n;
            self.offered -= n;
            if current.offset != current.len {
                break;
            }
            current.data[..current.len].fill(0);
            current.len = 0;
            current.offset = 0;
            self.head = (self.head + 1) % DEPTH as u32;
            self.count -= 1;
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn backpressure_retains_exact_fragment_until_accepted() {
        let mut q = Queue::default();
        assert!(q.push(b"abcdef"));
        let mut first = [0; 5];
        assert_eq!(q.offer(3, &mut first), 5);
        let mut again = [0; 5];
        assert_eq!(q.offer(3, &mut again), 5);
        assert_eq!(first, again);
        assert!(q.accept());
        assert!(!q.accept());
        assert_eq!(q.offer(3, &mut again), 5);
        assert_eq!(&again[2..], b"def");
        assert!(q.accept());
        assert!(q.is_empty());
    }
    #[test]
    fn longer_budget_ends_an_sdu_started_under_a_shorter_budget() {
        let mut queue = Queue::default();
        assert!(queue.push(b"abcdefgh"));
        let mut pdu = [0; 10];
        let mut rx = crate::sdu::Receiver::new(10);
        let first = queue.offer(3, &mut pdu);
        assert_eq!(first, 5);
        rx.feed(&pdu[..first], |_, _| panic!("incomplete")).unwrap();
        assert!(queue.accept());
        let last = queue.offer(8, &mut pdu);
        assert_eq!(last, 7);
        let mut delivered = 0;
        rx.feed(&pdu[..last], |data, count| {
            assert_eq!(data, b"abcdefgh");
            assert_eq!(count, 2);
            delivered += 1;
        })
        .unwrap();
        assert_eq!(delivered, 1);
        assert!(queue.accept());
        assert!(queue.is_empty());
    }

    #[test]
    fn aggregate_retries_a_wrapped_tail_and_pays_each_header() {
        let mut q = Queue::default();
        let mut buf = [0; 13];
        for _ in 1..DEPTH {
            assert!(q.push(b"x"));
            assert_eq!(q.offer(1, &mut buf), 3);
            assert!(q.accept());
        }
        assert!(q.push(b"abc"));
        assert!(q.push(b"def"));
        assert!(q.push(b"ghi"));
        let mut rx = crate::sdu::Receiver::new(MAX);
        let n = q.offer_aggregate(2, &mut buf);
        assert_eq!(n, 4);
        rx.feed(&buf[..n], |_, _| panic!("incomplete")).unwrap();
        assert!(q.accept());
        // 3 + 5 + 5 bytes would fit the output buffer, but not this grant.
        let n = q.offer_aggregate(10, &mut buf);
        assert_eq!(n, 8);
        let mut retry = [0; 8];
        assert_eq!(q.offer_aggregate(11, &mut retry), n);
        assert_eq!(retry, buf[..n]);
        assert_eq!(q.len(), 3);
        let mut expected = [(b"abc", 2), (b"def", 1)].into_iter();
        rx.feed(&retry, |data, parts| {
            let (value, count) = expected.next().unwrap();
            assert_eq!(data, value);
            assert_eq!(parts, count);
        })
        .unwrap();
        assert!(expected.next().is_none());
        assert!(q.accept());
        assert!(!q.accept());
        assert_eq!(q.len(), 1);
        assert_eq!(q.offer_aggregate(10, &mut buf), 5);
        assert_eq!(&buf[2..5], b"ghi");
    }

    #[test]
    fn full_queue_preserves_fifo_across_wrap() {
        let mut q = Queue::default();
        const CAPACITY: u8 = 32;
        for value in 0..CAPACITY {
            assert!(q.push(&[value]));
        }
        assert_eq!(q.len(), usize::from(CAPACITY));
        assert!(!q.push(&[9]));
        for value in 0..2 * CAPACITY {
            let mut out = [0; 3];
            assert_eq!(q.offer(24, &mut out), 3);
            assert_eq!(out[2], value);
            assert!(q.accept());
            if value < CAPACITY {
                assert!(q.push(&[value + CAPACITY]));
            }
        }
        assert!(q.is_empty());
    }
}
