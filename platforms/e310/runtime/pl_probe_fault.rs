// SPDX-License-Identifier: AGPL-3.0-only

//! Interrupt a real FETCH copyout at the missing second page of a FUSE mapping.
//! The parent owns FUSE; the child holds the last device fd. No device response
//! is simulated: a page READ request is the rendezvous for SIGKILL.
use crate::{
    pl_probe_stimulus::{PROTO, errno, sleep_us},
    pl_radio::mono_ns,
    pl_receipts::sle_io_retained_control,
};
use core::ptr;
use sle_crypto::{pl_abi as a, runtime_abi as os};

pub(super) unsafe fn fetch_fault_exit(
    mut fd: i32,
    b: *mut a::sle_io_backend,
    op: u32,
    target: a::slio_ref,
    bytes: u32,
) -> i32 {
    unsafe {
        if os::sysconf(os::_SC_PAGESIZE as i32) != 4096
            || bytes <= size_of::<a::slio_control>() as u32
        {
            os::close(fd);
            return -(a::EINVAL as i32);
        }
        let fuse = os::open(c"/dev/fuse".as_ptr(), (os::O_RDWR | os::O_CLOEXEC) as i32);
        if fuse < 0 {
            let e = -errno();
            os::close(fd);
            return e;
        }
        let mut path = *b"/tmp/sle-fetch-fault-XXXXXX\0";
        let mut options = [0u8; 128];
        let mut file = [0u8; 128];
        let mut mounted = false;
        let mut pipes = [-1i32; 2];
        let mut child = -1;
        let parent = os::getpid();
        let mut hit = false;
        let outcome = (|| -> Result<(), i32> {
            if os::mkdtemp(path.as_mut_ptr().cast()).is_null() {
                return Err(-errno());
            }
            os::snprintf(
                options.as_mut_ptr().cast(),
                options.len() as _,
                c"fd=%d,rootmode=40000,user_id=0,group_id=0,max_read=4096".as_ptr(),
                fuse,
            );
            if os::mount(
                c"sle-fetch-fault".as_ptr(),
                path.as_ptr().cast(),
                c"fuse".as_ptr(),
                os::SLE_FUSE_MOUNT_FLAGS,
                options.as_ptr().cast(),
            ) != 0
            {
                return Err(-errno());
            }
            mounted = true;
            os::snprintf(
                file.as_mut_ptr().cast(),
                file.len() as _,
                c"%s/page".as_ptr(),
                path.as_ptr(),
            );
            if os::pipe2(pipes.as_mut_ptr(), (os::O_CLOEXEC | os::O_NONBLOCK) as i32) != 0 {
                return Err(-errno());
            }
            child = os::fork();
            if child < 0 {
                return Err(-errno());
            }
            if child == 0 {
                if os::prctl(os::PR_SET_PDEATHSIG as i32, os::SIGKILL as i32) != 0
                    || os::getppid() != parent
                {
                    os::_exit(2);
                }
                os::close(fuse);
                os::close(pipes[0]);
                let backing = os::open(file.as_ptr().cast(), (os::O_RDONLY | os::O_CLOEXEC) as i32);
                if backing < 0 {
                    os::_exit(3);
                }
                let map = os::mmap(
                    ptr::null_mut(),
                    8192,
                    (os::PROT_READ | os::PROT_WRITE) as i32,
                    os::MAP_PRIVATE as i32,
                    backing,
                    0,
                );
                if map as usize == usize::MAX || os::madvise(map, 8192, os::MADV_RANDOM as i32) != 0
                {
                    os::_exit(4);
                }
                let q = sle_io_retained_control(b, op, target);
                let buffer = map.cast::<u8>().add(4096 - size_of_val(&q));
                // Prefault only page zero; the CONTROL input remains resident.
                ptr::copy_nonoverlapping((&raw const q).cast::<u8>(), buffer, size_of_val(&q));
                let mut x = a::slio_xfer {
                    size: size_of::<a::slio_xfer>() as u32,
                    abi_major: a::SLIO_ABI_MAJOR as u16,
                    abi_minor: a::SLIO_ABI_MINOR_RETAINED as u16,
                    buffer_bytes: bytes,
                    user_address: buffer as usize as u64,
                    ..Default::default()
                };
                if os::write(pipes[1], c"I".as_ptr().cast(), 1) != 1 {
                    os::_exit(5);
                }
                os::ioctl(fd, a::IOC_SLE_IO_FETCH, &raw mut x);
                os::_exit(6); // Returning without the observed copyout kill cannot pass.
            }
            os::close(pipes[1]);
            pipes[1] = -1;
            let closed = os::close(fd);
            fd = -1;
            if closed != 0 {
                return Err(-errno());
            }
            let deadline = mono_ns() + 2_000_000_000;
            while !hit {
                if mono_ns() >= deadline {
                    return Err(-(a::ETIMEDOUT as i32));
                }
                let mut ready = os::pollfd {
                    fd: fuse,
                    events: os::POLLIN as i16,
                    revents: 0,
                };
                let polled = os::poll(&mut ready, 1, 20);
                if polled < 0 {
                    return Err(-errno());
                }
                if polled == 0 {
                    continue;
                }
                let mut request = [0u64; 1024];
                let n = os::read(fuse, request.as_mut_ptr().cast(), size_of_val(&request));
                if n < size_of::<os::fuse_in_header>() as isize {
                    return Err(if n < 0 { -errno() } else { PROTO });
                }
                let h = &*request.as_ptr().cast::<os::fuse_in_header>();
                let mut reply = os::fuse_out_header {
                    len: size_of::<os::fuse_out_header>() as u32,
                    unique: h.unique,
                    ..Default::default()
                };
                let mut body = [0u64; 512];
                let mut size = 0usize;
                let mut attr = os::fuse_attr {
                    ino: h.nodeid,
                    size: 8192,
                    blocks: 16,
                    mode: if h.nodeid == u64::from(os::FUSE_ROOT_ID) {
                        os::S_IFDIR | 0o700
                    } else {
                        os::S_IFREG | 0o600
                    },
                    nlink: 1,
                    blksize: 4096,
                    ..Default::default()
                };
                match h.opcode {
                    os::fuse_opcode_FUSE_INIT => {
                        body.as_mut_ptr()
                            .cast::<os::fuse_init_out>()
                            .write(os::fuse_init_out {
                                major: 7,
                                minor: 31,
                                max_write: 4096,
                                max_background: 1,
                                congestion_threshold: 1,
                                time_gran: 1,
                                ..Default::default()
                            });
                        size = size_of::<os::fuse_init_out>();
                    }
                    os::fuse_opcode_FUSE_LOOKUP => {
                        attr.ino = 2;
                        attr.mode = os::S_IFREG | 0o600;
                        body.as_mut_ptr()
                            .cast::<os::fuse_entry_out>()
                            .write(os::fuse_entry_out {
                                nodeid: 2,
                                generation: 2,
                                attr,
                                ..Default::default()
                            });
                        size = size_of::<os::fuse_entry_out>();
                    }
                    os::fuse_opcode_FUSE_GETATTR => {
                        body.as_mut_ptr()
                            .cast::<os::fuse_attr_out>()
                            .write(os::fuse_attr_out {
                                attr,
                                ..Default::default()
                            });
                        size = size_of::<os::fuse_attr_out>();
                    }
                    os::fuse_opcode_FUSE_OPEN => {
                        body.as_mut_ptr()
                            .cast::<os::fuse_open_out>()
                            .write(os::fuse_open_out {
                                fh: 2,
                                ..Default::default()
                            });
                        size = size_of::<os::fuse_open_out>();
                    }
                    os::fuse_opcode_FUSE_READ => {
                        if n < (size_of::<os::fuse_in_header>() + size_of::<os::fuse_read_in>())
                            as isize
                        {
                            return Err(PROTO);
                        }
                        let r = &*ptr::from_ref(h).add(1).cast::<os::fuse_read_in>();
                        if r.offset == 0 && r.size == 4096 {
                            size = 4096;
                        } else if r.offset == 4096 && r.size == 4096 {
                            let mut marker = 0u8;
                            if os::read(pipes[0], (&raw mut marker).cast(), 1) != 1
                                || marker != b'I'
                                || os::kill(child, os::SIGKILL as i32) != 0
                            {
                                return Err(PROTO);
                            }
                            hit = true;
                            reply.error = -(a::EIO as i32); // Unblock the real fault after SIGKILL.
                        } else {
                            return Err(PROTO);
                        }
                    }
                    os::fuse_opcode_FUSE_FORGET | os::fuse_opcode_FUSE_BATCH_FORGET => continue,
                    os::fuse_opcode_FUSE_FLUSH | os::fuse_opcode_FUSE_RELEASE => {}
                    _ => reply.error = -(a::ENOSYS as i32),
                }
                reply.len += size as u32;
                let v = [
                    os::iovec {
                        iov_base: (&raw mut reply).cast(),
                        iov_len: size_of_val(&reply),
                    },
                    os::iovec {
                        iov_base: body.as_mut_ptr().cast(),
                        iov_len: size,
                    },
                ];
                let written = os::writev(fuse, v.as_ptr(), if size == 0 { 1 } else { 2 });
                if written != reply.len as isize
                    && !(hit && written < 0 && errno() == a::ENOENT as i32)
                {
                    return Err(if written < 0 {
                        -errno()
                    } else {
                        -(a::EIO as i32)
                    });
                }
            }
            Ok(())
        })();
        let mut e = outcome.err().unwrap_or(0);
        if fd >= 0 {
            os::close(fd);
        }
        if child > 0 && !hit {
            os::kill(child, os::SIGKILL as i32);
        }
        os::close(fuse); // Abort pending filesystem requests on every failure.
        if child > 0 {
            let mut got = 0;
            let mut status = 0;
            for _ in 0..200 {
                if got != 0 {
                    break;
                }
                got = os::waitpid(child, &mut status, os::WNOHANG as i32);
                if got == 0 {
                    sleep_us(1000);
                }
            }
            if (got != child || status & 0x7f != os::SIGKILL as i32) && e == 0 {
                e = PROTO;
            }
        }
        if mounted && os::umount(path.as_ptr().cast()) != 0 && e == 0 {
            e = -errno();
        }
        for p in pipes {
            if p >= 0 {
                os::close(p);
            }
        }
        if os::rmdir(path.as_ptr().cast()) != 0 && e == 0 {
            e = -errno();
        }
        if e == 0 && !hit {
            e = PROTO;
        }
        if e == 0 {
            os::printf(
                c"fetch_fault opcode=%u id=%llu page=4096 input=resident kill=SIGKILL PASS\n"
                    .as_ptr(),
                op,
                u64::from_le(target.id),
            );
        }
        e
    }
}
