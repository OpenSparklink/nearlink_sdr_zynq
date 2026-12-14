// SPDX-License-Identifier: AGPL-3.0-only

//! Read the exclusive RX profile and identify the expected record driver.
use core::{
    ffi::{CStr, c_char},
    ptr,
};
use sle_crypto::runtime_abi as a;

const PATH_BYTES: usize = 1024;
pub(super) type Path = [c_char; PATH_BYTES];

unsafe fn join(parent: *const c_char, name: *const c_char) -> Option<Path> {
    let mut path = [0; PATH_BYTES];
    let n = unsafe {
        a::snprintf(
            path.as_mut_ptr(),
            PATH_BYTES as _,
            c"%s/%s".as_ptr(),
            parent,
            name,
        )
    };
    (n >= 0 && (n as usize) < PATH_BYTES).then_some(path)
}

unsafe fn text<const N: usize>(path: *const c_char) -> Option<[c_char; N]> {
    unsafe {
        let fd = a::open(path, (a::O_RDONLY | a::O_CLOEXEC) as i32);
        if fd < 0 {
            return None;
        }
        let mut buf = [0; N];
        let n = a::read(fd, buf.as_mut_ptr().cast(), (N - 1) as _);
        let errno = a::__errno_location();
        let saved = *errno;
        a::close(fd);
        *errno = saved;
        if n <= 0 || n as usize == N - 1 {
            return None;
        }
        let mut end = n as usize;
        while end != 0 && matches!(buf[end - 1] as u8, b'\r' | b'\n') {
            end -= 1;
            buf[end] = 0;
        }
        Some(buf)
    }
}

unsafe fn number(path: *const c_char) -> Option<u64> {
    unsafe {
        let buf = text::<96>(path)?;
        if matches!(buf[0] as u8, b'+' | b'-') {
            return None;
        }
        let errno = a::__errno_location();
        let mut end = ptr::null_mut();
        *errno = 0;
        let value = a::strtoull(buf.as_ptr(), &mut end, 0);
        (*errno == 0 && end.cast_const() != buf.as_ptr() && *end == 0).then_some(value)
    }
}

unsafe fn find_iio(root: *const c_char, expected: &CStr) -> Option<Path> {
    unsafe {
        let dir = a::opendir(root);
        if dir.is_null() {
            return None;
        }
        let result = (|| {
            let mut found = None;
            loop {
                let e = a::readdir(dir);
                if e.is_null() {
                    break;
                }
                let name = CStr::from_ptr((*e).d_name.as_ptr());
                if !name.to_bytes().starts_with(b"iio:device") {
                    continue;
                }
                let path = join(root, name.as_ptr())?;
                let attr = join(path.as_ptr(), c"name".as_ptr())?;
                let value = text::<128>(attr.as_ptr())?;
                if CStr::from_ptr(value.as_ptr()) == expected {
                    if found.is_some() {
                        return None;
                    }
                    found = Some(path);
                }
            }
            found
        })();
        a::closedir(dir);
        result
    }
}

pub(super) unsafe fn register(path: *const c_char, address: u32) -> Option<u32> {
    unsafe {
        // The write selects an address for readback. It has no value operand.
        let mut selector = [0; 32];
        let n = a::snprintf(
            selector.as_mut_ptr(),
            selector.len() as _,
            c"0x%08x\n".as_ptr(),
            address,
        );
        let fd = a::open(path, (a::O_WRONLY | a::O_CLOEXEC) as i32);
        if fd < 0 {
            return None;
        }
        let wrote = a::write(fd, selector.as_ptr().cast(), n as _);
        let errno = a::__errno_location();
        let saved = *errno;
        a::close(fd);
        *errno = saved;
        if wrote != n as _ {
            return None;
        }
        u32::try_from(number(path)?).ok()
    }
}

fn gain_mdb(value: &[u8]) -> Option<i32> {
    let digits = value.strip_suffix(b" dB")?;
    let negative = digits.starts_with(b"-");
    let digits = if negative { &digits[1..] } else { digits };
    let dot = digits
        .iter()
        .position(|b| *b == b'.')
        .unwrap_or(digits.len());
    let (whole, frac) = digits.split_at(dot);
    if whole.is_empty() {
        return None;
    }
    let mut db = 0;
    for &digit in whole {
        if !digit.is_ascii_digit() {
            return None;
        }
        db = db * 10 + i32::from(digit - b'0');
        if db > 1000 {
            return None;
        }
    }
    let mut mdb = db * 1000;
    if let Some(frac) = frac.strip_prefix(b".") {
        if frac.is_empty() || !frac.iter().all(u8::is_ascii_digit) {
            return None;
        }
        for (&d, factor) in frac.iter().zip([100, 10, 1]) {
            mdb += i32::from(d - b'0') * factor;
        }
    }
    Some(if negative { -mdb } else { mdb })
}

