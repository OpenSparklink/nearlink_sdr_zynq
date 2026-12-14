/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef NEARLINK_APP_MODE_H
#define NEARLINK_APP_MODE_H

#include <stdbool.h>
#include <stdint.h>
#include "at.h"

typedef enum {
    APP_ROLE_IDLE,
    APP_ROLE_BROADCAST,
    APP_ROLE_SCAN,
    APP_ROLE_USER_T,
    APP_ROLE_USER_G,
    APP_ROLE_NATIVE,
    APP_ROLE_TIMING
} app_role_t;

typedef enum {
    APP_IDLE,
    APP_STARTING,
    APP_RUNNING,
    APP_STOPPING,
    APP_FAULT
} app_state_t;

at_ret_t app_mode_select(app_role_t role, uint32_t option, const uint8_t *peer);
at_ret_t app_mode_start(void);
at_ret_t app_mode_status(void);
at_ret_t app_mode_stop(void);
bool app_user_running(void);
bool app_native_owned(void);

bool app_timing_claim(void);
void app_timing_stop(void);
app_state_t app_state(void);
void app_role_started(void);
void app_role_finished(const char *result, bool fault);
bool app_stop_requested(void);
bool app_wait_stop(uint32_t timeout_ms);
uint32_t app_mode_option(void);
bool app_mode_peer(uint8_t address[6]);
#endif
