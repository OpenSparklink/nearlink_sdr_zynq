/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef NEARLINK_TIMING_SUITE_H
#define NEARLINK_TIMING_SUITE_H
#include "at.h"
errcode_t timing_register_commands(void);
void timing_request_stop(void);
#endif
