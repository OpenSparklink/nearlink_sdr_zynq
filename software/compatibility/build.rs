// SPDX-License-Identifier: AGPL-3.0-only

//! Host tests exercise the real C entry ABI and the same crypto and compression as the tools.
use std::{env, path::PathBuf, process::Command};

fn main() {
    if env::var("HOST").unwrap() != env::var("TARGET").unwrap() {
        return;
    }
    let root = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap()).join("../..");
    let makefile = "build-support/software/sle-stack/Makefile";
    let library = "build/software/sle-stack/host/libsle_mbedcrypto.a";
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed={}", root.join(makefile).display());
    println!(
        "cargo:rerun-if-changed={}",
        root.join("software/common/sle_mbedtls_config.h").display()
    );
    assert!(
        Command::new("make")
            .current_dir(&root)
            .args(["-f", makefile, "rust-test-abi"])
            .status()
            .unwrap()
            .success()
    );
    for path in [
        "build-support/software/sle-stack/mk/rust.mk",
        "software/compatibility",
        "platforms/e310/runtime",
        "platforms/e310/linux/uapi",
        "software/controller/ll",
    ] {
        println!("cargo:rerun-if-changed={}", root.join(path).display());
    }
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    for obj in ["tnode.o", "gnode.o", "radio.o"] {
        println!("cargo:rustc-link-arg={}", out.join(obj).display());
    }
    println!("cargo:rustc-link-arg={}", root.join(library).display());
    println!(
        "cargo:rustc-link-arg={}",
        root.join("dependencies/toolchains/zlib-1.3.2/host/lib/libz.a")
            .display()
    );
}
