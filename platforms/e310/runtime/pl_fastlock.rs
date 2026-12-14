// SPDX-License-Identifier: AGPL-3.0-only

//! AD9361 fastlock preparation and ordinary-LO restoration for the PL radio.
use core::{
    ffi::{CStr, c_char},
    ptr, slice,
};
use sle_crypto::{pl_abi as a, runtime_abi as os};

use crate::pl_radio::mono_ns;

const PRIMARY: i32 = 2424;
const PRIMARY_HZ: i64 = 2_424_000_000;
const IO: i32 = -(a::EIO as i32);
const INVALID: i32 = -(a::EINVAL as i32);
const BUSY: i32 = -(a::EBUSY as i32);

const RX_LO: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage0_RX_LO_frequency";
const TX_LO: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage1_TX_LO_frequency";
const RX_RECALL: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage0_RX_LO_fastlock_recall";
const TX_RECALL: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage1_TX_LO_fastlock_recall";
const RX_STORE: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage0_RX_LO_fastlock_store";
const TX_STORE: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage1_TX_LO_fastlock_store";

const RX_SAVE: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage0_RX_LO_fastlock_save";
const TX_SAVE: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage1_TX_LO_fastlock_save";
const RX_LOAD: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage0_RX_LO_fastlock_load";
const TX_LOAD: &CStr = c"/sys/bus/iio/devices/iio:device0/out_altvoltage1_TX_LO_fastlock_load";

fn errno() -> i32 {
    unsafe { *os::__errno_location() }
}
struct File(i32);
impl File {
    fn open(path: &CStr, flags: u32) -> Result<Self, i32> {
        let fd = unsafe { os::open(path.as_ptr(), (flags | os::O_CLOEXEC) as i32) };
        if fd >= 0 { Ok(Self(fd)) } else { Err(-errno()) }
    }
    fn into_fd(self) -> i32 {
        let fd = self.0;
        core::mem::forget(self);
        fd
    }
}
impl Drop for File {
    fn drop(&mut self) {
        unsafe {
            os::close(self.0);
        }
    }
}

fn put(fd: i32, value: i64) -> Result<(), i32> {
    unsafe {
        let mut buf = [0; 32];
        let n = os::snprintf(buf.as_mut_ptr(), buf.len() as _, c"%lld".as_ptr(), value);
        let done = os::pwrite(fd, buf.as_ptr().cast(), n as _, 0);
        if done < 0 {
            Err(-errno())
        } else if done == n as _ {
            Ok(())
        } else {
            Err(IO)
        }
    }
}

fn get(fd: i32) -> Result<i64, i32> {
    unsafe {
        let mut buf = [0; 32];
        let n = os::pread(fd, buf.as_mut_ptr().cast(), (buf.len() - 1) as _, 0);
        if n < 0 {
            return Err(-errno());
        }
        let mut end: *mut c_char = ptr::null_mut();
        *os::__errno_location() = 0;
        let value = os::strtoll(buf.as_ptr(), &mut end, 10);
        if errno() != 0
            || end.cast_const() == buf.as_ptr()
            || (*end != 0 && CStr::from_ptr(end) != c"\n")
        {
            Err(-(a::EPROTO as i32))
        } else {
            Ok(value)
        }
    }
}
fn attr(path: &CStr) -> Result<i64, i32> {
    get(File::open(path, os::O_RDONLY)?.0)
}

// The probe selects slot zero in PL before enabling AD9361 pin control.
pub(super) fn pin_profiles_prepare() -> Result<(), i32> {
    let frequency = [RX_LO, TX_LO];
    let store = [RX_STORE, TX_STORE];
    let recall = [RX_RECALL, TX_RECALL];
    for path in recall {
        require_ordinary(attr(path), BUSY)?;
    }
    for (slot, hz) in [
        (1, a::SLIO_FASTLOCK_SLOT1_HZ),
        (0, a::SLIO_FASTLOCK_SLOT0_HZ),
    ] {
        for dir in 0..2 {
            put(File::open(frequency[dir], os::O_WRONLY)?.0, hz as i64)?;
            within_lo(attr(frequency[dir])?, hz as i64)?;
            put(File::open(store[dir], os::O_WRONLY)?.0, slot)?;
        }
    }
    for (dir, path) in recall.into_iter().enumerate() {
        put(File::open(path, os::O_WRONLY)?.0, 0)?;
        let addr = if dir == 0 { 0x25a } else { 0x29a };
        let mode = sle_radio_pl_io_reg(addr);
        if mode > 255 || mode & 0xe3 != 3 {
            return Err(IO);
        }
    }
    for (dir, path) in [RX_SAVE, TX_SAVE].into_iter().enumerate() {
        let file = File::open(path, os::O_RDWR)?;
        if pin_profile_alc(&file, 0)? >> 1 == pin_profile_alc(&file, 1)? >> 1 {
            // Let the AD9361 driver apply its own same-ALC workaround while
            // the pins still select zero and there is no admitted RF event.
            let select = File::open(recall[dir], os::O_WRONLY)?;
            put(select.0, 1)?;
            put(select.0, 0)?;
            if pin_profile_alc(&file, 0)? >> 1 == pin_profile_alc(&file, 1)? >> 1 {
                return Err(BUSY);
            }
        }
    }
    Ok(())
}

fn pin_profile_data(fd: i32, slot: u8) -> Result<[u8; 16], i32> {
    let mut text = [0u8; 96];
    let bytes = unsafe { os::pread(fd, text.as_mut_ptr().cast(), text.len() as _, 0) };
    if bytes < 0 {
        return Err(-errno());
    }
    let text = core::str::from_utf8(&text[..bytes as usize]).map_err(|_| IO)?;
    let (actual, values) = text.trim_end().split_once(' ').ok_or(IO)?;
    if actual.parse::<u8>().ok() != Some(slot) {
        return Err(IO);
    }
    let mut values = values.split(',');
    let mut data = [0; 16];
    for byte in &mut data {
        *byte = values.next().ok_or(IO)?.parse().map_err(|_| IO)?;
    }
    if values.next().is_some() {
        return Err(IO);
    }
    Ok(data)
}

