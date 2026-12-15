// SPDX-License-Identifier: AGPL-3.0-only

//! Bounded, lossless event storage and gzip logs. The native zlib streams stay
//! at stable addresses until close; records contain process-local pointers.
use core::{
    ffi::{c_char, c_void},
    ptr,
};
use sle_crypto::{engine_abi as alloc, pl_storage_abi as a, runtime_abi as os};

// G stores its event directly, T stores the event together with two counters.
// Keep each node's concrete decoded type when clearing and decompressing it.
macro_rules! load_event {
    ($p:ident, $k:ident, $compact:expr, $result:expr) => {{
        if $compact == 0 {
            (*$p).n_events.add($k as usize)
        } else if !(*$p).active.is_null() && $k == (*(*$p).active).k as u32 {
            (*$p).active.cast_const()
        } else {
            let decoded = &raw mut (*$p).decoded;
            decoded.write_bytes(0, 1);
            if $k < (*$p).n_started
                && $crate::pl_storage::sle_pl_io_store_get(
                    (&raw mut (*$p).store).cast(),
                    $k,
                    decoded.cast(),
                ) != 0
            {
                decoded.write_bytes(0, 1);
                (*$p).err = -(sle_crypto::pl_abi::EIO as i32);
            }
            $result
        }
    }};
}
pub(super) use load_event;

