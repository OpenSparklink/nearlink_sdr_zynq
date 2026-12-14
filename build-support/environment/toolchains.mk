# SPDX-License-Identifier: AGPL-3.0-only
# Use the repository toolchains unless SLE_TOOLCHAINS points to another install.
# Make's file lists require paths without spaces.
SLE_REPO_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../..)
SLE_TOOLCHAINS ?= $(SLE_REPO_ROOT)/dependencies/toolchains
SLE_HOST_ARCH  := $(shell uname -m)
ARM_GCC_VERSION := 14.2.rel1
ifeq ($(SLE_HOST_ARCH),x86_64)
ARM_GCC_DIR ?= $(SLE_TOOLCHAINS)/arm-gnu-toolchain-$(ARM_GCC_VERSION)-x86_64-arm-none-linux-gnueabihf
else ifeq ($(SLE_HOST_ARCH),aarch64)
ARM_GCC_DIR ?= $(SLE_TOOLCHAINS)/arm-gnu-toolchain-$(ARM_GCC_VERSION)-aarch64-arm-none-linux-gnueabihf
else
$(warning unsupported host architecture $(SLE_HOST_ARCH); set ARM_CC explicitly)
endif
ARM_CC ?= $(ARM_GCC_DIR)/bin/arm-none-linux-gnueabihf-gcc

# Use the project virtual environment unless make is passed an explicit PYTHON.
PYTHON := $(SLE_REPO_ROOT)/.venv/bin/python
export VIRTUAL_ENV := $(SLE_REPO_ROOT)/.venv
export PATH := $(VIRTUAL_ENV)/bin:$(PATH)