fn pin_profile_alc(file: &File, slot: u8) -> Result<u8, i32> {
    Ok(pin_profile_data(file.0, slot)?[15])
}

// One slot digit followed by 16 delimiters and at most 16 three-digit bytes.
// The IIO LOAD attribute takes the exact byte count, without a trailing NUL.
fn encode_profile(slot: usize, profile: &[u8; 16], out: &mut [u8; 65]) -> usize {
    out[0] = b'0' + slot as u8;
    let mut n = 1;
    for &byte in profile {
        out[n] = if n == 1 { b' ' } else { b',' };
        n += 1;
        if byte >= 100 {
            out[n] = b'0' + byte / 100;
            n += 1;
        }
        if byte >= 10 {
            out[n] = b'0' + byte / 10 % 10;
            n += 1;
        }
        out[n] = b'0' + byte % 10;
        n += 1;
    }
    n
}

#[test]
fn fastlock_load_matches_iio_decimal_format() {
    extern crate std;
    for slot in 0..8 {
        for base in 0..=u8::MAX {
            let bytes = core::array::from_fn(|i| base.wrapping_add(i as u8));
            let fields = bytes.map(|b| std::format!("{b}")).join(",");
            let mut message = [0; 65];
            let n = encode_profile(slot, &bytes, &mut message);
            assert_eq!(&message[..n], std::format!("{slot} {fields}").as_bytes());
        }
    }
}

// Only one installation may be in flight. The worker gets a by-value
// snapshot of the corrected IIO bytes and descriptors, never the radio,
// link, session owner or any keys. BEGIN/PUBLISH/ABORT stay on the owner.
#[repr(C)]
#[derive(Default)]
struct ProfileWrite {
    save: [i32; 2],
    load: [i32; 2],
    slot: u16,
    skip_readback: u16,
    bytes: [[u8; 16]; 2],
}
const _: () = assert!(size_of::<ProfileWrite>() == 52);

fn read_profiles(save: [i32; 2], slot: u8) -> Result<[[u8; 16]; 2], i32> {
    put(save[0], i64::from(slot))?;
    Ok([
        pin_profile_data(save[0], slot)?,
        pin_profile_data(save[1], slot)?,
    ])
}

impl ProfileWrite {
    fn execute(&self) -> Result<(), i32> {
        for (dir, profile) in self.bytes.iter().enumerate() {
            let mut message = [0; 65];
            let size = encode_profile(self.slot as usize, profile, &mut message);
            let n = unsafe { os::pwrite(self.load[dir], message.as_ptr().cast(), size as _, 0) };
            if n < 0 {
                return Err(-errno());
            }
            if n != size as _ {
                return Err(IO);
            }
        }
        if self.skip_readback == 0 && read_profiles(self.save, self.slot as u8)? != self.bytes {
            return Err(IO);
        }
        Ok(())
    }
}

// A local SEQPACKET pair preserves the boundaries of a request and its
// signed elapsed-time/error reply. No heap allocations on a hop.
struct ProfileWorker {
    socket: File,
    thread: libc::pthread_t,
}

enum Message<'a> {
    Request(&'a mut ProfileWrite),
    Result(&'a mut i64),
}

fn packet(fd: i32, message: Message<'_>, send: bool) -> Result<(), i32> {
    // Both payloads have no padding and admit every bit pattern. Their
    // storage remains exclusively borrowed until the system call returns.
    let (buf, len): (*mut libc::c_void, usize) = match message {
        Message::Request(job) => ((job as *mut ProfileWrite).cast(), size_of::<ProfileWrite>()),
        Message::Result(code) => ((code as *mut i64).cast(), size_of::<i64>()),
    };
    loop {
        let n = unsafe {
            if send {
                libc::send(fd, buf, len, libc::MSG_NOSIGNAL)
            } else {
                libc::recv(fd, buf, len, 0)
            }
        };
        if n == len as isize {
            return Ok(());
        }
        if n >= 0 {
            return Err(IO);
        }
        let err = errno();
        if err != libc::EINTR {
            return Err(-err);
        }
    }
}

extern "C" fn load_profiles(arg: *mut libc::c_void) -> *mut libc::c_void {
    let socket = File(arg as i32);
    // Only the radio owner handles process stop signals and drains the job.
    unsafe {
        let mut blocked = core::mem::zeroed();
        libc::sigemptyset(&mut blocked);
        for sig in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
            libc::sigaddset(&mut blocked, sig);
        }
        if libc::pthread_sigmask(libc::SIG_BLOCK, &blocked, ptr::null_mut()) != 0 {
            return ptr::null_mut();
        }
    }
    let mut job = ProfileWrite::default();
    while packet(socket.0, Message::Request(&mut job), false).is_ok() {
        let start = mono_ns();
        let mut reply = match job.execute() {
            Ok(()) => mono_ns().saturating_sub(start) as i64,
            Err(e) => i64::from(e),
        };
        if packet(socket.0, Message::Result(&mut reply), true).is_err() {
            break;
        }
    }
    ptr::null_mut()
}

impl ProfileWorker {
    fn new() -> Result<Self, i32> {
        let mut fds = [-1; 2];
        if unsafe {
            libc::socketpair(
                libc::AF_UNIX,
                libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC,
                0,
                fds.as_mut_ptr(),
            )
        } != 0
        {
            return Err(-errno());
        }
        let socket = File(fds[0]);
        let peer = File(fds[1]);
        let mut thread = 0;
        let rc = unsafe {
            libc::pthread_create(
                &mut thread,
                ptr::null(),
                load_profiles,
                peer.0 as *mut libc::c_void,
            )
        };
        if rc != 0 {
            return Err(-rc);
        }
        peer.into_fd();
        Ok(Self { socket, thread })
    }
}
impl Drop for ProfileWorker {
    fn drop(&mut self) {
        unsafe {
            libc::shutdown(self.socket.0, libc::SHUT_RDWR);
            libc::pthread_join(self.thread, ptr::null_mut());
        }
    }
}

