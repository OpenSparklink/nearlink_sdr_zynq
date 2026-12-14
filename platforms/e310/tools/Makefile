# SPDX-License-Identifier: AGPL-3.0-only
include ../../../build-support/environment/toolchains.mk

OUT ?= $(SLE_REPO_ROOT)/build/e310-tools
PROGRAMS := configure_tx profile observe stop_default_services
HOST_TOOLS := $(addprefix $(OUT)/host/,$(PROGRAMS))
ARM_TOOLS := $(addprefix $(OUT)/armv7/,$(PROGRAMS))
CFLAGS ?= -O2 -std=c11
WARNINGS := -Wall -Wextra -Werror
ARM_FLAGS := -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard -static

.PHONY: host arm
host: $(HOST_TOOLS)
arm: $(ARM_TOOLS)

$(HOST_TOOLS): $(OUT)/host/%: %.c Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) $< $(LDFLAGS) $(LDLIBS) -o $@

$(ARM_TOOLS): $(OUT)/armv7/%: %.c Makefile
	@mkdir -p $(@D)
	$(ARM_CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) $(ARM_FLAGS) $< $(LDFLAGS) $(LDLIBS) -o $@

$(OUT)/host/observe $(OUT)/armv7/observe: probe_device.h ../linux/uapi/pl_io_uapi.h
