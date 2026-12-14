# SPDX-License-Identifier: AGPL-3.0-only
# Generated vector headers are prerequisites even on a clean parallel build.
VECTOR_INPUTS := $(VERIFY)/inputs/vectors
TEST_VEC_DEPS := $(VERIFY)/vectors/gen_test_vectors.py $(VERIFY)/tools/sle_frame_reference.py \
	$(VECTOR_INPUTS)/sle_sync.py $(VECTOR_INPUTS)/scan-tail.json $(VECTOR_INPUTS)/sle_conn_decode_e56436.json
ACCESS_VEC_DEPS := $(VERIFY)/vectors/gen_access_vectors.py $(VECTOR_INPUTS)/access-frames.json \
	$(VECTOR_INPUTS)/connection-frames.json $(VECTOR_INPUTS)/timing.json
GEN_HDR := $(GEN)/test_vectors.h $(GEN)/test_access_vectors.h
$(GEN)/test_vectors.h: $(TEST_VEC_DEPS)
$(GEN)/test_access_vectors.h: $(ACCESS_VEC_DEPS)
$(GEN_HDR):
	@mkdir -p $(@D)
	$(PYTHON) -B $<

# Snapshot architecture-wide options before any program adds private flags.
# A different first target must never invalidate an otherwise identical build.
ARM_LINK_FLAGS := $(ARM_DIVIDE) -Wl,--gc-sections $(LDLIBS)
.PHONY: FORCE
$(ARM_DEP): FORCE
	@mkdir -p $(@D)
	@printf '%s\n' '$(ARM_CC)' '$(ARM_AR)' '$(ARM_BASE_CFLAGS)' '$(ARM_CPU_FLAGS)' \
		'$(INC_ALL)' '$(MBEDTLS_CFLAGS)' '$(PL_IO_ZLIB_ROOT)' '$(ARM_LINK_FLAGS)' > $@.tmp
	@cmp -s $@.tmp $@ || mv $@.tmp $@
	@rm -f $@.tmp

# One radio ABI object per architecture for G, T and the probe.
RADIO_USERS := $(NODES) sle_io_probe
$(addprefix $(HOST)/,$(RADIO_USERS)): $(HOST)/sle_radio_pl_abi.o
$(addprefix $(ARM)/,$(RADIO_USERS)): $(ARM)/sle_radio_pl_abi.o
$(call both,sle_radio_pl_abi.o): $(PLAT)/sle_radio_pl_abi.c
	@mkdir -p $(@D)
	$(BUILD_CC) $(BUILD_FLAGS) $(INC_ALL) -Werror -ffunction-sections $(DEPFLAGS) -c $< -o $@

# Each executable has one C entry point. Track transitive headers with depfiles.
$(call both,test_headers): $(VERIFY)/test_headers.c $(LAYER_HDR)
$(call both,test_sle_phy): $(VERIFY)/phy/test_sle_phy.c $(GEN)/test_vectors.h
$(call both,test_sle_access test_sle_link): $(GEN)/test_access_vectors.h
$(call both,test_sle_access): $(VERIFY)/ll/test_sle_access.c
$(call both,test_sle_link): $(VERIFY)/ll/test_sle_link.c
$(call both,test_sle_sdu): $(VERIFY)/ll/test_sle_sdu.c
$(call both,test_sle_ssap): $(VERIFY)/host/test_sle_ssap.c
$(call both,test_sle_crypto): $(VERIFY)/common/test_sle_crypto.c
$(call both,test_sle_pair): $(VERIFY)/staging/test_sle_pair.c
$(call both,test_terminal_protocol): $(VERIFY)/staging/test_terminal_protocol.c
$(call both,test_link_api): $(VERIFY)/ll/test_link_api.c
$(call both,test_ll_upper_ops): $(VERIFY)/ll/test_ll_upper_ops.c
$(call both,sle_pl_io_gnode): $(ST)/sle_pl_io_gnode.c
$(call both,sle_pl_io_tnode): $(ST)/sle_pl_io_tnode.c
$(call both,sle_io_probe): $(PLAT)/sle_io_probe.c
$(call both,test_pl_io_rx): $(VERIFY)/phy/test_pl_io_rx.c
$(HOST)/sle_link_trace: $(VERIFY)/tools/sle_link_trace.c
$(HOST)/sle_link_trace: private EXTRA_FLAGS := -DSLE_TRACE_READER

