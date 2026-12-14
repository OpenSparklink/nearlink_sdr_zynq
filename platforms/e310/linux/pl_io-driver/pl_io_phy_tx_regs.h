/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef SLE_PHY_TX_MMIO_REGS_H
#define SLE_PHY_TX_MMIO_REGS_H
/* Private only. CMD carries explicit monotonic 24-bit sequence. */
#define SLE_TX_VERSION_VALUE 0x00010002u
#define SLE_TX_VERSION 0x00u
#define SLE_TX_STATUS 0x04u
#define SLE_TX_CMD 0x08u
#define SLE_TX_CMD_ACK 0x0cu
#define SLE_TX_REJECT_CODE 0x10u
#define SLE_TX_RESULT_CODE 0x14u
#define SLE_TX_RESULT_EPOCH_LO 0x18u
#define SLE_TX_RESULT_EPOCH_HI 0x1cu
#define SLE_TX_RESULT_JOB_LO 0x20u
#define SLE_TX_RESULT_JOB_HI 0x24u
#define SLE_TX_RESULT_COUNT 0x28u
#define SLE_TX_SOURCE_COUNT 0x2cu
#define SLE_TX_EXPECTED_COUNT 0x30u
#define SLE_TX_PAYLOAD_COUNT 0x34u
#define SLE_TX_FRAME_BITS 0x38u
#define SLE_TX_REJECT_COUNT 0x3cu
#define SLE_TX_EPOCH_LO 0x40u
#define SLE_TX_EPOCH_HI 0x44u
#define SLE_TX_JOB_LO 0x48u
#define SLE_TX_JOB_HI 0x4cu
#define SLE_TX_LENGTH 0x50u
#define SLE_TX_INFO 0x54u
#define SLE_TX_LID 0x58u
#define SLE_TX_SEED 0x5cu
#define SLE_TX_MODE 0x60u
#define SLE_TX_CRC_INIT 0x64u
#define SLE_TX_PAYLOAD 0x70u
/* slot0 gate (captured at LOAD) and first DAC sample RX pair count. */
#define SLE_TX_GATE 0x80u
#define SLE_TX_GATE_TIME_LO 0x84u
#define SLE_TX_GATE_TIME_HI 0x88u
#define SLE_TX_FIRST_LO 0x90u
#define SLE_TX_FIRST_HI 0x94u
#define SLE_TX_CMD_SEQ 0x74u
#define SLE_TX_ACK_SEQ 0x78u
#define SLE_TX_REJECT_SEQ 0x7cu
#define SLE_TX_CMD_LOAD 1u
#define SLE_TX_CMD_PREPARE 2u
#define SLE_TX_CMD_FIRE 3u
#define SLE_TX_CMD_CANCEL 4u
#define SLE_TX_CMD_STOP 5u
#define SLE_TX_CMD_CLEAR_REJECT 6u
#define SLE_TX_SEQ_MAX 0xffffffu
#define SLE_TX_WORK_SEQ_MAX 0xfffffeu /* Reserve MAX for STOP/CANCEL. */
#define SLE_TX_ACK_PENDING (1u << 8)
#define SLE_TX_ACK_COMPLETE (1u << 9)
#define SLE_TX_ACK_FAILED (1u << 10)
#define SLE_TX_STATUS_PHASE_MASK 15u
#define SLE_TX_STATUS_CONTEXT (1u << 4)
#define SLE_TX_STATUS_LOADED (1u << 5)
#define SLE_TX_STATUS_PREPARED (1u << 6)
#define SLE_TX_STATUS_BRIDGE_BUSY (1u << 7)
#define SLE_TX_STATUS_PAYLOAD_READY (1u << 8)
#define SLE_TX_STATUS_PROFILE_OK (1u << 9)
#define SLE_TX_STATUS_OWNER_MATCH (1u << 10)
#define SLE_TX_STATUS_JOB_READY (1u << 11)
#define SLE_TX_STATUS_REJECTED (1u << 12)
#define SLE_TX_STATUS_RESULT_VALID (1u << 13)
#define SLE_TX_STATUS_UNKNOWN (1u << 14)
#define SLE_TX_STATUS_SOURCE_LAST (1u << 15)
#define SLE_TX_STATUS_FLUSH_COMPLETE (1u << 16)
#define SLE_TX_STATUS_PRODUCER_QUIET (1u << 17)
#define SLE_TX_STATUS_CACHE_SOURCE (1u << 18)
#define SLE_TX_PHASE_IDLE 1u
#define SLE_TX_PHASE_LOADING 2u
#define SLE_TX_PHASE_PREPARING 3u
#define SLE_TX_PHASE_PREPARED 4u
#define SLE_TX_PHASE_ADMITTING 5u
#define SLE_TX_PHASE_RUNNING 6u
#define SLE_TX_PHASE_CANCELING 7u
#define SLE_TX_PHASE_TERMINAL 8u
/* reply slot, offsets from the same window. Status bits 0..14 and
 * 16..17 match slot0; bit15 snapshot valid; bit18 flipped variant. */
