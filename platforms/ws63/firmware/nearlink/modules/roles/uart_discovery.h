/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef UART_DISCOVERY_H
#define UART_DISCOVERY_H
#include <stdbool.h>
#include "sle_device_discovery.h"

enum {
    UART_ANNOUNCE_HANDLE = 1
};

bool uart_discovery_matches(const sle_seek_result_info_t *result);
errcode_t uart_start_seek(uint8_t local_type);
errcode_t uart_start_advertising(const sle_addr_t *local);

#endif