macro_rules! begin_event {
    ($p:ident, $tx:ident, $compact:expr) => {{
        let n = (*$p).n_events.add(if $compact != 0 {
            0
        } else {
            (*$p).n_started as usize
        });
        (*$p).n_started += 1;
        if $compact != 0 {
            n.write_bytes(0, 1);
        }
        (*n).present = 1;
        (*n).k = $tx.k;
        (*n).phys = $tx.ev.phys as u32;
        (*n).mhz = $tx.ev.mhz as u32;
        (*n).seed = u32::from($tx.ev.white_seed);
        (*n).sync = $crate::clock::sle_ns_to_samples($tx.ev.t_ns, sle_crypto::engine_abi::RADIO_FS);
        (*n).gate = -1;
        (*n).anchor = -1;
        (*n).first_dac = -1;
        (*n).peer_rx_tag = -1;
        (*n).peer_sync = (*n).sync;
        (*n).peer_error = i64::MIN;
        (*n).peer_tracking = (*$p).peer_tracking;
        (*n).peer_offset = (*$p).peer_clock.offset;
        (*n).peer_offset_next = (*$p).peer_clock.offset;
        (*n).submit_slack = i64::MIN;
        (*n).selected_ns = $crate::iio::sle_iio_now_ns();
        (*n).outcome = c"incomplete".as_ptr();
        n
    }};
}
pub(super) use begin_event;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_store_close(s: *mut a::sle_pl_io_store) {
    unsafe {
        if !(*s).deflate.state.is_null() {
            a::deflateEnd(&raw mut (*s).deflate);
        }
        if !(*s).inflate.state.is_null() {
            a::inflateEnd(&raw mut (*s).inflate);
        }
        alloc::free((*s).arena.cast());
        alloc::free((*s).ends.cast());
        s.write_bytes(0, 1);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_store_open(
    s: *mut a::sle_pl_io_store,
    count: u32,
    size: usize,
) -> i32 {
    unsafe {
        if count == 0 || count > 288000 || size > u32::MAX as usize {
            return -1;
        }
        (*s).limit = count;
        (*s).size = size as _;
        (*s).capacity = count as usize * 1024;
        (*s).arena = alloc::calloc(1, (*s).capacity as _).cast();
        (*s).ends = alloc::calloc((count + 1) as _, size_of::<u32>() as _).cast();
        if (*s).arena.is_null()
            || (*s).ends.is_null()
            || a::deflateInit_(
                &raw mut (*s).deflate,
                1,
                a::ZLIB_VERSION.as_ptr().cast(),
                size_of::<a::z_stream>() as i32,
            ) != a::Z_OK as i32
            || a::inflateInit_(
                &raw mut (*s).inflate,
                a::ZLIB_VERSION.as_ptr().cast(),
                size_of::<a::z_stream>() as i32,
            ) != a::Z_OK as i32
        {
            sle_pl_io_store_close(s);
            return -1;
        }
        // Fault in the arena before realtime setup, outside event timing.
        for i in (0..(*s).capacity).step_by(4096) {
            (*s).arena.add(i).write_volatile(0);
        }
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_store_put(
    s: *mut a::sle_pl_io_store,
    record: *const c_void,
) -> i32 {
    unsafe {
        if (*s).count >= (*s).limit
            || (*s).used >= (*s).capacity
            || a::deflateReset(&raw mut (*s).deflate) != a::Z_OK as i32
        {
            return -1;
        }
        (*s).deflate.next_in = record.cast_mut().cast();
        (*s).deflate.avail_in = (*s).size as u32;
        (*s).deflate.next_out = (*s).arena.add((*s).used);
        (*s).deflate.avail_out = ((*s).capacity - (*s).used) as u32;
        if a::deflate(&raw mut (*s).deflate, a::Z_FINISH as i32) != a::Z_STREAM_END as i32
            || (*s).deflate.avail_in != 0
        {
            return -1;
        }
        (*s).used += (*s).deflate.total_out as usize;
        (*s).count += 1;
        (*s).ends.add((*s).count as usize).write((*s).used as u32);
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_store_get(
    s: *mut a::sle_pl_io_store,
    k: u32,
    record: *mut c_void,
) -> i32 {
    unsafe {
        if k >= (*s).count || a::inflateReset(&raw mut (*s).inflate) != a::Z_OK as i32 {
            return -1;
        }
        let begin = (*s).ends.add(k as usize).read();
        let end = (*s).ends.add(k as usize + 1).read();
        (*s).inflate.next_in = (*s).arena.add(begin as usize);
        (*s).inflate.avail_in = end - begin;
        (*s).inflate.next_out = record.cast();
        (*s).inflate.avail_out = (*s).size as u32;
        if a::inflate(&raw mut (*s).inflate, a::Z_FINISH as i32) == a::Z_STREAM_END as i32
            && (*s).inflate.avail_in == 0
            && (*s).inflate.avail_out == 0
        {
            0
        } else {
            -1
        }
    }
}

struct Gzip {
    file: a::gzFile,
    limit: i64,
    failed: bool,
}

unsafe extern "C" fn gzip_write(
    cookie: *mut c_void,
    data: *const c_char,
    size: usize,
) -> a::__ssize_t {
    unsafe {
        let g = &mut *cookie.cast::<Gzip>();
        // Reserve trailer/buffer space. Reaching the ceiling is an explicit
        // evidence failure, propagated through fclose and the process status.
        if g.failed || a::gzoffset(g.file) as i64 >= g.limit - 65536 {
            g.failed = true;
            *os::__errno_location() = os::ENOSPC as i32;
            return -1;
        }
        let n = a::gzwrite(g.file, data.cast(), size as u32);
        if n < 0 || n as usize != size {
            g.failed = true;
            *os::__errno_location() = os::EIO as i32;
            return -1;
        }
        n as a::__ssize_t
    }
}

unsafe extern "C" fn gzip_close(cookie: *mut c_void) -> i32 {
    unsafe {
        let g = cookie.cast::<Gzip>();
        let failed = (*g).failed;
        let rc = a::gzclose((*g).file);
        alloc::free(cookie);
        if rc == a::Z_OK as i32 && !failed {
            0
        } else {
            *os::__errno_location() = os::EIO as i32;
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sle_pl_io_log_open(path: *const c_char, events: u32) -> *mut os::FILE {
    unsafe {
        if events == 0 {
            return os::fopen(path, c"w".as_ptr());
        }
        let g = alloc::calloc(1, size_of::<Gzip>() as _).cast::<Gzip>();
        if g.is_null() {
            return ptr::null_mut();
        }
        (*g).limit = 48_000_000 * i64::from(events.div_ceil(96000));
        (*g).file = a::gzopen(path, c"wb1".as_ptr());
        if (*g).file.is_null() {
            alloc::free(g.cast());
            return ptr::null_mut();
        }
        let io = a::cookie_io_functions_t {
            write: Some(gzip_write),
            close: Some(gzip_close),
            ..Default::default()
        };
        let out = a::fopencookie(g.cast(), c"w".as_ptr(), io);
        if out.is_null() {
            gzip_close(g.cast());
        }
        out.cast()
    }
}
