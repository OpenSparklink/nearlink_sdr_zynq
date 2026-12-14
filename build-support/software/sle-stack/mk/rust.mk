# SPDX-License-Identifier: AGPL-3.0-only
# Build each FFI archive once, using only locked, locally available crates.
CARGO ?= cargo
export CARGO_TARGET_DIR := $(SLE_REPO_ROOT)/build/rust
RUST_HOST := $(SLE_HOST_ARCH)-unknown-linux-gnu
RUST_ARM := armv7-unknown-linux-gnueabihf
RUST_HOST_LIB := build/rust/$(RUST_HOST)/release/libsle_codec_ffi.a
RUST_ARM_LIB := build/rust/$(RUST_ARM)/release/libsle_codec_ffi.a
RUST_INPUTS := Cargo.toml Cargo.lock rust-toolchain.toml \
	$(wildcard $(PLAT)/*.h $(PLAT)/*.rs platforms/e310/linux/uapi/*.h) \
	$(shell find software -name '*.rs' -o -name '*.h' -o -name Cargo.toml)

# Cargo's host build script calls rust-test-abi. Finish its shared outputs
# before starting Cargo, including during a parallel host + workspace build.
HOST_ABI_DEPS := $(MBEDTLS_HOST_LIB) $(HOST)/sle_radio_pl_abi.o
$(RUST_HOST_LIB): $(RUST_INPUTS) | $(HOST_ABI_DEPS) pl_io-zlib-verify
	$(CARGO) build --locked --offline --release -p sle-codec-ffi --target $(RUST_HOST)
$(RUST_ARM_LIB): $(RUST_INPUTS) | pl_io-zlib-verify
	CARGO_TARGET_ARMV7_UNKNOWN_LINUX_GNUEABIHF_LINKER=$(ARM_CC) \
		$(CARGO) build --locked --offline --release -p sle-codec-ffi --target $(RUST_ARM)

RUST_COMMON_PROGRAMS := $(filter-out test_headers,$(COMMON_PROGRAMS)) test_sle_demod
RUST_HOST_PROGRAMS := $(RUST_COMMON_PROGRAMS) sle_link_trace
RUST_ARM_PROGRAMS := $(RUST_COMMON_PROGRAMS) test_sle_demod_neon
RUST_CRYPTO_PROGRAMS := test_sle_crypto test_sle_pair test_terminal_protocol $(NODES) \
	conformance/test_terminal_rx_gate

# Select GNU divide objects before LLVM compiler-builtins on ARM. Link crypto
# once, after its Rust callers. Private flags never leak to shared prerequisites.
ARM_DIVIDE := -Wl,--undefined=__aeabi_uidivmod,--undefined=__aeabi_ldivmod,--undefined=__aeabi_uldivmod -lgcc
$(addprefix $(HOST)/,$(RUST_HOST_PROGRAMS)): $(RUST_HOST_LIB)
$(addprefix $(ARM)/,$(RUST_ARM_PROGRAMS)): $(RUST_ARM_LIB)
$(addprefix $(HOST)/,$(RUST_HOST_PROGRAMS)): private RUST_LINK := $(RUST_HOST_LIB) -Wl,--gc-sections
$(addprefix $(ARM)/,$(RUST_ARM_PROGRAMS)): private RUST_LINK := $(ARM_DIVIDE) $(RUST_ARM_LIB) -Wl,--gc-sections
$(addprefix $(HOST)/,$(RUST_CRYPTO_PROGRAMS)): $(MBEDTLS_HOST_LIB)
$(addprefix $(ARM)/,$(RUST_CRYPTO_PROGRAMS)): $(MBEDTLS_ARM_LIB)
$(addprefix $(HOST)/,$(RUST_CRYPTO_PROGRAMS)): private CRYPTO_LINK := $(MBEDTLS_HOST_LIB)
$(addprefix $(ARM)/,$(RUST_CRYPTO_PROGRAMS)): private CRYPTO_LINK := $(MBEDTLS_ARM_LIB)

# Cargo supplies OUT_DIR. A standalone make invocation uses a private directory.
OUT_DIR ?= $(HOST)/rust-test-abi
ABI_FLAGS := $(CFLAGS) $(INC_ALL) -I$(PL_IO_ZLIB_ROOT)/host/include -ffunction-sections
.PHONY: rust-test-abi rust-test rust-arm rust-check
rust-test-abi: $(HOST_ABI_DEPS) $(PL_IO_ZLIB_HOST_DEP) | pl_io-zlib-verify
	@mkdir -p "$(OUT_DIR)"
	$(CC) $(ABI_FLAGS) -Dmain=sle_test_t_entry -c $(ST)/sle_pl_io_tnode.c -o "$(OUT_DIR)/tnode.o"
	$(CC) $(ABI_FLAGS) -Dmain=sle_test_g_entry -c $(ST)/sle_pl_io_gnode.c -o "$(OUT_DIR)/gnode.o"
	cp $(HOST)/sle_radio_pl_abi.o "$(OUT_DIR)/radio.o"

rust-test rust-check: | $(HOST_ABI_DEPS) pl_io-zlib-verify
rust-test:
	$(CARGO) test --locked --offline --workspace
rust-arm: $(RUST_ARM_LIB)
rust-check:
	$(CARGO) fmt --all -- --check
	$(CARGO) clippy --locked --offline --workspace --all-targets -- -D warnings
