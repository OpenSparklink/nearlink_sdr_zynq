// SPDX-License-Identifier: AGPL-3.0-only

use std::{env, path::PathBuf};

fn main() {
    let root = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap()).join("../..");
    let target = env::var("TARGET").unwrap();
    let mut args = vec![
        format!(
            "-I{}",
            root.join("dependencies/third-party/mbedtls-3.6.7/include")
                .display()
        ),
        format!("-I{}", root.join("software/common").display()),
        format!("-I{}", root.join("software/application").display()),
        format!("-I{}", root.join("software/compatibility").display()),
        format!("-I{}", root.join("software/controller/ll").display()),
        format!("-I{}", root.join("software/controller/phy").display()),
        format!("-I{}", root.join("platforms/e310/runtime").display()),
        format!("-I{}", root.join("software/host/tm").display()),
        format!("-I{}", root.join("software/host/ssap").display()),
        "-DMBEDTLS_CONFIG_FILE=\"sle_mbedtls_config.h\"".into(),
        format!("--target={target}"),
    ];
    if target == "armv7-unknown-linux-gnueabihf" {
        let host = env::var("HOST").unwrap();
        let arch = host.split('-').next().unwrap();
        let default = root.join(format!("dependencies/toolchains/arm-gnu-toolchain-14.2.rel1-{arch}-arm-none-linux-gnueabihf/arm-none-linux-gnueabihf/libc"));
        let sysroot = env::var_os("SLE_ARM_SYSROOT")
            .map(PathBuf::from)
            .unwrap_or(default);
        args.push(format!("--sysroot={}", sysroot.display()));
    }
    let zlib_arch = if target == "armv7-unknown-linux-gnueabihf" {
        "armv7"
    } else {
        "host"
    };
    args.push(format!(
        "-I{}",
        root.join(format!(
            "dependencies/toolchains/zlib-1.3.2/{zlib_arch}/include"
        ))
        .display()
    ));
    let output = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let builder = || {
        bindgen::Builder::default()
            .clang_args(&args)
            .use_core()
            .derive_debug(false)
            .generate_comments(false)
            .layout_tests(false)
            .parse_callbacks(Box::new(bindgen::CargoCallbacks::new()))
    };
    builder()
        .header_contents("mbedtls-bindings.h", "#include <mbedtls/aes.h>\n#include <mbedtls/ccm.h>\n#include <mbedtls/cmac.h>\n#include <mbedtls/ecdh.h>\n#include <mbedtls/platform_util.h>\n#include <mbedtls/constant_time.h>\n")
        .allowlist_function("mbedtls_(aes|ccm|cipher|mpi|ecp|ecdh|cmac|platform_zeroize|ct_memcmp).*" )
        .allowlist_var("MBEDTLS_(AES_ENCRYPT|CIPHER_ID_AES|CIPHER_AES_128_ECB|ECP_DP_SECP256R1|ECP_PF_UNCOMPRESSED)")
        .generate().expect("Mbed TLS bindings from fixed headers")
        .write_to_file(output.join("mbedtls.rs")).expect("write Mbed TLS bindings");
    builder()
        .header_contents("pairing-bindings.h", "#include <terminal_pair_t.h>\n")
        .allowlist_type("sle_pair_.*|terminal_pair_t.*")
        .allowlist_var("SLE_PAIR_.*|TERMINAL_.*")
        .derive_default(true)
        .derive_copy(false)
        .generate()
        .expect("pairing ABI from project headers")
        .write_to_file(output.join("pairing_abi.rs"))
        .expect("write pairing ABI");
    builder()
        .header_contents("terminal-runtime-bindings.h", "#define _GNU_SOURCE\n#include <terminal_runtime.h>\n#include <unistd.h>\n#include <fcntl.h>\n#include <sys/random.h>\n#include <errno.h>\n")
        .allowlist_type("terminal_runtime|pairing_tx_store|pairing_rx|sle_link_(t|tx_t|rx_t|rx_out_t)")
        .allowlist_function("__errno_location|open|close|read|getrandom|sle_link_(buffer_referenced|push|ready_for_rx|rx_header_allowed|rx_duplicate|on_rx)")
        .allowlist_var("EINTR|ENOSYS|O_RDONLY|O_CLOEXEC|PAIRING_.*|SLE_PTYPE_.*|SLE_RX_.*")
        .blocklist_type("sle_pair_.*|sle_crypto_rng_t|terminal_pair_t.*")
        .raw_line("use crate::pairing_abi::*;")
        .derive_default(true)
        .generate().expect("terminal runtime ABI from target libc")
        .write_to_file(output.join("terminal_runtime_abi.rs")).expect("write terminal runtime ABI");
    builder()
        .header_contents("engine-bindings.h", "#define _GNU_SOURCE\n#include <sle_ll_g.h>\n#include <sle_g_ssap.h>\n#include <sle_radio_core.h>\n#include <sle_ll_conn.h>\n#include <sle_app_core.h>\n#include <sle_cmtc.h>\n#include <sle_ssap.h>\n#include <sle_result.h>\n#include <sle_access_profile.h>\n#include <terminal_business.h>\n#include <terminal_runtime.h>\n#include <terminal_ssap_server.h>\n#include <stdlib.h>\n#include <stdio.h>\n#include <time.h>\n")
        .allowlist_type("sle_ll_g.*|sle_g_.*|sle_link_(metrics|procedures|configuration)|sle_reply_admission_result|radio_result|sle_radio_cap|sle_ssap_(opcode|find_type|item_type)_t")
        .allowlist_function("terminal_.*|sle_.*|radio_.*|calloc|free|clock_gettime|snprintf|strcmp")
        .allowlist_var("ACCESS_PROFILE_.*|RADIO_.*|SLE_.*|TERMINAL_.*|CLOCK_.*")
        .layout_tests(true)
        .derive_default(true)
        .generate().expect("engine ABI from project and target headers")
        .write_to_file(output.join("engine_abi.rs")).expect("write engine ABI");
    builder()
        .header_contents("runtime-bindings.h", "#define _GNU_SOURCE\n#include <sle_iio.h>\n#include <sle_pl_io_scan.h>\n#include <stdio.h>\n#include <string.h>\n#include <stdlib.h>\n#include <fcntl.h>\n#include <unistd.h>\n#include <errno.h>\n#include <poll.h>\n#include <sched.h>\n#include <sys/ioctl.h>\n#include <sys/stat.h>\n#include <sys/sysmacros.h>\n#include <dirent.h>\n#include <sys/mman.h>\n#include <sys/prctl.h>\n#include <sys/wait.h>\n#include <sys/resource.h>\n#include <sys/mount.h>\n#include <sys/uio.h>\n#include <linux/fuse.h>\nconst unsigned long SLE_FUSE_MOUNT_FLAGS = MS_NOSUID | MS_NODEV;\n#include <ctype.h>\n#include <signal.h>\n#include <time.h>\n")
        .allowlist_type("sle_.*|cpu_set_t|sched_param|pollfd|timespec|stat|fuse_(opcode|in_header|out_header|attr|init_out|entry_out|attr_out|open_out|read_in)|iovec")
        .blocklist_type("sle_(frame.*|decode.*|crc.*|connect_config.*|target.*|sync_target.*|phase.*|demod.*|stream.*|found_frame.*)")
        .blocklist_function("sle_demod_.*")
        .raw_line("pub use crate::engine_abi::*;")
        .allowlist_function("sle_.*|fopen|fgets|fgetc|fscanf|isspace|fclose|fputs|fwrite|fflush|setvbuf|fprintf|ferror|snprintf|sscanf|strchr|strcmp|atoi|atof|strtod|strtoll|strtoull|strerror|explicit_bzero|perror|open|close|read|write|pread|pwrite|fcntl|ioctl|mmap|munmap|mprotect|madvise|mkdtemp|mount|umount|rmdir|pipe2|writev|sysconf|fork|getppid|prctl|kill|waitpid|pause|_exit|munlockall|poll|ppoll|printf|stat|fstat|access|readlink|opendir|readdir|closedir|gnu_dev_(major|minor)|geteuid|mlockall|sched_.*|sigaction|sigemptyset|atexit|getpid|nanosleep|clock_gettime|getrusage|__errno_location")
        .allowlist_var("SLE_.*|CPU_SETSIZE|SCHED_.*|CLOCK_.*|RUSAGE_THREAD|EINTR|EAGAIN|EINVAL|EPROTO|ENOENT|EMSGSIZE|EOPNOTSUPP|EPERM|F_OK|S_IF(MT|CHR|DIR|REG)|F_GETFL|F_SETFL|O_.*|PROT_.*|MAP_.*|MCL_.*|POLL(IN|OUT|ERR|HUP|NVAL)|_IONBF|_IOFBF|W_OK|X_OK|ENOTEMPTY|ENOSPC|EIO|SIGINT|SIGTERM|SIGHUP|SIGPIPE|SIGKILL|PR_SET_PDEATHSIG|_SC_PAGESIZE|FUSE_.*|MADV_RANDOM|WNOHANG|stdout|stderr")
        .derive_default(true)
        .generate().expect("runtime ABI from project and target libc")
        .write_to_file(output.join("runtime_abi.rs")).expect("write runtime ABI");
    let mut pl =
        "#define _GNU_SOURCE\n#include <sle_radio_pl_io.h>\n#include <pl_node.h>\n".to_owned();
    for uapi in [
        include_str!("../../platforms/e310/linux/uapi/pl_io_uapi.h"),
        include_str!("../../platforms/e310/linux/uapi/sle_io_uapi.h"),
    ] {
        for line in uapi
            .lines()
            .filter_map(|line| line.strip_prefix("#define "))
        {
            if let Some((name, value)) = line.split_once(char::is_whitespace)
                && value.trim_start().starts_with("_IO")
            {
                pl.push_str(&format!("const unsigned long IOC_{name} = {name};\n"));
            }
        }
    }
    builder()
        .header_contents("pl-bindings.h", &pl)
        .allowlist_type(
            "sle_radio_pl_io.*|sle_pl_node_.*|sle_pl_io_.*|pl_io_.*|slio_.*|sle_io_backend|sle_io_event_class",
        )
        .allowlist_function("sle_radio_pl_io_(stop|read_snapshot|event_submit|event_poll)")
        .allowlist_var("IOC_.*|PL_IO_.*|SLIO_.*|SLE_PL_IO_.*|RADIO_.*|E[A-Z0-9]+")
        .layout_tests(true)
        .derive_default(true)
        .generate()
        .expect("PL radio and ioctl ABI")
        .write_to_file(output.join("pl_abi.rs"))
        .expect("write PL radio ABI");
    builder()
        .header_contents(
            "pl-terminal-bindings.h",
            "#define _GNU_SOURCE\n#include <pl_terminal_bridge.h>\n",
        )
        .allowlist_type("pl_t_.*")
        .allowlist_var("pl_t_.*|ST_.*|JT_.*|AT_.*|TX_TRACE_CAP|ADV_TRACE_CAP|ADV_MISS_LIMIT|PEER_FRESH_NS|PEER_WINDOW_US|RX_DRAIN_US|CAL_TTL|T_REQ_US|T_RSP_US|SLE_PAIR_V_COUNT_PLAIN")
        .allowlist_function("pl_t_.*")
        .derive_default(true)
        .generate()
        .expect("PL terminal owner ABI")
        .write_to_file(output.join("pl_terminal_abi.rs"))
        .expect("write PL terminal ABI");
    builder()
        .header_contents(
            "pl-storage-bindings.h",
            "#define _GNU_SOURCE\n#include <sle_pl_io_long.h>\n",
        )
        .allowlist_type("sle_pl_io_store|cookie_io_functions_t")
        .allowlist_var("Z_.*|ZLIB_VERSION")
        .allowlist_function("deflate.*|inflate.*|gz(open|write|close|offset)|fopencookie")
        .derive_default(true)
        .generate()
        .expect("PL evidence storage and fixed zlib ABI")
        .write_to_file(output.join("pl_storage_abi.rs"))
        .expect("write PL storage ABI");
    builder()
        .header_contents("pl-gateway-bindings.h", "#define _GNU_SOURCE\n#include <pl_gateway_bridge.h>\n")
        .allowlist_type("pl_g_.*|sle_(ll_g_calls|access_plan_t|g_ssap_cfg|param_req_t|param_update_t|access_profile_config|connect_config_t)")
        .allowlist_function("pl_g_.*|sle_(conn_sched_init|link_(init|set_reply_profile_backend|param_choose|hopmap_update)|g_ssap_init|access_(standard_profile|profile_build|request_build|encode_frame)|encode_connect_config)|radio_peer_init")
        .allowlist_var("pl_g_.*|SLE_.*|RADIO_.*|PROFILE_RESPONSE_DELAY_US|PL_WINDOW_US|ANCHOR_FOLLOW_RX_TRACE_MAX")
        .derive_default(true)
        .generate().expect("PL gateway owner ABI")
        .write_to_file(output.join("pl_gateway_abi.rs")).expect("write PL gateway ABI");
    println!("cargo:rerun-if-env-changed=SLE_ARM_SYSROOT");
}