#[cfg(test)]
#[test]
fn optional_readback_still_requires_both_profile_writes() {
    let fd = File(unsafe { libc::memfd_create(c"profile".as_ptr(), libc::MFD_CLOEXEC) });
    assert!(fd.0 >= 0);
    let mut job = ProfileWrite {
        load: [fd.0; 2],
        save: [-1; 2],
        ..Default::default()
    };
    assert_eq!(job.execute(), Err(-libc::EBADF));
    job.skip_readback = 1;
    assert_eq!(job.execute(), Ok(()));
    job.load[1] = -1;
    assert_eq!(job.execute(), Err(-libc::EBADF));
}

#[test]
fn profile_worker_reports_io_failure_and_can_close() {
    let worker = ProfileWorker::new().unwrap();
    let mut job = ProfileWrite {
        load: [-1; 2],
        save: [-1; 2],
        ..Default::default()
    };
    let mut result = 0;
    packet(worker.socket.0, Message::Request(&mut job), true).unwrap();
    packet(worker.socket.0, Message::Result(&mut result), false).unwrap();
    assert_eq!(result, -i64::from(libc::EBADF));
}

struct Installation {
    write: ProfileWrite,
    request: a::slio_radio_slot,
}
fn slot_command(fd: i32, q: &mut a::slio_radio_slot, operation: u32) -> Result<(), i32> {
    q.operation = operation;
    let rc = unsafe { crate::pl_radio::cmd(fd, a::IOC_SLE_IO_RADIO_SLOT, q) };
    if rc == 0 { Ok(()) } else { Err(rc) }
}

pub(super) struct PinFastlock {
    // Drop the worker before the IIO descriptors it uses.
    worker: Option<ProfileWorker>,
    pending: Option<Installation>,
    save: [File; 2],
    load: [File; 2],
    calibrated: [Option<[[u8; 16]; 2]>; 79],
    generations: [u32; 8],
    alc: [[u8; 2]; 8],
    skip_rolling_readback: bool,
}

impl PinFastlock {
    pub(super) fn enable_prestage(
        &mut self,
        owner_cpu: i32,
        skip_readback: bool,
    ) -> Result<(), i32> {
        if self.worker.is_some() {
            return Err(BUSY);
        }
        let worker = ProfileWorker::new()?;
        // E310 has two CPUs. Respect an unpinned owner, otherwise leave
        // its CPU free for the deadline-sensitive submission and collection.
        if matches!(owner_cpu, 0 | 1) {
            let rc = unsafe {
                let mut cpus = core::mem::zeroed::<libc::cpu_set_t>();
                libc::CPU_SET((owner_cpu ^ 1) as usize, &mut cpus);
                libc::pthread_setaffinity_np(worker.thread, size_of::<libc::cpu_set_t>(), &cpus)
            };
            if rc != 0 {
                return Err(-rc);
            }
        }
        self.worker = Some(worker);
        self.skip_rolling_readback = skip_readback;
        Ok(())
    }

    pub(super) fn new() -> Result<Self, i32> {
        Ok(Self {
            worker: None,
            pending: None,
            save: [
                File::open(RX_SAVE, os::O_RDWR)?,
                File::open(TX_SAVE, os::O_RDWR)?,
            ],
            load: [
                File::open(RX_LOAD, os::O_WRONLY)?,
                File::open(TX_LOAD, os::O_WRONLY)?,
            ],
            calibrated: [None; 79],
            generations: [0; 8],
            alc: [[0; 2]; 8],
            skip_rolling_readback: false,
        })
    }

    fn read(&self, slot: u8) -> Result<[[u8; 16]; 2], i32> {
        // SAVE uses one selector shared by both synthesizers.
        read_profiles(self.save.each_ref().map(|file| file.0), slot)
    }

    pub(super) fn calibrate(&mut self, channels: &[u8]) -> Result<(), i32> {
        for path in [RX_RECALL, TX_RECALL] {
            require_ordinary(attr(path), BUSY)?;
        }
        let lo = [
            File::open(RX_LO, os::O_WRONLY)?,
            File::open(TX_LO, os::O_WRONLY)?,
        ];
        let store = [
            File::open(RX_STORE, os::O_WRONLY)?,
            File::open(TX_STORE, os::O_WRONLY)?,
        ];
        for &channel in channels {
            if usize::from(channel) >= self.calibrated.len() {
                return Err(INVALID);
            }
            let hz = 2_402_000_000 + i64::from(channel) * 1_000_000;
            for (dir, path) in [RX_LO, TX_LO].into_iter().enumerate() {
                put(lo[dir].0, hz)?;
                within_lo(attr(path)?, hz)?;
                put(store[dir].0, 0)?;
            }
            self.calibrated[usize::from(channel)] = Some(self.read(0)?);
        }
        Ok(())
    }

    pub(super) fn enable(&mut self, channel: u8) -> Result<(), i32> {
        self.enable_slot_zero(Some(2_402_000_000 + i64::from(channel) * 1_000_000))
    }

    pub(super) fn enable_loaded_slot_zero(&mut self) -> Result<(), i32> {
        self.enable_slot_zero(None)
    }

    fn enable_slot_zero(&mut self, tune_hz: Option<i64>) -> Result<(), i32> {
        for (path, recall, address) in [(RX_LO, RX_RECALL, 0x25a), (TX_LO, TX_RECALL, 0x29a)] {
            if let Some(hz) = tune_hz {
                put(File::open(path, os::O_WRONLY)?.0, hz)?;
                within_lo(attr(path)?, hz)?;
            }
            put(File::open(recall, os::O_RDWR)?.0, 0)?;
            let mode = sle_radio_pl_io_reg(address);
            if mode > 255 || mode & 0xe3 != 3 {
                return Err(IO);
            }
        }
        let actual = self.read(0)?;
        self.alc[0] = [actual[0][15], actual[1][15]];
        Ok(())
    }