fn valid(p: &a::sle_pl_io_profile, mhz: i32) -> bool {
    (2402..=2480).contains(&mhz)
        && p.sample_rate == 4_000_000
        && p.phy_fir == 0
        && p.bist == 0
        && p.observe == 0
        && p.tx_buffer == 0
        && p.gain_manual != 0
        && p.rx_lo == mhz as u64 * 1_000_000
        && (0..4).all(|i| {
            let c = p.control[i];
            (c & 0x171) == if i < 2 { 0x51 } else { 0x50 }
                && p.offset[i] >> 16 == 0
                && p.selection[i] & 15 == 0
                && (c & 0x200 == 0
                    || p.coefficient[i] == if i & 1 != 0 { 0x4000 } else { 0x4000_0000 })
        })
}

unsafe fn attr(root: &Path, name: &CStr) -> Option<u64> {
    unsafe { number(join(root.as_ptr(), name.as_ptr())?.as_ptr()) }
}

unsafe fn missing(root: &Path, name: &CStr) -> Option<()> {
    unsafe {
        let path = join(root.as_ptr(), name.as_ptr())?;
        let mut stat = core::mem::MaybeUninit::<a::stat>::uninit();
        (a::stat(path.as_ptr(), stat.as_mut_ptr()) != 0
            && *a::__errno_location() == a::ENOENT as i32)
            .then_some(())
    }
}

unsafe fn debug_registers(debugfs: *const c_char, device: &Path) -> Option<Path> {
    unsafe {
        let name = CStr::from_ptr(device.as_ptr()).to_bytes();
        let base = name.iter().rposition(|b| *b == b'/')? + 1;
        let path = join(debugfs, device.as_ptr().add(base))?;
        join(path.as_ptr(), c"direct_reg_access".as_ptr())
    }
}

unsafe fn profile(
    sysfs: *const c_char,
    debugfs: *const c_char,
    p: &mut a::sle_pl_io_profile,
) -> Option<()> {
    unsafe {
        let adc = find_iio(sysfs, c"cf-ad9361-lpc")?;
        let phy = find_iio(sysfs, c"ad9361-phy")?;
        let dac = find_iio(sysfs, c"cf-ad9361-dds-core-lpc")?;
        p.tx_buffer = u32::try_from(attr(&dac, c"buffer/enable")?).ok()?;
        missing(&adc, c"buffer")?;
        missing(&adc, c"in_voltage_sampling_frequency_available")?;
        p.sample_rate = u32::try_from(attr(&phy, c"in_voltage_sampling_frequency")?).ok()?;
        p.phy_fir = u32::try_from(attr(&phy, c"in_voltage_filter_fir_en")?).ok()?;
        p.rx_lo = attr(&phy, c"out_altvoltage0_RX_LO_frequency")?;
        let mode =
            text::<32>(join(phy.as_ptr(), c"in_voltage0_gain_control_mode".as_ptr())?.as_ptr())?;
        p.gain_manual = u32::from(CStr::from_ptr(mode.as_ptr()) == c"manual");
        let gain = text::<64>(join(phy.as_ptr(), c"in_voltage0_hardwaregain".as_ptr())?.as_ptr())?;
        p.gain_mdb = gain_mdb(CStr::from_ptr(gain.as_ptr()).to_bytes())?;
        let regs = debug_registers(debugfs, &adc)?;
        for i in 0..4 {
            let bank = 0x8000_0400 + i as u32 * 64;
            p.control[i] = register(regs.as_ptr(), bank)?;
            p.offset[i] = register(regs.as_ptr(), bank + 0x10)?;
            p.coefficient[i] = register(regs.as_ptr(), bank + 0x14)?;
            p.selection[i] = register(regs.as_ptr(), bank + 0x18)?;
        }
        let regs = debug_registers(debugfs, &phy)?;
        let bist = u8::try_from(register(regs.as_ptr(), 0x3f4)?).ok()?;
        let observe = u8::try_from(register(regs.as_ptr(), 0x3f5)?).ok()?;
        p.bist = u32::from(bist);
        p.observe = u32::from(observe);
        Some(())
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_profile_read(
    sysfs: *const c_char,
    debugfs: *const c_char,
    mhz: i32,
    p: *mut a::sle_pl_io_profile,
) -> i32 {
    unsafe {
        p.write(a::sle_pl_io_profile::default());
        if profile(sysfs, debugfs, &mut *p).is_some() && valid(&*p, mhz) {
            0
        } else {
            -1
        }
    }
}

// These reads use the same AD9361 instance discovery as the standard RX
// profile. The fixture sets the radio before opening the exclusive PL owner.
pub(super) unsafe fn fast_rx_radio() -> Option<(u64, u32)> {
    unsafe {
        let phy = find_iio(c"/sys/bus/iio/devices".as_ptr(), c"ad9361-phy")?;
        let rate = attr(&phy, c"in_voltage_sampling_frequency")?;
        let lo = attr(&phy, c"out_altvoltage0_RX_LO_frequency")?;
        if rate != 16_000_000 || lo % 1_000_000 != 0 {
            return None;
        }
        let channel = sle_controller::clock::rf_to_phys(i32::try_from(lo / 1_000_000).ok()? - 2402);
        Some((lo, u32::try_from(channel).ok()?))
    }
}
