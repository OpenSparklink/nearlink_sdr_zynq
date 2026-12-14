// SPDX-License-Identifier: AGPL-3.0-only

//! Stateful GFSK receive DSP and per-phase frame candidates.
use super::frame::{self, Config, FoundFrame, Frame, MAX_FRAME_BITS, Status};
use super::wave::Math;
use core::ffi::{c_char, c_void};
pub type Callback = Option<unsafe extern "C" fn(*const FoundFrame, *mut c_void)>;
pub type FirKernel = fn(&[f32; 63], &[f32], &[f32]) -> (f32, f32);
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Target {
    pub kind: u32,
    pub sync_bits: [u8; 32],
    pub sync_packed: u32,
    pub seed: u8,
    pub max_bit_errors: i32,
    pub label: *const c_char,
    pub has_connect_config: i32,
    pub connect_config: Config,
    pub auto_white_seed: i32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Phase {
    pub shiftreg: u32,
    pub state: u32,
    pub matched_target: i32,
    pub sync_start_sample: u64,
    pub need_bits: usize,
    pub bitbuf: [u8; MAX_FRAME_BITS],
    pub pos: usize,
    pub search_bits: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Stats {
    pub samples_processed: u64,
    pub warmup_samples_discarded: u64,
    pub search_windows: u64,
    pub sync_candidates: u64,
    pub frames_ok: u64,
    pub crc12_failures: u64,
    pub crc24_failures: u64,
    pub sync_mismatches: u64,
    pub bad_lengths: u64,
    pub configuration_failures: u64,
    pub invalid_headers: u64,
    pub truncated_candidates: u64,
    pub discontinuities: u64,
    pub missing_samples: u64,
    pub rejected_chunks: u64,
    pub rejected_samples: u64,
    pub dedup_suppressed: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Channel {
    pub fs_hz: f64,
    pub offset_hz: f64,
    pub sps: i32,
    pub channel_mhz: i32,
    pub targets: [Target; 8],
    pub n_targets: i32,
    pub cb: Callback,
    pub cb_user: *mut c_void,
    pub nco_re: f64,
    pub nco_im: f64,
    pub nco_inc_re: f64,
    pub nco_inc_im: f64,
    pub nco_renorm_counter: u32,
    pub fir_taps: [f32; 63],
    pub fir_taps_rev: [f32; 63],
    pub fir_delay_re: [f32; 126],
    pub fir_delay_im: [f32; 126],
    pub fir_pos: i32,
    pub prev_re: f32,
    pub prev_im: f32,
    pub have_prev: i32,
    pub fir_bypass: i32,
    pub fir_ready: i32,
    pub box_n: i32,
    pub box_pos: i32,
    pub box_re: [f32; 8],
    pub box_im: [f32; 8],
    pub box_sre: f32,
    pub box_sim: f32,
    pub dedup: i32,
    pub npend: i32,
    pub pend_deadline: u64,
    pub pend: [FoundFrame; 16],
    pub sample_counter: u64,
    pub have_sample_counter: i32,
    pub warmup_samples: u32,
    pub stats: Stats,
    pub phase_ctx: [Phase; 16],
}

impl Phase {
    fn reset(&mut self) {
        self.state = 0;
        self.matched_target = -1;
        self.pos = 0;
        self.shiftreg = 0;
        self.search_bits = 0;
    }
}
impl Channel {
    fn prepare_fir(&mut self, m: &Math) {
        let mut h = [0.0; 63];
        let mut sum = 0.0;
        for (i, v) in h.iter_mut().enumerate() {
            let x = i as f64 - 31.0;
            let arg = 2.0 * 700e3 / self.fs_hz * x;
            let sinc = if arg.abs() < 1e-12 {
                1.0
            } else {
                (m.sin)(core::f64::consts::PI * arg) / (core::f64::consts::PI * arg)
            };
            let w = 0.54 - 0.46 * (m.cos)(2.0 * core::f64::consts::PI * i as f64 / 62.0);
            *v = sinc * w;
            sum += *v;
        }
        for (i, v) in h.iter().enumerate() {
            self.fir_taps[i] = (v / sum) as f32;
            self.fir_taps_rev[62 - i] = self.fir_taps[i];
        }
        self.fir_ready = 1;
    }
    /// Caller starts with zeroed storage, avoiding a large temporary channel.
    #[allow(clippy::too_many_arguments)]
    pub fn initialize(
        &mut self,
        fs: f64,
        offset: f64,
        mhz: i32,
        cb: Callback,
        user: *mut c_void,
        bypass: bool,
        m: &Math,
    ) -> i32 {
        if !fs.is_finite() || !offset.is_finite() || !(1e6..=16e6).contains(&fs) {
            return -1;
        }
        let sps_f = fs / 1e6;
        let sps = (sps_f + 0.5) as i32;
        if (sps_f - f64::from(sps)).abs() > 1e-6 || !(1..=16).contains(&sps) {
            return -1;
        }
        self.fs_hz = fs;
        self.offset_hz = offset;
        self.sps = sps;
        self.channel_mhz = mhz;
        self.cb = cb;
        self.cb_user = user;
        self.nco_re = 1.0;
        let w = -2.0 * core::f64::consts::PI * offset / fs;
        self.nco_inc_re = (m.cos)(w);
        self.nco_inc_im = (m.sin)(w);
        self.fir_bypass = i32::from(bypass);
        if !bypass {
            self.prepare_fir(m);
        }
        for phase in &mut self.phase_ctx {
            phase.reset();
        }
        0
    }
    pub fn set_boxcar(&mut self, n: i32) -> i32 {
        if n < 0 || n == 1 || n > 8 {
            return -1;
        }
        self.box_n = n;
        self.box_pos = 0;
        self.box_sre = 0.0;
        self.box_sim = 0.0;
        self.box_re.fill(0.0);
        self.box_im.fill(0.0);
        0
    }
    pub fn set_fir_bypass(&mut self, bypass: bool, m: &Math) {
        if !bypass && self.fir_ready == 0 {
            self.prepare_fir(m);
        }
        self.fir_bypass = i32::from(bypass);
    }
    pub fn add_target(&mut self, target: &Target) -> i32 {
        if self.sps < 1
            || self.n_targets >= 8
            || !(0..=32).contains(&target.max_bit_errors)
            || target.kind > 1
            || (target.kind == 0 && target.seed > 127)
        {
            return -1;
        }
        let t = &mut self.targets[self.n_targets as usize];
        *t = *target;
        t.sync_packed = target
            .sync_bits
            .iter()
            .enumerate()
            .fold(0, |v, (i, b)| v | (u32::from(b & 1) << (31 - i)));
        self.n_targets += 1;
        0
    }
    fn dedup_flush(&mut self, emit: &mut impl FnMut(&FoundFrame)) {
        if self.npend <= 0 {
            return;
        }
        let pending = &self.pend[..self.npend as usize];
        let want_ok = pending.iter().any(|f| crc_ok(&f.frame));
        let best = pending
            .iter()
            .filter(|f| !want_ok || crc_ok(&f.frame))
            .min_by_key(|f| f.sample_index)
            .unwrap();
        self.stats.dedup_suppressed += (self.npend - 1) as u64;
        self.npend = 0;
        emit(best);
    }
    fn reset_stream(&mut self, emit: &mut impl FnMut(&FoundFrame)) -> u64 {
        self.dedup_flush(emit);
        let mut truncated = 0;
        for p in &mut self.phase_ctx[..self.sps as usize] {
            truncated += u64::from(p.state != 0);
            p.reset();
        }
        self.stats.truncated_candidates += truncated;
        self.fir_delay_re.fill(0.0);
        self.fir_delay_im.fill(0.0);
        self.fir_pos = 0;
        self.box_re.fill(0.0);
        self.box_im.fill(0.0);
        self.box_sre = 0.0;
        self.box_sim = 0.0;
        self.box_pos = 0;
        self.prev_re = 0.0;
        self.prev_im = 0.0;
        self.have_prev = 0;
        self.warmup_samples = 0;
        self.nco_re = 1.0;
        self.nco_im = 0.0;
        self.nco_renorm_counter = 0;
        truncated
    }
    pub fn finish(&mut self, emit: &mut impl FnMut(&FoundFrame)) -> u64 {
        if !(1..=16).contains(&self.sps) {
            return 0;
        }
        let truncated = self.reset_stream(emit);
        self.have_sample_counter = 0;
        truncated
    }
    fn count_result(&mut self, status: Status) {
        match status {
            Status::Ok => self.stats.frames_ok += 1,
            Status::Crc12 => self.stats.crc12_failures += 1,
            Status::Crc24 => self.stats.crc24_failures += 1,
            Status::SyncMismatch => self.stats.sync_mismatches += 1,
            Status::BadLength => self.stats.bad_lengths += 1,
            Status::NeedConfig | Status::BadConfig | Status::UnsupportedCrc => {
                self.stats.configuration_failures += 1
            }
            Status::NeedMore => {}
        }
    }
    fn report(&mut self, found: FoundFrame, index: u64, emit: &mut impl FnMut(&FoundFrame)) {
        if self.dedup == 0 {
            emit(&found);
            return;
        }
        if self.npend > 0
            && (found.sample_index.abs_diff(self.pend[0].sample_index) > self.sps as u64
                || self.npend >= 16)
        {
            self.dedup_flush(emit);
        }
        self.pend[self.npend as usize] = found;
        self.npend += 1;
        self.pend_deadline = index + self.sps as u64 + 1;
    }
    fn phase_feed(
        &mut self,
        phase: usize,
        bit: u8,
        index: u64,
        emit: &mut impl FnMut(&FoundFrame),
    ) {
        let pc = &mut self.phase_ctx[phase];
        if pc.state == 0 {
            pc.shiftreg = (pc.shiftreg << 1) | u32::from(bit);
            if pc.search_bits < 32 {
                pc.search_bits += 1;
            }
            if pc.search_bits < 32 {
                return;
            }
            self.stats.search_windows += 1;
            for (t, target) in self.targets[..self.n_targets as usize].iter().enumerate() {
                let diff = pc.shiftreg ^ target.sync_packed;
                let matched = if target.max_bit_errors == 0 {
                    diff == 0
                } else {
                    diff.count_ones() <= target.max_bit_errors as u32
                };
                if matched {
                    self.stats.sync_candidates += 1;
                    pc.matched_target = t as i32;
                    pc.state = 1;
                    pc.pos = 32;
                    pc.bitbuf[..32].copy_from_slice(&target.sync_bits);
                    pc.sync_start_sample = index.saturating_sub(self.sps as u64 * 31);
                    pc.need_bits = 64;
                    break;
                }
            }
            return;
        }
        pc.bitbuf[pc.pos] = bit;
        pc.pos += 1;
        if pc.state == 1 && pc.pos == 64 {
            let mut frame = Frame::default();
            let status =
                decode_candidate(&self.targets[pc.matched_target as usize], pc, &mut frame);
            let start = pc.sync_start_sample;
            self.count_result(status);
            match status {
                Status::Ok => {
                    self.report(
                        FoundFrame {
                            sample_index: start,
                            channel_mhz: self.channel_mhz,
                            phase: phase as i32,
                            frame,
                            ..FoundFrame::default()
                        },
                        index,
                        emit,
                    );
                    self.phase_ctx[phase].reset();
                }
                Status::NeedMore => {
                    let pc = &mut self.phase_ctx[phase];
                    pc.state = 2;
                    pc.need_bits = frame.total_bits_from_sync.into();
                    if pc.need_bits > MAX_FRAME_BITS || pc.need_bits <= pc.pos {
                        self.stats.bad_lengths += 1;
                        pc.reset();
                    }
                }
                _ => self.phase_ctx[phase].reset(),
            }
            return;
        }
        if pc.state == 2 && pc.pos == pc.need_bits {
            let mut frame = Frame::default();
            let status =
                decode_candidate(&self.targets[pc.matched_target as usize], pc, &mut frame);
            let start = pc.sync_start_sample;
            self.count_result(status);
            if matches!(status, Status::Ok | Status::Crc24) {
                self.report(
                    FoundFrame {
                        sample_index: start,
                        channel_mhz: self.channel_mhz,
                        phase: phase as i32,
                        frame,
                        ..FoundFrame::default()
                    },
                    index,
                    emit,
                );
            }
            self.phase_ctx[phase].reset();
        }
    }
    fn fir_mac(&mut self, mre: f32, mim: f32, neon: Option<FirKernel>) -> (f32, f32) {
        let pos = self.fir_pos as usize;
        self.fir_delay_re[pos] = mre;
        self.fir_delay_im[pos] = mim;
        let value = if let Some(kernel) = neon {
            self.fir_delay_re[pos + 63] = mre;
            self.fir_delay_im[pos + 63] = mim;
            kernel(
                &self.fir_taps_rev,
                &self.fir_delay_re[pos + 1..pos + 64],
                &self.fir_delay_im[pos + 1..pos + 64],
            )
        } else {
            let mut re = 0.0;
            let mut im = 0.0;
            let mut idx = pos;
            for tap in &self.fir_taps {
                re += tap * self.fir_delay_re[idx];
                im += tap * self.fir_delay_im[idx];
                idx = if idx == 0 { 62 } else { idx - 1 };
            }
            (re, im)
        };
        self.fir_pos = ((pos + 1) % 63) as i32;
        value
    }
    pub fn process(
        &mut self,
        iq: &[i16],
        base: u64,
        m: &Math,
        neon: Option<FirKernel>,
        emit: &mut impl FnMut(&FoundFrame),
    ) -> i32 {
        let n = iq.len() / 2;
        if !(1..=16).contains(&self.sps) || n as u64 > u64::MAX - base {
            return -1;
        }
        if n == 0 {
            return 0;
        }
        let mut result = 0;
        if self.have_sample_counter != 0 {
            if base < self.sample_counter {
                self.stats.rejected_chunks += 1;
                self.stats.rejected_samples += n as u64;
                return 2;
            }
            if base > self.sample_counter {
                self.stats.discontinuities += 1;
                self.stats.missing_samples += base - self.sample_counter;
                self.reset_stream(emit);
                result = 1;
            }
        }
        self.have_sample_counter = 1;
        let sps = self.sps;
        let use_nco = self.offset_hz != 0.0;
        let bypass = self.fir_bypass != 0;
        let box_n = if bypass { self.box_n } else { 0 };
        let warmup = if bypass { box_n as u32 } else { 63 };
        let delay = if bypass { (box_n / 2) as u64 } else { 31 };
        let mut phase = -1;
        for (i, sample) in iq.as_chunks::<2>().0.iter().enumerate() {
            let index = base + i as u64;
            let iv = f32::from(sample[0]);
            let qv = f32::from(sample[1]);
            let mut mre = iv;
            let mut mim = qv;
            if use_nco {
                mre = (f64::from(iv) * self.nco_re - f64::from(qv) * self.nco_im) as f32;
                mim = (f64::from(iv) * self.nco_im + f64::from(qv) * self.nco_re) as f32;
                let nre = self.nco_re * self.nco_inc_re - self.nco_im * self.nco_inc_im;
                let nim = self.nco_re * self.nco_inc_im + self.nco_im * self.nco_inc_re;
                self.nco_re = nre;
                self.nco_im = nim;
                self.nco_renorm_counter += 1;
                if self.nco_renorm_counter >= 4096 {
                    let mag = (m.sqrt)(self.nco_re * self.nco_re + self.nco_im * self.nco_im);
                    if mag > 1e-12 {
                        self.nco_re /= mag;
                        self.nco_im /= mag;
                    }
                    self.nco_renorm_counter = 0;
                }
            }
            let (yre, yim) = if bypass && box_n != 0 {
                let p = self.box_pos as usize;
                self.box_sre += mre - self.box_re[p];
                self.box_sim += mim - self.box_im[p];
                self.box_re[p] = mre;
                self.box_im[p] = mim;
                self.box_pos = if p + 1 == box_n as usize {
                    0
                } else {
                    (p + 1) as i32
                };
                (self.box_sre, self.box_sim)
            } else if bypass {
                (mre, mim)
            } else {
                self.fir_mac(mre, mim, neon)
            };
            if self.warmup_samples < warmup {
                self.warmup_samples += 1;
                self.stats.warmup_samples_discarded += 1;
                continue;
            }
            if index < delay {
                continue;
            }
            let aligned = index - delay;
            if self.have_prev == 0 {
                self.prev_re = yre;
                self.prev_im = yim;
                self.have_prev = 1;
                continue;
            }
            let re = yre * self.prev_re + yim * self.prev_im;
            let im = yim * self.prev_re - yre * self.prev_im;
            self.prev_re = yre;
            self.prev_im = yim;
            let bit = u8::from(im > 0.0 || (im == 0.0 && !im.is_sign_negative() && re < 0.0));
            if phase < 0 {
                phase = (aligned % sps as u64) as i32;
            }
            self.phase_feed(phase as usize, bit, aligned, emit);
            phase += 1;
            if phase == sps {
                phase = 0;
            }
            if self.npend > 0 && aligned > self.pend_deadline {
                self.dedup_flush(emit);
            }
        }
        self.sample_counter = base + n as u64;
        self.stats.samples_processed += n as u64;
        result
    }
}
fn crc_ok(f: &Frame) -> bool {
    f.crc12_ok != 0 && (f.has_crc24 == 0 || f.crc24_ok != 0)
}
fn decode_candidate(target: &Target, phase: &Phase, out: &mut Frame) -> Status {
    let bits = &phase.bitbuf[..phase.pos];
    if target.kind == 0 {
        return frame::decode_broadcast(bits, target.seed, &target.sync_bits, out);
    }
    if target.has_connect_config != 0 {
        let mut cfg = target.connect_config;
        if target.auto_white_seed != 0 {
            let status = frame::decode_connect(bits, &target.sync_bits, out);
            if !matches!(status, Status::NeedConfig | Status::Ok) {
                return status;
            }
            cfg.white_seed = out.seed;
        }
        frame::decode_connect_config(bits, &cfg, out)
    } else {
        frame::decode_connect(bits, &target.sync_bits, out)
    }
}