    pub(super) fn can_follow(&self, slot: usize, previous: usize) -> bool {
        slot == previous
            || (0..2).all(|dir| self.alc[slot][dir] >> 1 != self.alc[previous][dir] >> 1)
    }

    fn begin(
        &mut self,
        fd: i32,
        b: &a::sle_io_backend,
        slot: usize,
        channel: u8,
        previous: Option<usize>,
    ) -> Result<Installation, i32> {
        if self.pending.is_some() {
            return Err(BUSY);
        }
        let mut bytes = self
            .calibrated
            .get(usize::from(channel))
            .copied()
            .flatten()
            .ok_or(INVALID)?;
        let generation = self.generations[slot]
            .checked_add(1)
            .ok_or(-(a::EOVERFLOW as i32))?;
        let mut request = a::slio_radio_slot {
            size: size_of::<a::slio_radio_slot>() as u32,
            operation: a::SLIO_RADIO_SLOT_BEGIN,
            session_id: b.session,
            epoch: b.epoch,
            profile_gen: b.profile_gen,
            slot: slot as u32,
            slot_gen: generation,
            rf_channel: u32::from(channel),
        };
        slot_command(fd, &mut request, a::SLIO_RADIO_SLOT_BEGIN)?;
        self.generations[slot] = generation;
        for (dir, profile) in bytes.iter_mut().enumerate() {
            // A GPIO recall does not run the vendor same-ALC workaround.
            if previous.is_some_and(|from| profile[15] >> 1 == self.alc[from][dir] >> 1) {
                profile[15] = profile[15].wrapping_add(2);
            }
        }
        Ok(Installation {
            request,
            write: ProfileWrite {
                save: self.save.each_ref().map(|file| file.0),
                load: self.load.each_ref().map(|file| file.0),
                slot: slot as u16,
                // Calibration and the first slot have no predecessor. Always
                // verify them, even when subsequent rolling loads opt out.
                skip_readback: u16::from(self.skip_rolling_readback && previous.is_some()),
                bytes,
            },
        })
    }

    fn publish(
        &mut self,
        fd: i32,
        mut op: Installation,
        status: Result<(), i32>,
    ) -> Result<u32, i32> {
        let result =
            status.and_then(|()| slot_command(fd, &mut op.request, a::SLIO_RADIO_SLOT_PUBLISH));
        if let Err(err) = result {
            slot_command(fd, &mut op.request, a::SLIO_RADIO_SLOT_ABORT)?;
            return Err(err);
        }
        self.alc[op.write.slot as usize] = op.write.bytes.map(|profile| profile[15]);
        Ok(op.request.slot_gen)
    }

    pub(super) fn install(
        &mut self,
        fd: i32,
        b: &a::sle_io_backend,
        slot: usize,
        channel: u8,
        previous: Option<usize>,
    ) -> Result<u32, i32> {
        let op = self.begin(fd, b, slot, channel, previous)?;
        let status = op.write.execute();
        self.publish(fd, op, status)
    }

    pub(super) fn start_install(
        &mut self,
        fd: i32,
        b: &a::sle_io_backend,
        slot: usize,
        channel: u8,
        previous: Option<usize>,
    ) -> Result<(), i32> {
        let socket = self.worker.as_ref().ok_or(INVALID)?.socket.0;
        let mut op = self.begin(fd, b, slot, channel, previous)?;
        if let Err(err) = packet(socket, Message::Request(&mut op.write), true) {
            slot_command(fd, &mut op.request, a::SLIO_RADIO_SLOT_ABORT)?;
            return Err(err);
        }
        self.pending = Some(op);
        Ok(())
    }

    pub(super) fn finish_install(
        &mut self,
        fd: i32,
        commit: bool,
    ) -> Result<Option<(usize, i32, u32, u64)>, i32> {
        let Some(mut op) = self.pending.take() else {
            return Ok(None);
        };
        let mut elapsed = 0_i64;
        let status = packet(
            self.worker.as_ref().ok_or(INVALID)?.socket.0,
            Message::Result(&mut elapsed),
            false,
        )
        .and(if elapsed < 0 {
            Err(elapsed as i32)
        } else {
            Ok(())
        });
        if !commit {
            slot_command(fd, &mut op.request, a::SLIO_RADIO_SLOT_ABORT)?;
            status?;
            return Ok(None);
        }
        let slot = op.request.slot as usize;
        let mhz = 2402 + op.request.rf_channel as i32;
        let generation = self.publish(fd, op, status)?;
        Ok(Some((slot, mhz, generation, elapsed as u64)))
    }
}

pub(super) fn pin_profiles_restore(initial: [i64; 2]) -> Result<(), i32> {
    let restore = |dir: usize, path, recall| -> Result<(), i32> {
        let lo = File::open(path, os::O_WRONLY)?;
        // Directly force a different ordinary rate to leave the hardware and
        // AD9361 clock framework in agreement after the last pin-selected slot.
        put(lo.0, a::SLIO_FASTLOCK_SLOT1_HZ as i64)?;
        put(lo.0, a::SLIO_FASTLOCK_SLOT0_HZ as i64)?;
        put(lo.0, initial[dir])?;
        require_ordinary(attr(recall), IO)?;
        // The clock framework can quantize a previously read-back rate again.
        within_lo(attr(path)?, initial[dir])
    };
    let rx = restore(0, RX_LO, RX_RECALL);
    let tx = restore(1, TX_LO, TX_RECALL);
    rx.and(tx)
}

pub(super) fn pin_profile_home() -> Result<[i64; 2], i32> {
    Ok([attr(RX_LO)?, attr(TX_LO)?])
}

fn radio_ioctl(fd: i32, request: &mut a::slio_radio) -> Result<(), i32> {
    let rc = unsafe { crate::pl_radio::cmd(fd, a::IOC_SLE_IO_RADIO, request) };
    if rc == 0 { Ok(()) } else { Err(rc) }
}

