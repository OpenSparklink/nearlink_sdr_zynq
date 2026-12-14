// SPDX-License-Identifier: AGPL-3.0-only

//! Gaussian FSK and the fixed four-sample/symbol terminal waveform.
use core::f64::consts::{LN_2, PI};
pub const PREAMBLE_BITS: usize = 10;
/// Numerical functions supplied by the target's existing math library.
pub struct Math {
    pub exp: fn(f64) -> f64,
    pub sqrt: fn(f64) -> f64,
    pub cos: fn(f64) -> f64,
    pub sin: fn(f64) -> f64,
    pub round: fn(f64) -> i64,
    pub rint: fn(f64) -> i64,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Config {
    pub fs_hz: i32,
    pub deviation_hz: f64,
    pub bt: f64,
    pub lead: i32,
    pub tail: i32,
    pub amplitude: f64,
}
impl Config {
    pub fn new(fs: i32, m: &Math) -> Self {
        let ramp = (m.round)(2e-6 * f64::from(fs)) as i32;
        Self {
            fs_hz: fs,
            deviation_hz: 250e3,
            bt: 0.5,
            lead: ramp,
            tail: ramp,
            amplitude: 8000.0,
        }
    }
    pub fn len(&self, bits: usize) -> usize {
        (self.lead as usize)
            .wrapping_add(bits.wrapping_mul((self.fs_hz / 1_000_000) as usize))
            .wrapping_add(self.tail as usize)
    }
    pub fn output_len(&self, bits: usize, cap: usize) -> Option<usize> {
        if self.fs_hz <= 0
            || self.fs_hz % 1_000_000 != 0
            || self.bt <= 0.0
            || self.lead < 2
            || self.tail < 2
            || bits == 0
        {
            return None;
        }
        let sps = self.fs_hz / 1_000_000;
        if sps > 32 {
            return None;
        }
        let total = (self.lead as usize)
            .checked_add(bits.checked_mul(sps as usize)?)?
            .checked_add(self.tail as usize)?;
        (total <= cap).then_some(total)
    }
}
pub fn with_preamble(bits: &[u8], out: &mut [u8]) -> usize {
    if out.len() < bits.len() + PREAMBLE_BITS {
        return 0;
    }
    for (i, b) in out[..PREAMBLE_BITS].iter_mut().enumerate() {
        *b = (i & 1) as u8;
    }
    out[PREAMBLE_BITS..PREAMBLE_BITS + bits.len()].copy_from_slice(bits);
    PREAMBLE_BITS + bits.len()
}
pub fn modulate(c: &Config, bits: &[u8], offset: f64, iq: &mut [i16], m: &Math) -> usize {
    let Some(total) = c.output_len(bits.len(), iq.len() / 2) else {
        return 0;
    };
    let sps = (c.fs_hz / 1_000_000) as usize;
    let half = 2 * sps;
    let nsym = bits.len() * sps;
    let mut taps = [0.0; 129];
    let mut sum = 0.0;
    let sigma = (m.sqrt)(LN_2) * sps as f64 / (2.0 * PI * c.bt);
    for (i, tap) in taps[..2 * half + 1].iter_mut().enumerate() {
        let k = i as f64 - half as f64;
        *tap = (m.exp)(-0.5 * (k / sigma) * (k / sigma));
        sum += *tap;
    }
    for tap in &mut taps[..2 * half + 1] {
        *tap /= sum;
    }
    let mut phase = 0.0;
    let w_off = 2.0 * PI * offset / f64::from(c.fs_hz);
    for n in 0..total {
        let mut f = 0.0;
        if n >= c.lead as usize && n < c.lead as usize + nsym {
            let sample = n as isize - c.lead as isize;
            let mut y = 0.0;
            for (k, tap) in taps[..2 * half + 1].iter().enumerate() {
                let index = sample + half as isize - k as isize;
                if index < 0 || index as usize >= nsym {
                    continue;
                }
                y += tap
                    * if bits[index as usize / sps] != 0 {
                        1.0
                    } else {
                        -1.0
                    };
            }
            f = c.deviation_hz * y;
        }
        phase += 2.0 * PI * f / f64::from(c.fs_hz);
        let env = if n < c.lead as usize {
            0.5 - 0.5 * (m.cos)(PI * n as f64 / f64::from(c.lead - 1))
        } else if n >= total - c.tail as usize {
            0.5 + 0.5 * (m.cos)(PI * (n - (total - c.tail as usize)) as f64 / f64::from(c.tail - 1))
        } else {
            1.0
        };
        let ph = phase + w_off * n as f64;
        iq[2 * n] = (m.round)(c.amplitude * env * (m.cos)(ph)) as i16;
        iq[2 * n + 1] = (m.round)(c.amplitude * env * (m.sin)(ph)) as i16;
    }
    total
}
