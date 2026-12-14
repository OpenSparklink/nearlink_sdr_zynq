/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef NEARLINK_SCAN_RECORDS_H
#define NEARLINK_SCAN_RECORDS_H
#include "sle_device_discovery.h"
uint32_t scan_begin(uint32_t filter);
void scan_on_result(sle_seek_result_info_t *result);
void scan_monitor(uint32_t cursor);
#endif
