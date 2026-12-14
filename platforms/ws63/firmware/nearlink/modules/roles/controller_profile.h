/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef CONTROLLER_PROFILE_H
#define CONTROLLER_PROFILE_H
#include <stdbool.h>
#include <stdint.h>

extern volatile uint32_t g_sle_probe_connection_interval;
uint32_t sle_user_resource_refusals(void);
void sle_user_set_min_start_slots(unsigned slots);
void sle_user_profile_begin(void);
void sle_user_profile_select(bool e310, unsigned option);
bool sle_user_profile_is_ft2(void);
uint8_t sle_user_sed_tx_mcs(uint16_t conn);
void sle_user_profile_end(void);
void sle_uart_security_poll(void);
void sle_uart_security_cancel(void);

#endif
