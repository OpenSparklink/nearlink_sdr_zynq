# SPDX-License-Identifier: AGPL-3.0-only
# Cross-check generated inputs, link traces and the host CLI without hardware.
LINK_SCEN ?= $(VERIFY)/inputs/link-scenarios
.PHONY: gen-identity pair-xcheck link-xcheck connect-vectors validate-pl-io test-demod-offline
gen-identity: $(GEN_HDR)
	@set -e; for h in $(notdir $(GEN_HDR)); do \
		cmp $(GEN)/$$h $(VERIFY)/gen/$$h; echo "gen-identity: $$h matches baseline"; \
	done

pair-xcheck: $(VERIFY)/staging/gen_pair_vectors.py $(VERIFY)/staging/test_sle_pair.c
	$(PYTHON) -B $< --check

link-xcheck: $(HOST)/sle_link_trace
	$(PYTHON) -B $(VERIFY)/tools/cross_check_link.py --scenarios $(LINK_SCEN) --trace $<

connect-vectors: $(RUST_HOST_LIB)
	$(PYTHON) -B $(VERIFY)/phy/test_connect_vectors.py

validate-pl-io: $(addprefix $(HOST)/,$(NODES))
	./$(HOST)/sle_pl_io_gnode --validate-only 1
	./$(HOST)/sle_pl_io_tnode --validate-only 1

test-demod-offline: $(DEMOD_BIN)
	./$(HOST)/test_sle_demod
	$(QEMU_ARM) ./$(ARM)/test_sle_demod
	$(QEMU_ARM) ./$(ARM)/test_sle_demod_neon

.PHONY: test-pl_io-rx test-pl_io-rx-arm
test-pl_io-rx: $(HOST)/test_pl_io_rx
test-pl_io-rx-arm: $(ARM)/test_pl_io_rx
test-pl_io-rx-arm: private RUNNER := $(QEMU_ARM)
test-pl_io-rx test-pl_io-rx-arm:
	@set -e; out=$$(mktemp -d "$(dir $<)pl_io-rx-XXXXXX"); \
		trap 'rm -rf "$$out"' EXIT; $(RUNNER) ./$< "$$out"

# Check each header independently. Both layer checks consume the same objects
# built with only the include paths allowed for the corresponding layer.
HOST_INC := -Isoftware/host/tm -Isoftware/host/ssap -Isoftware/common
layer.software/common/ := $(MBEDTLS_CFLAGS)
layer.$(PHY)/ := -I$(PHY) -Isoftware/common
layer.$(LL)/ := -I$(LL) -I$(PHY) -I$(PLAT) -Isoftware/common
layer.$(PLAT)/ := -I$(PLAT) -I$(PHY) -Isoftware/common -I$(PL_IO_ZLIB_ROOT)/host/include
layer.software/controller/ := -Isoftware/controller $(layer.$(LL)/)
layer.software/host/tm/ := $(HOST_INC)
layer.software/host/ssap/ := $(HOST_INC)
layer.software/host/sm/ := $(HOST_INC)
layer.software/application/ := -Isoftware/application $(HOST_INC)
layer_inc = $(or $(layer.$(dir $(1))),$(error no layer for $(1)))
LAYER_CFLAGS := -pthread -std=c11 -Wall -Wextra -Werror -O2
LAYER_ENDIAN := $(PLAT)/sle_io_backend.h $(PLAT)/sle_radio_pl_io.h
LAYER_OBJ := $(patsubst %.c,$(HOST)/layers/%.o,$(LAYER_SRC))
$(HOST)/layers/%.o: %.c $(STACK_MK)/checks.mk
	@mkdir -p $(@D)
	$(CC) $(LAYER_CFLAGS) $(call layer_inc,$<) $(DEPFLAGS) -c $< -o $@
-include $(wildcard $(addsuffix .d,$(LAYER_OBJ)))

.PHONY: check-layers check-vendor-off
check-layers: $(LAYER_OBJ)
	$(PYTHON) -B $(VERIFY)/tools/check_layers.py --json $(HOST)/check-layers.json
	@set -e; $(foreach f,$(LAYER_HDR),$(CC) $(LAYER_CFLAGS) -Wno-unused-const-variable \
		-Wno-unused-function $(if $(filter $(f),$(LAYER_ENDIAN)),-D_DEFAULT_SOURCE) \
		-fsyntax-only -x c $(call layer_inc,$(f)) $(f);) \
		echo "check-layers: $(words $(LAYER_HDR)) headers and $(words $(LAYER_OBJ)) objects"