pub(super) fn timed_recall_queue(
    fd: i32,
    b: &mut a::sle_io_backend,
    slot: u32,
    at: u64,
) -> Result<a::slio_radio, i32> {
    b.radio_command = b
        .radio_command
        .checked_add(1)
        .ok_or(-(a::EOVERFLOW as i32))?;
    let identity = a::slio_radio {
        size: size_of::<a::slio_radio>() as u32,
        session_id: b.session,
        epoch: b.epoch,
        command_id: b.radio_command,
        profile_gen: b.profile_gen,
        ..Default::default()
    };
    let ready = at
        .checked_add(u64::from(a::SLIO_FASTLOCK_SETTLE_SAMPLES))
        .ok_or(-(a::EOVERFLOW as i32))?;
    radio_ioctl(
        fd,
        &mut a::slio_radio {
            operation: a::SLIO_RADIO_SUBMIT,
            hop_start_sample: at,
            deadline_sample: ready,
            rx_slot: slot,
            tx_slot: slot,
            timeout_ms: 100,
            ..identity
        },
    )?;
    Ok(identity)
}

pub(super) fn timed_recall_batch(
    fd: i32,
    b: &a::sle_io_backend,
    batch_id: u64,
    schedule_gen: u64,
    entries: &[a::slio_radio_batch_entry],
) -> Result<(), i32> {
    let mut q = a::slio_radio_batch::default();
    if entries.is_empty() || entries.len() > q.entries.len() {
        return Err(INVALID);
    }
    q.version = (a::SLIO_RADIO_BATCH_VERSION as u16).to_le();
    q.header_bytes = (core::mem::offset_of!(a::slio_radio_batch, entries) as u16).to_le();
    q.entry_bytes = (size_of::<a::slio_radio_batch_entry>() as u16).to_le();
    q.count = (entries.len() as u16).to_le();
    q.session_id = b.session.to_le();
    q.epoch = b.epoch.to_le();
    q.batch_id = batch_id.to_le();
    q.schedule_gen = schedule_gen.to_le();
    q.profile_gen = b.profile_gen.to_le();
    q.entries[..entries.len()].copy_from_slice(entries);
    let rc = unsafe { crate::pl_radio::cmd(fd, a::IOC_SLE_IO_RADIO_BATCH, &mut q) };
    if rc == 0 { Ok(()) } else { Err(rc) }
}

pub(super) fn timed_recall_query(fd: i32) -> Result<a::slio_radio, i32> {
    let mut q = a::slio_radio {
        size: size_of::<a::slio_radio>() as u32,
        ..Default::default()
    };
    radio_ioctl(fd, &mut q)?;
    Ok(q)
}

pub(super) fn timed_recall(
    fd: i32,
    b: &mut a::sle_io_backend,
    slot: u32,
    at: u64,
    cancel: bool,
) -> Result<a::slio_radio, i32> {
    let identity = timed_recall_queue(fd, b, slot, at)?;
    if cancel {
        radio_ioctl(
            fd,
            &mut a::slio_radio {
                operation: a::SLIO_RADIO_CANCEL,
                ..identity
            },
        )?;
    }
    timed_recall_wait(fd, b, identity.command_id, at, cancel, 100)
}

pub(super) fn timed_recall_wait(
    fd: i32,
    b: &a::sle_io_backend,
    id: u64,
    at: u64,
    cancel: bool,
    timeout_ms: u64,
) -> Result<a::slio_radio, i32> {
    let receipt = timed_recall_terminal(fd, b, id, timeout_ms)?;
    if cancel {
        if receipt.error != -(a::ECANCELED as i32) || receipt.started != 0 {
            return Err(IO);
        }
    } else if receipt.error != 0
        || receipt.started != 1
        || receipt.first_sample != at
        || receipt.last_sample != at + u64::from(a::SLIO_FASTLOCK_SETTLE_SAMPLES)
    {
        return Err(if receipt.error != 0 {
            receipt.error
        } else {
            IO
        });
    }
    Ok(receipt)
}

pub(super) fn timed_recall_terminal(
    fd: i32,
    b: &a::sle_io_backend,
    id: u64,
    timeout_ms: u64,
) -> Result<a::slio_radio, i32> {
    let deadline = mono_ns().saturating_add(timeout_ms * 1_000_000);
    loop {
        let receipt = timed_recall_query(fd)?;
        if receipt.command_id != id
            || receipt.session_id != b.session
            || receipt.epoch != b.epoch
            || receipt.profile_gen != b.profile_gen
        {
            return Err(-(a::ESTALE as i32));
        }
        if receipt.state == a::SLIO_RADIO_JOB_DONE {
            return Ok(receipt);
        }
        if mono_ns() >= deadline {
            return Err(-(a::ETIMEDOUT as i32));
        }
        let pause = os::timespec {
            tv_sec: 0,
            tv_nsec: 50_000,
        };
        unsafe { os::nanosleep(&pause, ptr::null_mut()) };
    }
}

pub(super) fn timed_recall_cancel(fd: i32, receipt: &a::slio_radio) -> Result<(), i32> {
    radio_ioctl(
        fd,
        &mut a::slio_radio {
            size: size_of::<a::slio_radio>() as u32,
            operation: a::SLIO_RADIO_CANCEL,
            session_id: receipt.session_id,
            epoch: receipt.epoch,
            profile_gen: receipt.profile_gen,
            command_id: receipt.command_id,
            ..Default::default()
        },
    )
}

pub(super) fn timed_recall_ack(fd: i32, b: &a::sle_io_backend, id: u64) -> i32 {
    let mut request = a::slio_radio {
        size: size_of::<a::slio_radio>() as u32,
        operation: a::SLIO_RADIO_ACK,
        session_id: b.session,
        epoch: b.epoch,
        command_id: id,
        profile_gen: b.profile_gen,
        ..Default::default()
    };
    unsafe { crate::pl_radio::cmd(fd, a::IOC_SLE_IO_RADIO, &mut request) }
}

