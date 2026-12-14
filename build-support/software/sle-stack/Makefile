# SPDX-License-Identifier: AGPL-3.0-only
# Dispatch once when invoked from outside the repository root.
SLE_BUILD_MAKEFILE := $(abspath $(lastword $(MAKEFILE_LIST)))
SLE_REPO_ROOT := $(abspath $(dir $(SLE_BUILD_MAKEFILE))/../../..)
.DEFAULT_GOAL := all
ifneq ($(CURDIR),$(SLE_REPO_ROOT))
.PHONY: __dispatch all $(MAKECMDGOALS)
all $(filter-out all,$(MAKECMDGOALS)): __dispatch
	@:
__dispatch:
	+$(MAKE) --no-print-directory -C "$(SLE_REPO_ROOT)" -f "$(SLE_BUILD_MAKEFILE)" $(or $(MAKECMDGOALS),all)
else

include build-support/environment/toolchains.mk
STACK_MK := build-support/software/sle-stack/mk
include $(STACK_MK)/common.mk
include $(STACK_MK)/rust.mk
include $(STACK_MK)/build.mk
include $(STACK_MK)/checks.mk

.PHONY: all arm test test-arm check check-source-names clean
all: $(HOST_BIN) validate-pl-io
arm: $(ARM_BIN)

test: $(HOST_BIN) validate-pl-io gen-identity pair-xcheck link-xcheck connect-vectors \
	test-conformance-host test-pl_io-rx
	@set -e; for t in $(CORE_TESTS); do ./$(HOST)/$$t; done

test-arm: arm test-conformance-arm test-pl_io-rx-arm
	@set -e; for t in $(CORE_TESTS); do $(QEMU_ARM) ./$(ARM)/$$t; done

check-source-names:
	$(PYTHON) -B verification/source/check_names.py

check: test check-source-names check-layers check-vendor-off

clean:
	rm -rf $(HOST) $(ARM) $(GEN) build/rust
endif
