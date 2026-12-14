/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef USER_ROLE_H
#define USER_ROLE_H
#include <stdbool.h>
#include <stdint.h>

bool app_user_select_address(const uint8_t *address);
void app_user_set_security(bool secure);
bool app_user_secure(void);
void app_user_set_connection_interval(uint32_t slots);
uint32_t app_user_connection_interval(void);
void app_user_stats(void);
bool app_user_link(uint16_t *conn_id, bool *initiator);
void app_user_run(bool initiator);
int app_user_notify_marker(const uint8_t *data, uint16_t length);
int app_user_interop(unsigned count);
int app_user_read_mcs(void);
int app_user_change_mcs(unsigned mcs);
int app_user_change_phy(unsigned option);
int app_user_send(const uint8_t *data, uint16_t length);

#endif