pub(super) fn timed_event_fields(event: &mut a::slio_event, receipt: &a::slio_radio, hz: u64) {
    event.radio_mode = (a::SLIO_FASTLOCK_MODE as u16).to_le();
    event.hop_start_sample = receipt.hop_start_sample.to_le();
    event.radio_ready_by_sample = receipt.deadline_sample.to_le();
    event.frequency_hz = hz.to_le();
    event.hop_plan_ref = a::slio_ref {
        id: receipt.command_id.to_le(),
        generation: receipt.profile_gen.to_le(),
        kind: (a::SLIO_HOP_PLAN as u16).to_le(),
        ..Default::default()
    };
}

#[unsafe(no_mangle)]
pub extern "C" fn sle_radio_pl_io_reg(address: u32) -> u32 {
    unsafe {
        const PATH: &CStr = c"/sys/kernel/debug/iio/iio:device0/direct_reg_access";
        crate::pl_io_profile::register(PATH.as_ptr(), address)
            .filter(|&value| value <= 255)
            .unwrap_or(0x100)
    }
}

fn ordinary_regs(out: &mut [u8; 24]) -> Result<(), i32> {
    // LO divider/words, selectors, ready/calibration state, and VCO lock.
    let regs = [
        (5, 255),
        (0x231, 255),
        (0x232, 7),
        (0x233, 255),
        (0x234, 255),
        (0x235, 127),
        (0x271, 255),
        (0x272, 7),
        (0x273, 255),
        (0x274, 255),
        (0x275, 127),
        (0x25a, 0xe3),
        (0x29a, 0xe3),
        (0x015, 3),
        (0x230, 1),
        (0x270, 1),
        (0x236, 128),
        (0x238, 1),
        (0x25f, 3),
        (0x247, 2),
        (0x287, 2),
        (0x276, 128),
        (0x278, 1),
        (0x29f, 3),
    ];
    for (value, (addr, mask)) in out.iter_mut().zip(regs) {
        let reg = u8::try_from(sle_radio_pl_io_reg(addr)).map_err(|_| IO)?;
        *value = reg & mask;
    }
    if out[11] & 1 != 0 || out[12] & 1 != 0 || out[19] == 0 || out[20] == 0 {
        Err(BUSY)
    } else {
        Ok(())
    }
}

// A1 broadcast cannot submit PL radio jobs (slio_fastlock_admit requires
// a connected PHY). AD9361 samples these two booleans on every IIO recall,
// including its same-ALC workaround. Change only the G access interval.
const PINCONTROL: [&CStr; 2] = [
    c"/sys/kernel/debug/iio/iio:device0/adi,rx-fastlock-pincontrol-enable",
    c"/sys/kernel/debug/iio/iio:device0/adi,tx-fastlock-pincontrol-enable",
];

fn pin_enabled(value: Result<i64, i32>) -> Result<bool, i32> {
    match value {
        Ok(0) => Ok(false),
        Ok(1) => Ok(true),
        Ok(_) => Err(IO),
        Err(e) if e == -(a::ENOENT as i32) => Ok(false),
        Err(e) => Err(e),
    }
}

fn set_pincontrol(path: &CStr, enabled: bool) -> Result<(), i32> {
    let fd = File::open(path, os::O_RDWR)?;
    let value = i64::from(enabled);
    put(fd.0, value)?;
    restored(get(fd.0)?, value)
}

fn access_spi(r: &mut a::sle_radio_pl_io) -> Result<(), i32> {
    let snapshot = [
        pin_enabled(attr(PINCONTROL[0]))?,
        pin_enabled(attr(PINCONTROL[1]))?,
    ];
    for (dir, enabled) in snapshot.into_iter().enumerate() {
        if enabled {
            // Even a failed readback may follow a successful write.
            r.restore_pincontrol[dir] = true;
            set_pincontrol(PINCONTROL[dir], false)?;
        }
    }
    Ok(())
}

pub(crate) fn restore_access_pincontrol(r: &mut a::sle_radio_pl_io) -> Result<(), i32> {
    let mut result = Ok(());
    for (pending, path) in r.restore_pincontrol.iter_mut().zip(PINCONTROL) {
        if *pending {
            let status = set_pincontrol(path, true);
            *pending = status.is_err();
            result = result.and(status);
        }
    }
    result
}

#[unsafe(no_mangle)]
pub extern "C" fn sle_radio_pl_io_check_slot(tx: i32, slot: i32) -> i32 {
    let offset = if tx != 0 { 0x40 } else { 0 };
    let mode = sle_radio_pl_io_reg(0x25a + offset);
    let ready = sle_radio_pl_io_reg(0x015);
    let bypass = sle_radio_pl_io_reg(0x230 + offset);
    check_spi_slot(tx, slot, mode, ready, bypass)
}

fn check_spi_slot(tx: i32, slot: i32, mode: u32, ready: u32, bypass: u32) -> i32 {
    if !(0..=7).contains(&slot)
        || mode > 255
        || ready > 255
        || bypass > 255
        || mode & 0xe3 != ((slot as u32) << 5 | 1)
        || ready & (if tx != 0 { 1 } else { 2 }) == 0
        || bypass & 1 == 0
    {
        IO
    } else {
        0
    }
}

#[test]
fn access_overrides_only_enabled_pins_and_requires_spi_slot_readback() {
    assert_eq!(pin_enabled(Ok(1)), Ok(true));
    assert_eq!(pin_enabled(Ok(0)), Ok(false));
    assert_eq!(pin_enabled(Err(-(a::ENOENT as i32))), Ok(false));
    assert_eq!(pin_enabled(Err(IO)), Err(IO));
    for (tx, ready) in [(0, 2), (1, 1)] {
        for slot in 0..8 {
            let mode = (slot as u32) << 5 | 1;
            assert_eq!(check_spi_slot(tx, slot, mode, ready, 1), 0);
            assert_eq!(check_spi_slot(tx, slot, mode | 2, ready, 1), IO);
            assert_eq!(check_spi_slot(tx, slot ^ 1, mode, ready, 1), IO);
            assert_eq!(check_spi_slot(tx, slot, mode, ready ^ 3, 1), IO);
            assert_eq!(check_spi_slot(tx, slot, mode, ready, 0), IO);
        }
    }
}

