/* SPDX-License-Identifier: GPL-2.0-only */
/* Private kernel mirror of the PL_IO control contract v1. */
#ifndef SLE_PL_IO_CONTROL_H
#define SLE_PL_IO_CONTROL_H
#define HC_ID 0x00
#define HC_VERSION 0x04
#define HC_BUSY 0x08
#define HC_NO_RECORD_CAPTURE (1U << 1)
#define HC_NO_TX_DMA (1U << 2)
#define HC_IRQ_CAPABLE (1U << 16)
#define HC_ACK 0x0c
#define HC_COMMAND 0x10
#define HC_EPOCH_LO 0x14
#define HC_EPOCH_HI 0x18
#define HC_FLAGS 0x1c
#define HC_STATUS 0x20
#define HC_MONITORS 0x24
#define HC_CURRENT_LO 0x28
#define HC_CURRENT_HI 0x2c
#define HC_OBS_PAIRS_LO 0x50
#define HC_OBS_PAIRS_HI 0x54
#define HC_OBS_CLOCKS_LO 0x58
#define HC_OBS_CLOCKS_HI 0x5c
#define HC_OBS_FLAGS 0x60
#define HC_ANCHOR_LO 0x64
#define HC_ANCHOR_HI 0x68
#define HC_SAMPLES_LO 0x30
#define HC_SAMPLES_HI 0x34
#define HC_HEALTH 0x6c
#define HC_HEALTH_LIMIT 0x70
#define HC_TEST 0x74
#define HC_PHY_SEED 0x78
#define HC_PHY_LINK 0x7c /* {crc32[25],connect[24],lid[23:0]} */
#define HC_PHY_INIT 0x80
#define HC_IRQ_STATUS 0x84
#define HC_IRQ_MASK 0x88
#define HC_IRQ_CLEAR 0x8c
#define HC_PHY_FRAME 0x100
#define HC_PHY_LAST 0x95c
#define HC_PHY_DIAG_BASE 0x960
#define HC_PHY_DIAG_LAST 0xa9c
#define HC_PHY_BITS_LAST 0xadc
#define HC_PHY_BITS_INDEX 0xae0
#define HC_PHY_BITS_DATA 0xae4
#define HC_PHY_IQ_TARGET_LO 0xaf0
#define HC_PHY_IQ_TARGET_HI 0xaf4
#define HC_PHY_IQ_INDEX 0xaf8
#define HC_PHY_IQ_DATA 0xafc
#define HC_PHY_IQ_BASE 0xb00
#define HC_PHY_IQ_LAST 0xb3c
#define HC_HEALTH_FAULTS 0x9cU
#define HC_ID_VALUE 0x48304331U
#ifndef PL_IO_REQUEST_TRACE
#define HC_VERSION_VALUE 0x0001000cU
#else
#define HC_VERSION_VALUE 0x0001000dU
#endif
#define HC_INIT 1U
#define HC_STOP 2U
#define HC_FLUSH 3U
#define HC_START 4U
#define HC_SNAPSHOT 5U
#define HC_PHY_ENABLE 6U
#define HC_PHY_READ 7U
#define HC_PHY_DIAG 8U
#define HC_PHY_DIAG_BITS 9U
#define HC_IQ_ARM 10U
#define HC_IQ_SNAPSHOT 11U
#define HC_ENABLED 1U
#define HC_EPOCH_VALID 2U
#define HC_FAULT 4U
#define HC_RESET 8U
#define HC_PROFILE 16U
#define HC_ALIGNED 32U
#define HC_ANCHORED 64U
#define HC_PHY_ENABLED 128U
#define HC_SLOTS (15U << 16)
#define HC_SEQUENCE_MAX 0x00ffffffU
#endif