check-vendor-off: $(LAYER_OBJ) $(HOST)/test_headers
	@nm $^ > $(HOST)/layer-symbols.txt
	@if grep -q '_vx_' $(HOST)/layer-symbols.txt; then \
		echo "check-vendor-off: _vx_ symbol present"; exit 1; fi
	@echo "check-vendor-off: $(words $(LAYER_OBJ)) objects + test_headers, no _vx_ symbol"

# Standard probes report their expected failures through the manifest gate.
CONFORMANCE_DIR := $(VERIFY)/conformance
.PHONY: conformance-probes check-conformance-tools check-conformance check-conformance-arm
conformance-probes: $(addprefix $(HOST)/,$(STANDARD_PROBES))
check-conformance-tools:
	$(PYTHON) -B $(CONFORMANCE_DIR)/test_conformance_gate.py

check-conformance: conformance-probes check-conformance-tools
check-conformance: private PROBE_DIR := $(HOST)/conformance
check-conformance-arm: $(addprefix $(ARM)/,$(STANDARD_PROBES))
check-conformance-arm: private PROBE_DIR := $(ARM)/conformance
check-conformance-arm: private RUNNER := $(QEMU_ARM)
check-conformance check-conformance-arm:
	$(PYTHON) -B $(VERIFY)/tools/conformance_gate.py --manifest $(CONFORMANCE_DIR)/known-failures.json \
		$(if $(RUNNER),--runner $(RUNNER)) --binary ssap=$(PROBE_DIR)/test_ssap_standard \
		--binary link=$(PROBE_DIR)/test_link_standard $(if $(CONFORMANCE_OUTPUT),--output $(CONFORMANCE_OUTPUT))

# Run each probe at most once even when several suites request it.
POLICY_CHECKS := check-reply-model check-reply-admission check-link_procedures-access check-terminal-rx-gate
.PHONY: test-conformance-host test-conformance-arm
test-conformance-host: check-conformance $(addsuffix -host,$(POLICY_CHECKS))
test-conformance-arm: check-conformance-arm $(addsuffix -arm,$(POLICY_CHECKS))

define arch_check
.PHONY: $(1) $(1)-host $(1)-arm
$(1): $(1)-host $(1)-arm
$(1)-host: $(HOST)/$(2)
	./$$<
$(1)-arm: $(ARM)/$(2)
	$(QEMU_ARM) ./$$<
endef
$(eval $(call arch_check,check-reply-model,conformance/test_reply_gate))
$(eval $(call arch_check,check-reply-admission,conformance/test_reply_admission))
$(eval $(call arch_check,check-link_procedures-access,conformance/test_access_received))
$(eval $(call arch_check,check-terminal-rx-gate,conformance/test_terminal_rx_gate))
$(eval $(call arch_check,check-link-api,test_link_api))
$(eval $(call arch_check,check-gnode_engine-ll-ops,test_ll_upper_ops))

.PHONY: check-link-api-boundary check-gnode_engine-boundary
check-link-api: check-link-api-boundary
check-link-api-boundary: | pl_io-zlib-verify
	$(PYTHON) -B $(VERIFY)/test_link_api_boundary.py
	$(PYTHON) -B $(VERIFY)/tools/check_link_api_boundary.py --cc '$(CC)' --mbedtls $(MBEDTLS_DIR) \
		--zlib-include "$(PL_IO_ZLIB_ROOT)/host/include"
	$(PYTHON) -B $(VERIFY)/tools/check_link_api_boundary.py --cc '$(ARM_CC)' --mbedtls $(MBEDTLS_DIR) \
		--zlib-include "$(PL_IO_ZLIB_ROOT)/armv7/include"

check-gnode_engine-ll-ops: check-gnode_engine-boundary
check-gnode_engine-boundary:
	$(PYTHON) -B $(VERIFY)/test_g_engine_boundary.py
	$(PYTHON) -B $(VERIFY)/tools/check_g_engine_boundary.py

.PHONY: check-all
check-all: check test-arm check-link-api check-gnode_engine-ll-ops rust-test
	$(PYTHON) -B verification/fpga/pl_io/control/run.py