fn require_ordinary(result: Result<i64, i32>, unexpected: i32) -> Result<(), i32> {
    match result {
        Err(INVALID) => Ok(()),
        Ok(_) => Err(unexpected),
        Err(e) => Err(e),
    }
}
fn within_lo(actual: i64, expected: i64) -> Result<(), i32> {
    if actual.abs_diff(expected) <= 10 {
        Ok(())
    } else {
        Err(IO)
    }
}

pub(super) fn save_lo(r: &mut a::sle_radio_pl_io) -> Result<(), i32> {
    r.initial_rx_hz = attr(RX_LO)?;
    r.initial_tx_hz = attr(TX_LO)?;
    Ok(())
}

fn preload(r: &mut a::sle_radio_pl_io, aux: &[i32]) -> Result<(), i32> {
    r.slot_mhz[0] = PRIMARY;
    for (i, &mhz) in aux.iter().enumerate() {
        if !(2403..=2479).contains(&mhz) || r.slot_mhz[..=i].contains(&mhz) {
            return Err(INVALID);
        }
        r.slot_mhz[i + 1] = mhz;
    }
    r.recall_fd = File::open(RX_RECALL, os::O_RDWR)?.into_fd();
    require_ordinary(get(r.recall_fd), BUSY)?;
    require_ordinary(attr(TX_RECALL), BUSY)?;
    save_lo(r)?;
    within_lo(r.initial_rx_hz, PRIMARY_HZ).map_err(|_| INVALID)?;
    within_lo(r.initial_tx_hz, PRIMARY_HZ).map_err(|_| INVALID)?;
    ordinary_regs(&mut r.ordinary_regs)?;
    let rx_store = File::open(RX_STORE, os::O_WRONLY)?;
    r.tx_recall_fd = File::open(TX_RECALL, os::O_RDWR)?.into_fd();
    let tx_store = File::open(TX_STORE, os::O_WRONLY)?;
    r.restore_lo = 1;
    let save = if r.dynamic_aux != 0 {
        Some([
            File::open(RX_SAVE, os::O_RDWR)?,
            File::open(TX_SAVE, os::O_RDWR)?,
        ])
    } else {
        None
    };
    // Use slot seven as scratch first, then populate the resident slots last.
    let resident = r.slot_mhz;
    let other = (0..76)
        .map(|ch| crate::clock::sle_phys_to_mhz(ch))
        .filter(|mhz| !resident.contains(mhz));
    let slots = other
        .filter(|_| save.is_some())
        .map(|mhz| (7, mhz))
        .chain(resident[..=aux.len()].iter().copied().enumerate());
    for (i, mhz) in slots {
        let hz = i64::from(mhz) * 1_000_000;
        put(r.rx_lo_fd, hz)?;
        put(r.tx_lo_fd, hz)?;
        within_lo(attr(TX_LO)?, hz)?;

        within_lo(attr(RX_LO)?, hz)?;
        put(rx_store.0, i as i64)?;
        put(tx_store.0, i as i64)?;
        if let Some(save) = &save {
            if mhz == PRIMARY {
                continue;
            }
            let channel = crate::clock::sle_rf_to_phys(mhz - 2402) as usize;
            // The driver shares the save selector between RX and TX.
            put(save[0].0, i as i64)?;
            for (dir, fd) in save.iter().enumerate() {
                let profile = &mut r.fast_profiles[dir][channel];
                let n = unsafe {
                    os::pread(
                        fd.0,
                        profile.text.as_mut_ptr().cast(),
                        profile.text.len() as _,
                        0,
                    )
                };
                if n < 0 {
                    return Err(-errno());
                }
                let bytes = &profile.text[..n as usize];
                if !bytes.starts_with(&[b'0' + i as u8, b' '])
                    || !bytes.ends_with(b"\n")
                    || bytes.iter().filter(|&&b| b == b',').count() != 15
                {
                    return Err(IO);
                }
                profile.len = n as u8;
            }
        }
    }
    r.tx_slot_mhz = resident;
    r.replace_slot = 1;
    drop(rx_store);
    drop(tx_store);
    put(r.rx_lo_fd, PRIMARY_HZ)?;
    put(r.tx_lo_fd, PRIMARY_HZ)?;

    access_spi(r)?;
    for i in (0..=aux.len()).rev() {
        put(r.recall_fd, i as i64)?;
        put(r.tx_recall_fd, i as i64)?;

        if sle_radio_pl_io_check_slot(0, i as i32) != 0
            || sle_radio_pl_io_check_slot(1, i as i32) != 0
        {
            return Err(IO);
        }
    }
    if get(r.recall_fd)? != 0 {
        return Err(IO);
    }
    r.nslots = aux.len() as i32 + 1;
    r.rx_mhz = PRIMARY;
    r.tx_mhz = PRIMARY;

    Ok(())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_preload(
    r: *mut a::sle_radio_pl_io,
    aux: *const i32,
    n: u32,
) -> i32 {
    unsafe {
        let r = &mut *r;
        if !(1..=7).contains(&n) || aux.is_null() || r.running != 0 || r.recall_fd >= 0 {
            return INVALID;
        }
        match preload(r, slice::from_raw_parts(aux, n as usize)) {
            Ok(()) => 0,
            Err(e) => restore_access_pincontrol(r).err().unwrap_or(e),
        }
    }
}

fn load_profile(r: &mut a::sle_radio_pl_io, tx: bool, mhz: i32, slot: usize) -> Result<(), i32> {
    let channel = crate::clock::sle_rf_to_phys(mhz - 2402);
    if !(0..76).contains(&channel) {
        return Err(INVALID);
    }
    let profile = &mut r.fast_profiles[usize::from(tx)][channel as usize];
    let fd = File::open(if tx { TX_LOAD } else { RX_LOAD }, os::O_WRONLY)?;
    profile.text[0] = b'0' + slot as u8;
    let n = unsafe { os::pwrite(fd.0, profile.text.as_ptr().cast(), profile.len.into(), 0) };
    if n < 0 {
        Err(-errno())
    } else if n != profile.len.into() {
        Err(IO)
    } else {
        Ok(())
    }
}

pub fn prepare_aux_tx(r: &mut a::sle_radio_pl_io, mhz: i32) -> Result<(), i32> {
    let slot = r.slot_mhz.iter().position(|&v| v == mhz).ok_or(INVALID)?;
    if r.tx_slot_mhz[slot] != mhz {
        load_profile(r, true, mhz, slot)?;
        r.tx_slot_mhz[slot] = mhz;
    }
    Ok(())
}

fn tune(r: &mut a::sle_radio_pl_io, tx: bool, mhz: i32) -> Result<(), i32> {
    if r.nslots != 0 && tx && r.tx_recall_fd < 0 {
        return Err(-(a::EPERM as i32));
    }
    let current = if tx { r.tx_mhz } else { r.rx_mhz };
    if current == mhz {
        return Ok(());
    }
    let rc = if r.nslots != 0 {
        let slot = match r.slot_mhz[..r.nslots as usize]
            .iter()
            .position(|&x| x == mhz)
        {
            Some(slot) => slot,
            None if r.dynamic_aux != 0 && !tx => {
                let slot = r.replace_slot as usize;
                load_profile(r, false, mhz, slot)?;
                r.slot_mhz[slot] = mhz;
                r.replace_slot = 1 + r.replace_slot % 7;
                slot
            }
            None => return Err(-(a::ENOENT as i32)),
        };
        if tx && r.dynamic_aux != 0 {
            prepare_aux_tx(r, mhz)?;
        }
        put(if tx { r.tx_recall_fd } else { r.recall_fd }, slot as i64)
    } else {
        put(
            if tx { r.tx_lo_fd } else { r.rx_lo_fd },
            i64::from(mhz) * 1_000_000,
        )
    };
    let current = if tx { &mut r.tx_mhz } else { &mut r.rx_mhz };
    *current = if rc.is_ok() { mhz } else { 0 };
    rc
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_tune(
    r: *mut a::sle_radio_pl_io,
    tx: i32,
    mhz: i32,
) -> i32 {
    unsafe { tune(&mut *r, tx != 0, mhz).err().unwrap_or(0) }
}

fn stamp(r: &mut a::sle_radio_pl_io) {
    unsafe {
        let errno = os::__errno_location();
        let saved = *errno;
        r.recall_ns[r.recall_count as usize] = mono_ns();
        r.recall_count += 1;
        *errno = saved;
    }
}

fn restored(actual: i64, expected: i64) -> Result<(), i32> {
    if actual == expected { Ok(()) } else { Err(IO) }
}

fn restore(r: &mut a::sle_radio_pl_io) -> Result<(), i32> {
    let lo = restore_frequency(r);
    restore_access_pincontrol(r).and(lo)
}

fn restore_frequency(r: &mut a::sle_radio_pl_io) -> Result<(), i32> {
    if r.restore_lo == 0 {
        return Ok(());
    }
    if r.recall_fd < 0 {
        // Direct writes bypass the channel cache and do not apply the run's RX offset.
        let home = |fd, path, hz| {
            put(fd, hz)?;
            restored(attr(path)?, hz)
        };
        let rx = home(r.rx_lo_fd, RX_LO, r.initial_rx_hz);
        let tx = home(r.tx_lo_fd, TX_LO, r.initial_tx_hz);
        rx.and(tx)?;
        r.restore_lo = 0;
        return Ok(());
    }
    r.recall_count = 0;
    stamp(r);
    r.nslots = 0;
    r.rx_mhz = 0;
    // Force a real transition. Try both home writes even if the away failed.
    let away = i64::from(r.slot_mhz[1]) * 1_000_000;
    let rx = put(r.rx_lo_fd, away);
    stamp(r);
    let tx = if r.tx_recall_fd >= 0 {
        put(r.tx_lo_fd, away)
    } else {
        Ok(())
    };
    stamp(r);
    let rx_home = put(r.rx_lo_fd, PRIMARY_HZ);
    stamp(r);
    let tx_home = if r.tx_recall_fd >= 0 {
        put(r.tx_lo_fd, PRIMARY_HZ)
    } else {
        Ok(())
    };
    stamp(r);
    if [rx, tx, rx_home, tx_home].iter().any(Result::is_err) {
        return Err(IO);
    }
    let recall = get(r.recall_fd);
    stamp(r);
    require_ordinary(recall, IO)?;
    let rx = attr(RX_LO);
    stamp(r);
    restored(rx?, r.initial_rx_hz)?;
    let tx = attr(TX_LO);
    stamp(r);
    restored(tx?, r.initial_tx_hz)?;
    let tx_recall = attr(TX_RECALL);
    stamp(r);
    if tx_recall != Err(INVALID) {
        return Err(IO);
    }
    let mut after = [0; 24];
    let regs = ordinary_regs(&mut after);
    stamp(r);
    regs?;
    if after != r.ordinary_regs {
        return Err(IO);
    }
    r.restore_lo = 0;
    stamp(r);
    Ok(())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_restore_lo(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe { restore(&mut *r).err().unwrap_or(0) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_radio_pl_io_end_recall(r: *mut a::sle_radio_pl_io) -> i32 {
    unsafe {
        let r = &mut *r;
        if r.recall_fd < 0 || r.tx_state == a::SLE_PL_IO_TX_PENDING as i32 {
            return INVALID;
        }
        if let Err(e) = restore(r) {
            return e;
        }
        if r.tx_recall_fd >= 0 {
            os::close(r.tx_recall_fd);
        }
        os::close(r.recall_fd);
        r.recall_fd = -1;
        r.tx_recall_fd = -1;
        r.rx_mhz = PRIMARY;
        r.tx_mhz = PRIMARY;
        r.restore_lo = 1;
        0
    }
}
