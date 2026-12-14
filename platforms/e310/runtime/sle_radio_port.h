/* SPDX-License-Identifier: AGPL-3.0-only */
/* Gateway controller/platform boundary. The radio owner supplies the
 * sample clock and transport callbacks. All callbacks run on the owner thread. */
#ifndef SLE_RADIO_PORT_H
#define SLE_RADIO_PORT_H
#include <stdint.h>
#include "sle_wave.h"
#include "sle_demod.h"

/* Port-local selectors, NOT over-the-air encodings. Zero in each field
 * selects the current default. Unsupported selectors fail with RADIO_RANGE;
 * they must never silently fall back to the GFSK implementation. */
enum {
    SLE_RADIO_FRAME_1 = 1,
    SLE_RADIO_BW_1M = 1,
    SLE_RADIO_MCS_GFSK = 1,
    SLE_RADIO_PILOT_NONE = 0
};
typedef struct {
    unsigned frame_type, bw, mcs, pilot;
} sle_radio_phy_mode;

typedef struct sle_radio_cmd {
    unsigned seq;
    int mhz, seed, connect, estimate_cfo;
    uint32_t lid, crc;
    int64_t rx_start, rx_end, tx_start; /* absolute stream sample indices */
    sle_radio_phy_mode phy_mode;
} sle_radio_cmd;
typedef struct sle_radio_rx {
    unsigned seq;
    sle_found_frame_t f;
    double cfo_hz;
} sle_radio_rx;

typedef void (*sle_radio_idle_fn)(void *ctx);
/* Capability bits reported by the radio owner. */
enum sle_radio_cap {
    SLE_RADIO_CAP_PL_SAMPLE_COUNTER = 1u << 0,
    SLE_RADIO_CAP_PL_RX_BLOCK_INDEX = 1u << 1,
    SLE_RADIO_CAP_PL_TX_AT_SAMPLE = 1u << 2,
    SLE_RADIO_CAP_PL_TX_STATUS = 1u << 3,
    SLE_RADIO_CAP_PL_XRUN_COUNTERS = 1u << 4,
    SLE_RADIO_CAP_PL_CONDITIONAL_TX = 1u << 5
};

typedef struct sle_radio_port_ops {
    int64_t (*now)(void *ctx);     /* extrapolated sample clock */
    int64_t (*rx_head)(void *ctx); /* published DMA heads, no extrapolation */
    int64_t (*tx_head)(void *ctx);
    int (*submit)(void *ctx, const sle_radio_cmd *cmd);
    int (*pop)(void *ctx, sle_radio_rx *rx); /* 0 = frame, -1 = empty */
    int (*retune)(void *ctx, int tx, int mhz);
    unsigned (*ack_seq)(void *ctx); /* acquire; then read ack_result */
    int (*ack_result)(void *ctx);
    int (*error)(void *ctx); /* existing radio error number */
    int (*pending)(void *ctx);
    int (*mute)(void *ctx);
    void (*set_mute)(void *ctx, int value);
    int (*depth)(void *ctx);
    uint32_t (*caps)(void *ctx);
} sle_radio_port_ops;
typedef struct sle_radio_port {
    const sle_radio_port_ops *ops;
    void *ctx;
} sle_radio_port;

#endif
