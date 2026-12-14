/* SPDX-License-Identifier: AGPL-3.0-only */
/* Shared startup and shutdown contract for the two PL radio applications. */
#ifndef SLE_PL_NODE_H
#define SLE_PL_NODE_H
#include "sle_radio_pl_io.h"

typedef struct {
    int cpu, fifo_prio, rx_gain_db;
    unsigned role, fetch_audit;
    int connection_bw, connection_format, fixed_16m;
} sle_pl_node_config;

typedef struct {
    int cpu, policy, priority;
} sle_pl_node_schedule;

typedef struct {
    int (*check_gain)(void);
    int (*recover)(void *owner);
    void (*before_open)(void *owner);
    void (*after_open)(void *owner);
    void (*after_rx_check)(void *owner);
} sle_pl_node_startup;

int sle_pl_node_start(void *owner,
                      sle_radio_pl_io *radio,
                      const sle_pl_node_config *config,
                      const sle_pl_node_startup *startup,
                      sle_pl_node_schedule *actual);
int sle_pl_node_restore(int stopped, int events, const char **reason, int status);
#endif