#define SLE_RP_BASE 0x800u
#define SLE_RP_VERSION_VALUE 0x00020002u
#define SLE_RP_VERSION 0x800u
#define SLE_RP_STATUS 0x804u
#define SLE_RP_CMD 0x808u
#define SLE_RP_CMD_ACK 0x80cu
#define SLE_RP_REJECT_CODE 0x810u
#define SLE_RP_RESULT_CODE 0x814u
#define SLE_RP_RESULT_EPOCH_LO 0x818u
#define SLE_RP_RESULT_EPOCH_HI 0x81cu
#define SLE_RP_RESULT_JOB_LO 0x820u
#define SLE_RP_RESULT_JOB_HI 0x824u
#define SLE_RP_RESULT_COUNT 0x828u
#define SLE_RP_FIRST_LO 0x82cu
#define SLE_RP_FIRST_HI 0x830u
#define SLE_RP_FIRE_LO 0x834u
#define SLE_RP_FIRE_HI 0x838u
#define SLE_RP_EPOCH_LO 0x840u
#define SLE_RP_EPOCH_HI 0x844u
#define SLE_RP_JOB_LO 0x848u
#define SLE_RP_JOB_HI 0x84cu
#define SLE_RP_LENGTH 0x850u
#define SLE_RP_INFO 0x854u
#define SLE_RP_LID 0x858u
#define SLE_RP_SEED 0x85cu
#define SLE_RP_CRC32 0x860u
#define SLE_RP_CRC_INIT 0x864u
#define SLE_RP_PAYLOAD_COUNT 0x868u
#define SLE_RP_EXPECTED_COUNT 0x86cu
#define SLE_RP_PAYLOAD 0x870u
#define SLE_RP_CMD_SEQ 0x874u
#define SLE_RP_ACK_SEQ 0x878u
#define SLE_RP_REJECT_SEQ 0x87cu
#define SLE_RP_WIN_START_LSW 0x880u
#define SLE_RP_WIN_START_MSW 0x884u
#define SLE_RP_WIN_END_LSW 0x888u
#define SLE_RP_WIN_END_MSW 0x88cu
#define SLE_RP_IFS 0x890u
#define SLE_RP_SLOT 0x894u
#define SLE_RP_COMP 0x898u
#define SLE_RP_PRE 0x89cu
#define SLE_RP_FLAGS 0x8a0u
/* I5 read-only capability contract. PROFILE 1 is a digital model only;
 * PROFILE 2 is a finite tail backed by board RF measurement (D-REPLY-TAIL).
 * The fixed eight-pair lane tolerance is added by RTL, not included in TAIL. */
#define SLE_RP_MASK_TAIL 0x8a4u
#define SLE_RP_MASK_PROFILE 0x8a8u
#define SLE_RP_MASK_CAPS 0x8acu
#define SLE_RP_MASK_TAIL_UNKNOWN 0xffffffffu
#define SLE_RP_MASK_PROFILE_UNKNOWN 0u
#define SLE_RP_MASK_PROFILE_DIGITAL_MODEL 1u
#define SLE_RP_MASK_PROFILE_BOARD 2u
/* Largest board tail accepted: 1 ms, far below any admitted event spacing. */
#define SLE_RP_MASK_TAIL_BOARD_MAX 4000u
#define SLE_RP_MASK_CAP_ABSOLUTE_PREFIX 1u
/* TIMED_REPLY.3: snapshot word 0x918 is the signed published-record sample minus
 * SNAP_ANCHOR (0 without a body-CRC-passing lane). Absent on older images. */
#define SLE_RP_MASK_CAP_BODY_DELTA 2u
/* Candidate publication is qualified by the executor job and header admission. */
#define SLE_RP_MASK_CAP_ADMITTED_RECORD 4u
/* Legacy reply LOAD/ARM disabled; mask/status/CANCEL/SNAPSHOT are retained. */
#define SLE_RP_MASK_CAP_NO_LEGACY_TX 8u
#define SLE_RP_SNAP_WORD 0x900u
#define SLE_RP_SNAP_ANCHOR_LO 0x904u
#define SLE_RP_SNAP_ANCHOR_HI 0x908u
#define SLE_RP_SNAP_INFO 0x90cu
#define SLE_RP_SNAP_FIRE_LO 0x910u
#define SLE_RP_SNAP_FIRE_HI 0x914u
#define SLE_RP_SNAP_BODY_DELTA 0x918u
#define SLE_RP_SNAP_COUNT 0x920u /* eight words */
#define SLE_RP_CMD_LOAD 1u
#define SLE_RP_CMD_PREPARE 2u
#define SLE_RP_CMD_ARM 3u
#define SLE_RP_CMD_CANCEL 4u
#define SLE_RP_CMD_CLEAR_REJECT 6u
#define SLE_RP_CMD_SNAPSHOT 7u
#define SLE_RP_STATUS_SNAP_VALID (1u << 15)
#define SLE_RP_STATUS_FLIPPED (1u << 18)
#define SLE_RP_PHASE_IDLE 1u
#define SLE_RP_PHASE_LOADING 2u
#define SLE_RP_PHASE_PREPARED 4u
#define SLE_RP_PHASE_ARMED 5u
#define SLE_RP_PHASE_CANCELING 8u
#define SLE_RP_PHASE_TERMINAL 9u
#endif
