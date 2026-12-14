# SPDX-License-Identifier: AGPL-3.0-only
# Paths and program sets shared by both architectures.
OUT := build/software/sle-stack
HOST := $(OUT)/host
ARM := $(OUT)/armv7
ARM_DEP := $(ARM)/.arm-build-flags
GEN := $(OUT)/generated
VERIFY := verification/software/sle-stack
PHY := software/controller/phy
LL := software/controller/ll
PLAT := platforms/e310/runtime
ST := software/compatibility
both = $(addprefix $(HOST)/,$(1)) $(addprefix $(ARM)/,$(1))

CFLAGS ?= -std=c11 -Wall -Wextra -O2
LDLIBS ?= -lm
ARM_CPU_FLAGS := -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard
ARM_CFLAGS ?= -std=c11 -Wall -Wextra -Werror -O2 $(ARM_CPU_FLAGS) -static
ARM_BASE_CFLAGS := $(filter-out -DSLE_DEMOD_NEON_FIR=%,$(ARM_CFLAGS))
ARM_AR ?= $(subst -gcc,-ar,$(ARM_CC))
QEMU_ARM ?= /usr/bin/qemu-arm-static
DEPFLAGS = -MMD -MP -MF $@.d -MT $@

LAYER_DIRS := software/common software/controller $(PLAT) software/host software/application
LAYER_HDR := $(sort $(shell find $(LAYER_DIRS) -name '*.h'))
LAYER_SRC := $(sort $(shell find $(LAYER_DIRS) -name '*.c'))
INC_DIRS := software/common software/controller $(PHY) $(LL) $(PLAT) software/host/tm \
	software/host/ssap software/application $(ST) $(GEN)
SRC_DIRS := $(INC_DIRS) $(addprefix $(VERIFY)/,phy ll common host staging tools conformance)
INC_ALL := $(foreach d,$(SRC_DIRS),-fmacro-prefix-map=$(d)/=) $(addprefix -I,$(INC_DIRS))

CORE_TESTS := test_headers test_sle_phy test_sle_access test_sle_link test_sle_ssap \
	test_sle_sdu test_sle_crypto test_sle_pair test_terminal_protocol
STANDARD_PROBES := conformance/test_ssap_standard conformance/test_link_standard
CONFORMANCE_TESTS := conformance/test_reply_gate conformance/test_reply_admission \
	conformance/test_access_received conformance/test_terminal_rx_gate
NODES := sle_pl_io_gnode sle_pl_io_tnode
COMMON_PROGRAMS := $(CORE_TESTS) $(STANDARD_PROBES) $(CONFORMANCE_TESTS) \
	test_link_api test_ll_upper_ops test_pl_io_rx sle_io_probe $(NODES)
HOST_BIN := $(addprefix $(HOST)/,$(COMMON_PROGRAMS) sle_link_trace)
ARM_BIN := $(addprefix $(ARM)/,$(COMMON_PROGRAMS))

# Mbed TLS 3.6.7 with the project crypto configuration.
MBEDTLS_DIR ?= dependencies/third-party/mbedtls-3.6.7
MBEDTLS_SRC := aes.c cipher.c cipher_wrap.c cmac.c ccm.c bignum.c bignum_core.c \
	constant_time.c ecp.c ecp_curves.c ecdh.c platform_util.c
MBEDTLS_CFLAGS := -Isoftware/common -I$(MBEDTLS_DIR)/include -I$(MBEDTLS_DIR)/library \
	-DMBEDTLS_CONFIG_FILE='"sle_mbedtls_config.h"'
MBEDTLS_HOST_OBJ := $(addprefix $(HOST)/mbedtls/,$(MBEDTLS_SRC:.c=.o))
MBEDTLS_ARM_OBJ := $(addprefix $(ARM)/mbedtls/,$(MBEDTLS_SRC:.c=.o))
MBEDTLS_HOST_LIB := $(HOST)/libsle_mbedcrypto.a
MBEDTLS_ARM_LIB := $(ARM)/libsle_mbedcrypto.a

$(HOST)/mbedtls/%.o: $(MBEDTLS_DIR)/library/%.c software/common/sle_mbedtls_config.h
	@mkdir -p $(@D)
	$(CC) -std=c11 -O2 $(MBEDTLS_CFLAGS) $(DEPFLAGS) -c $< -o $@
$(ARM)/mbedtls/%.o: $(MBEDTLS_DIR)/library/%.c software/common/sle_mbedtls_config.h $(ARM_DEP)
	@mkdir -p $(@D)
	$(ARM_CC) -std=c11 -O2 $(ARM_CPU_FLAGS) $(MBEDTLS_CFLAGS) $(DEPFLAGS) -c $< -o $@
$(MBEDTLS_HOST_LIB): $(MBEDTLS_HOST_OBJ)
	rm -f $@ && $(AR) rcs $@ $^
$(MBEDTLS_ARM_LIB): $(MBEDTLS_ARM_OBJ)
	rm -f $@ && $(ARM_AR) rcs $@ $^
-include $(wildcard $(addsuffix .d,$(MBEDTLS_HOST_OBJ) $(MBEDTLS_ARM_OBJ)))

# Keep file dependencies for incremental linking. Verification is order-only.
PL_IO_ZLIB_ROOT := $(SLE_TOOLCHAINS)/zlib-1.3.2
PL_IO_ZLIB_HOST := $(PL_IO_ZLIB_ROOT)/host/lib/libz.a
PL_IO_ZLIB_ARM := $(PL_IO_ZLIB_ROOT)/armv7/lib/libz.a
PL_IO_ZLIB_SCRIPT := build-support/environment/build_zlib.py
PL_IO_ZLIB_COMMON := $(PL_IO_ZLIB_SCRIPT) $(PL_IO_ZLIB_ROOT)/archives/zlib-1.3.2.tar.gz
PL_IO_ZLIB_FILES := include/zlib.h include/zconf.h build-manifest.json
PL_IO_ZLIB_HOST_DEP := $(PL_IO_ZLIB_HOST) $(PL_IO_ZLIB_COMMON) $(addprefix $(PL_IO_ZLIB_ROOT)/host/,$(PL_IO_ZLIB_FILES))
PL_IO_ZLIB_ARM_DEP := $(PL_IO_ZLIB_ARM) $(PL_IO_ZLIB_COMMON) $(addprefix $(PL_IO_ZLIB_ROOT)/armv7/,$(PL_IO_ZLIB_FILES))
.PHONY: pl_io-zlib-verify
pl_io-zlib-verify:
	$(PYTHON) -B $(PL_IO_ZLIB_SCRIPT) --toolchains "$(SLE_TOOLCHAINS)" --verify-only
