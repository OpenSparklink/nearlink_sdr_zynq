// SPDX-License-Identifier: AGPL-3.0-only

//! Compatibility for terminal_ssap_server.h and terminal_business.h.
//! Caller owns each state exclusively; buffers may overlap each other, but
//! must not overlap state. Convert input and output in separate scopes.
use core::{
    mem::{align_of, size_of},
    ptr, slice,
};
use sle_application::terminal::{Input, MAX as LINE_MAX};
use sle_controller::sdu_queue::{Entry, Queue};
use sle_crypto::pl_terminal_abi::{terminal_sdu_entry, terminal_sdu_queue};
use sle_host::terminal::{Error, SDU_MAX, Server};

const _: () = {
    assert!(size_of::<Entry>() == size_of::<terminal_sdu_entry>());
    assert!(align_of::<Entry>() == align_of::<terminal_sdu_entry>());
    assert!(size_of::<Queue>() == size_of::<terminal_sdu_queue>());
    assert!(align_of::<Queue>() == align_of::<terminal_sdu_queue>());
};

unsafe fn wipe<T>(object: *mut T) {
    if !object.is_null() {
        for i in 0..size_of::<T>() {
            unsafe {
                object.cast::<u8>().add(i).write_volatile(0);
            }
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_ssap_server_clear(server: *mut Server) {
    unsafe {
        wipe(server);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_ssap_server_init(server: *mut Server, mtu: u16) -> i32 {
    if server.is_null() {
        return Error::Argument as i32;
    }
    unsafe {
        wipe(server);
    }
    match Server::new(mtu) {
        Ok(value) => {
            unsafe {
                server.write(value);
            }
            0
        }
        Err(error) => error as i32,
    }
}

unsafe fn transaction(
    server: *mut Server,
    encrypted: i32,
    input: (*const u8, usize),
    out: *mut u8,
    cap: usize,
    out_len: *mut usize,
    notify: bool,
) -> i32 {
    let (input, n) = input;
    if !out_len.is_null() {
        unsafe {
            out_len.write(0);
        }
    }
    if server.is_null()
        || (input.is_null() && (!notify || n != 0))
        || out.is_null()
        || out_len.is_null()
    {
        return Error::Argument as i32;
    }
    if n > SDU_MAX {
        return if notify {
            Error::Unsupported
        } else {
            Error::Format
        } as i32;
    }
    let mut reply = [0; SDU_MAX];
    let result = {
        let input = if n == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(input, n) }
        };
        let server = unsafe { &mut *server };
        let output = &mut reply[..cap.min(SDU_MAX)];
        if notify {
            server.notify(encrypted != 0, input, output)
        } else {
            server.receive(encrypted != 0, input, output)
        }
    };
    match result {
        Ok(n) => {
            unsafe {
                ptr::copy_nonoverlapping(reply.as_ptr(), out, n);
                out_len.write(n);
            }
            0
        }
        Err(error) => error as i32,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_ssap_server_rx(
    server: *mut Server,
    encrypted: i32,
    input: *const u8,
    n: usize,
    out: *mut u8,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    unsafe { transaction(server, encrypted, (input, n), out, cap, out_len, false) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_ssap_server_notify(
    server: *mut Server,
    encrypted: i32,
    input: *const u8,
    n: usize,
    out: *mut u8,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    unsafe { transaction(server, encrypted, (input, n), out, cap, out_len, true) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_sdu_queue_push(
    queue: *mut Queue,
    data: *const u8,
    n: usize,
) -> i32 {
    if queue.is_null() || data.is_null() || n == 0 || n > SDU_MAX {
        return -1;
    }
    if unsafe { (*queue).push(slice::from_raw_parts(data, n)) } {
        0
    } else {
        -1
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_sdu_queue_offer(
    queue: *mut Queue,
    max_data: usize,
    out: *mut u8,
    cap: usize,
) -> usize {
    if queue.is_null() || out.is_null() || cap > isize::MAX as usize {
        return 0;
    }
    unsafe { (*queue).offer(max_data, slice::from_raw_parts_mut(out, cap)) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_sdu_queue_accept(queue: *mut Queue) -> i32 {
    if unsafe { (*queue).accept() } { 0 } else { -1 }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_sdu_queue_count(queue: *const Queue) -> usize {
    unsafe { (*queue).len() }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn terminal_input_feed(
    input: *mut Input,
    byte: u8,
    out: *mut u8,
    len: *mut usize,
) -> i32 {
    let (event, n) = unsafe { (*input).feed(byte, &mut *out.cast::<[u8; LINE_MAX]>()) };
    unsafe {
        len.write(n);
    }
    event as i32
}
