/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef NEARLINK_MARKER_H
#define NEARLINK_MARKER_H

#include <stdbool.h>
#include <stdint.h>
#include "sle_connection_manager.h"

errcode_t app_marker_register(void);
void app_marker_phy(uint16_t conn, errcode_t status, const sle_set_phy_t *param);
void app_marker_received(bool initiator, const uint8_t *value, uint16_t len);
void app_marker_poll(void);
void app_marker_end(void);

#endif