PROBES := $(STANDARD_PROBES) $(CONFORMANCE_TESTS)
$(addprefix $(HOST)/,$(PROBES)): $(HOST)/%: $(VERIFY)/%.c
$(addprefix $(ARM)/,$(PROBES)): $(ARM)/%: $(VERIFY)/%.c
$(call both,$(PROBES)): private EXTRA_FLAGS += -Werror -DNDEBUG
$(call both,test_headers $(RUST_CRYPTO_PROGRAMS)): private EXTRA_FLAGS += $(MBEDTLS_CFLAGS)
$(call both,test_headers test_terminal_protocol conformance/test_terminal_rx_gate): private EXTRA_FLAGS += -pthread
$(call both,test_headers test_link_api sle_io_probe): private EXTRA_FLAGS += -Werror
$(call both,test_ll_upper_ops): private EXTRA_FLAGS += -Werror -ffunction-sections -fdata-sections

ZLIB_PROGRAMS := $(NODES) test_pl_io_rx
ZLIB_HOST_BIN := $(addprefix $(HOST)/,$(ZLIB_PROGRAMS))
ZLIB_ARM_BIN := $(addprefix $(ARM)/,$(ZLIB_PROGRAMS))
$(ZLIB_HOST_BIN): $(PL_IO_ZLIB_HOST_DEP) | pl_io-zlib-verify
$(ZLIB_ARM_BIN): $(PL_IO_ZLIB_ARM_DEP) | pl_io-zlib-verify
$(ZLIB_HOST_BIN): private EXTRA_FLAGS += -I$(PL_IO_ZLIB_ROOT)/host/include -Werror -pthread
$(ZLIB_ARM_BIN): private EXTRA_FLAGS += -I$(PL_IO_ZLIB_ROOT)/armv7/include -pthread
$(ZLIB_HOST_BIN): private ZLIB_LINK := $(PL_IO_ZLIB_HOST)
$(ZLIB_ARM_BIN): private ZLIB_LINK := $(PL_IO_ZLIB_ARM)
$(call both,test_pl_io_rx): private EXTRA_FLAGS += -Wl,--wrap=open,--wrap=close,--wrap=read,--wrap=write \
	-Wl,--wrap=sched_setaffinity,--wrap=sched_getaffinity,--wrap=sched_setscheduler,--wrap=sched_getscheduler,--wrap=sched_getparam

# Optional synthetic demodulation suite. Only ARMv7 has the NEON implementation.
DEMOD_BIN := $(call both,test_sle_demod) $(ARM)/test_sle_demod_neon
$(DEMOD_BIN): $(VERIFY)/phy/test_sle_demod.c
# Resolve the C harness's sqrt from libm before Rust compiler-builtins.
$(ARM)/test_sle_demod $(ARM)/test_sle_demod_neon: private DEMOD_MATH := -lm
$(ARM)/test_sle_demod_neon: private EXTRA_FLAGS := -DSLE_DEMOD_NEON_FIR=1

HOST_TARGETS := $(HOST_BIN) $(HOST)/test_sle_demod $(HOST)/sle_radio_pl_abi.o
ARM_TARGETS := $(ARM_BIN) $(ARM)/test_sle_demod $(ARM)/test_sle_demod_neon $(ARM)/sle_radio_pl_abi.o
$(HOST_TARGETS): private BUILD_CC := $(CC)
$(HOST_TARGETS): private BUILD_FLAGS := $(CFLAGS)
$(ARM_TARGETS): private BUILD_CC := $(ARM_CC)
$(ARM_TARGETS): private BUILD_FLAGS := $(ARM_BASE_CFLAGS)
$(ARM_TARGETS): $(ARM_DEP)

$(HOST_BIN) $(ARM_BIN) $(DEMOD_BIN):
	@mkdir -p $(@D)
	$(BUILD_CC) $(BUILD_FLAGS) $(INC_ALL) $(EXTRA_FLAGS) $(DEPFLAGS) -o $@ \
		$(filter %.c %.o,$^) $(DEMOD_MATH) $(RUST_LINK) $(CRYPTO_LINK) $(ZLIB_LINK) $(LDLIBS)

-include $(wildcard $(addsuffix .d,$(HOST_TARGETS) $(ARM_TARGETS)))
