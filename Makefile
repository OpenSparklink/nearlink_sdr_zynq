# SPDX-License-Identifier: AGPL-3.0-only
# Public offline build and verification entry points.
ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
STACK := build-support/software/sle-stack/Makefile
.DEFAULT_GOAL := host
include $(ROOT)/build-support/environment/toolchains.mk

# Entry points share generated headers and Cargo outputs. Sub-makes retain -j.
.NOTPARALLEL:
.PHONY: fetch-deps e310-tools e310-tools-arm
.PHONY: help host arm vectors rust-test rust-arm rust-check ws63-check ws63-build source-check tree-check
help:
	@printf '%s\n' \
		'fetch-deps    List inputs or fetch with PROFILE=...' \
		'              For first downloads of unpinned archives, run fetch_deps.py with --sha256 NAME=HEX (see docs/prerequisites.md)' \
		'e310-tools    Build standalone E310 tools for the host' \
		'e310-tools-arm Cross-compile standalone E310 tools for ARMv7' \
		'host          Build host tools and tests, validate G/T options' \
		'arm           Cross-compile E310 ARMv7 tools and tests' \
		'vectors       Regenerate and compare protocol vector headers' \
		'rust-test     Run offline Rust workspace tests' \
		'rust-arm      Cross-compile the ARMv7 Rust archive' \
		'rust-check    Check Rust formatting and run offline Clippy' \
		'ws63-check    Validate firmware Kconfig against the local SDK' \
		'ws63-build    Build and package the resident WS63 firmware' \
		'source-check  Check public source names' \
		'tree-check    Check repository hygiene and Markdown links'

host: stack_goal := all
vectors: stack_goal := gen-identity
source-check: stack_goal := check-source-names
host arm vectors rust-test rust-arm rust-check source-check:
	+$(MAKE) -C "$(ROOT)" -f $(STACK) $(or $(stack_goal),$@)

ws63-check ws63-build:
	"$(ROOT)/build-support/ws63/build.sh" $(@:ws63-%=%)

tree-check:
	$(PYTHON) -B "$(ROOT)/build-support/environment/tree_check.py"

fetch-deps:
	python3 -B "$(ROOT)/build-support/environment/fetch_deps.py" $(if $(PROFILE),--profile "$(PROFILE)",--list)

e310-tools:
	+$(MAKE) -C "$(ROOT)/platforms/e310/tools" host

e310-tools-arm:
	+$(MAKE) -C "$(ROOT)/platforms/e310/tools" arm
