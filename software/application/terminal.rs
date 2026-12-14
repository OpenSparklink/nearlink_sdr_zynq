// SPDX-License-Identifier: AGPL-3.0-only

//! Byte-oriented terminal line input. UTF-8 is carried unchanged, up to 512B.
pub const MAX: usize = 512;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum Event {
    Pending = 0,
    Line = 1,
    Quit = 2,
    Overflow = 3,
}

#[repr(C)]
pub struct Input {
    data: [u8; MAX],
    len: usize,
    overflow: i32,
}
impl Default for Input {
    fn default() -> Self {
        Self {
            data: [0; MAX],
            len: 0,
            overflow: 0,
        }
    }
}
impl Input {
    pub fn feed(&mut self, byte: u8, out: &mut [u8; MAX]) -> (Event, usize) {
        match byte {
            b'\r' => (Event::Pending, 0),
            b'\n' => {
                let result = if self.overflow != 0 {
                    (Event::Overflow, 0)
                } else if &self.data[..self.len] == b"/quit" {
                    (Event::Quit, 0)
                } else {
                    out[..self.len].copy_from_slice(&self.data[..self.len]);
                    (Event::Line, self.len)
                };
                self.data[..self.len].fill(0);
                self.len = 0;
                self.overflow = 0;
                result
            }
            _ => {
                if self.len == MAX {
                    self.overflow = 1;
                } else {
                    self.data[self.len] = byte;
                    self.len += 1;
                }
                (Event::Pending, 0)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn overflow_discards_whole_line_and_next_line_recovers() {
        let mut input = Input::default();
        let mut out = [0; MAX];
        for _ in 0..=MAX {
            assert_eq!(input.feed(b'x', &mut out).0, Event::Pending);
        }
        assert_eq!(input.feed(b'\n', &mut out), (Event::Overflow, 0));
        for &byte in "中文\r".as_bytes() {
            input.feed(byte, &mut out);
        }
        assert_eq!(input.feed(b'\n', &mut out), (Event::Line, 6));
        assert_eq!(&out[..6], "中文".as_bytes());
        for &byte in b"/quit" {
            input.feed(byte, &mut out);
        }
        assert_eq!(input.feed(b'\n', &mut out), (Event::Quit, 0));
    }
}
