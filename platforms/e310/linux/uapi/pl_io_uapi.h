/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
/* Private draft ABI mirror; exact struct/ioctl bytes checked by run_checks. */
#ifndef SLE_PL_IO_UAPI_H
#define SLE_PL_IO_UAPI_H
#include <linux/types.h>
#include <linux/ioctl.h>
struct pl_io_info {
	__u32 owner, generation, sequence, epoch, hardware_id;
	__u32 requested, actual, result, valid;
	__u32 stop_token, stop_ack, fault;
	__u64 dma_address;
	__u64 source_epoch, source_sequence, first_sample, last_sample;
	__u32 source_flags, control_sequence, source_status, record_error;
};
#define PL_IO_ALLOC _IO('H', 0x80)
#define PL_IO_FREE _IO('H', 0x81)
#define PL_IO_SUBMIT _IO('H', 0x82)
#define PL_IO_STOP _IO('H', 0x83)
#define PL_IO_INFO _IOR('H', 0x84, struct pl_io_info)
#define PL_IO_START _IOW('H', 0x85, __u64)

/* Independent, fixed-width observation ABI. No DMA allocation is required.
 * Counts/flags precede the snapshot capture edge and survive STOP/FLUSH/INIT;
 * only PS startup reset clears them. They are observations, not RF time. */
struct pl_io_observation {
	__u32 version, control_sequence, source_state, monitors;
	__u32 observation_flags, reserved;
	__u64 prepack_pair_observations, source_clock_observations;
};
#define PL_IO_OBSERVE _IOR('H', 0x86, struct pl_io_observation)
#define PL_IO_OBSERVATION_VERSION 0x00010001U
#define PL_IO_OBS_SEEN_PAIR (1U << 0)
#define PL_IO_OBS_VALID_MISMATCH (1U << 1)
#define PL_IO_OBS_RESET_AFTER_PAIR (1U << 2)
#define PL_IO_OBS_PROFILE_AFTER_PAIR (1U << 3)
#define PL_IO_OBS_PAIR_SATURATED (1U << 4)
#define PL_IO_OBS_CLOCK_SATURATED (1U << 5)
#define PL_IO_OBSERVE_RESERVE 16U

/* Cached INIT-complete and pre-START snapshots; not a delay control API. */
struct pl_io_epoch_info {
	__u32 version, valid, init_control_sequence, start_control_sequence;
	__u64 epoch, base, init_pairs, start_pairs, init_samples, start_samples;
};
#define PL_IO_EPOCH_INFO _IOR('H', 0x87, struct pl_io_epoch_info)
#define PL_IO_EPOCH_INFO_VERSION 0x00010001U

/* FCLK0 live health; source_state is a historical source snapshot. */
struct pl_io_health {
	__u32 version, status, mailbox, source_state;
};
#define PL_IO_HEALTH _IOR('H', 0x88, struct pl_io_health)
#define PL_IO_INJECT _IOW('H', 0x89, __u32)
#define PL_IO_HEALTH_VERSION 0x00010001U
#define PL_IO_HEALTH_ARMED 1U
#define PL_IO_HEALTH_PENDING 2U
#define PL_IO_HEALTH_CLOCK_TIMEOUT 4U
#define PL_IO_HEALTH_CADENCE_FAULT 8U
#define PL_IO_HEALTH_ANCHOR_TIMEOUT 16U
#define PL_IO_HEALTH_TEST_USED 32U
#define PL_IO_HEALTH_TEST_ACTIVE 64U
#define PL_IO_HEALTH_SOURCE_FAULT 128U

/* Experimental digital A1 frames; flags do NOT assert production TIME_VALID.
 * All integers are fixed-width, native little-endian on the supported hosts. */
struct pl_io_phy_start {
	__u64 epoch;
	__u32 seed, reserved;
};
struct pl_io_phy_frame {
	__u32 version, flags;
	__u64 epoch, base, sync_sample, segment;
	__u32 length, rawinfo, phase, control_seq;
	__u32 crc12_fail, crc24_fail, overflow, gap;
	__u64 snapshot_sample;
	__u32 reserved[4];
	__u8 payload[256];
};
#define PL_IO_PHY_START _IOW('H', 0x8a, struct pl_io_phy_start)
#define PL_IO_PHY_READ _IOR('H', 0x8b, struct pl_io_phy_frame)
/* Legacy short-frame projection; reserved[0..3] carry crc32_fail,
 * unsupported, cfg_rejected and duplicates. Length >255 returns EMSGSIZE
 * without consuming the complete READ2 cache. */
struct pl_io_phy_frame2 {
	__u32 version, flags;
	__u64 epoch, base, sync_sample, segment;
	__u32 length, rawinfo, phase, control_seq;
	__u32 crc12_fail, crc24_fail, overflow, gap;
	__u64 snapshot_sample;
	__u32 crc32_fail, unsupported, cfg_rejected, duplicates;
	__u8 payload[2048];
};
#define PL_IO_PHY_READ2 _IOR('H', 0x95, struct pl_io_phy_frame2)
/* Destructive READ2 path; also publishes validated flags=0 diagnostics. */
#define PL_IO_PHY_POLL _IOR('H', 0x96, struct pl_io_phy_frame2)
#define PL_IO_PHY_FRAME2_VERSION 0x00010003U
#define PL_IO_PHY_FRAME_VERSION 0x00010002U
#define PL_IO_PHY_FRAME_FLAGS 7U
#define PL_IO_PHY_FRAME_TRUNCATED 8U
#define PL_IO_PHY_FRAME_CRC32 16U
#define PL_IO_PHY_FRAME_A2 32U
/* PL_IO_PHY_FRAME_A3: rawinfo=header[31:0], phase=header[35:32], segment=last data sample.
 * crc12_fail/crc24_fail count header/data failures; overflow counts drops. */
#define PL_IO_PHY_FRAME_A3 64U
/* non-destructive, epoch-scoped first failed candidate per lane.
 * Samples are digital ordinals, not RF time. Discontinuity terminal_sample
 * may go backwards or belong to another lane; dropped saturates at U32_MAX.
 * No payload is exposed. Every call (including after EFAULT) snapshots anew. */
struct pl_io_phy_diag_record {
	__u32 flags, reason;
	__u64 sync_sample, sync_segment, terminal_sample, last_sample;
	__u32 rawinfo, progress, dropped, reserved[3];
};
struct pl_io_phy_diag {
	__u32 version, valid_mask;
	__u64 epoch, base, snapshot_sample;
	__u32 control_seq, link, crc_init, seed, lid, reserved[3];
	struct pl_io_phy_diag_record records[4];
};
#define PL_IO_PHY_DIAG _IOR('H', 0x97, struct pl_io_phy_diag)
#define PL_IO_PHY_DIAG_VERSION 0x00010001U
#define PL_IO_PHY_DIAG_FLAGS 3U
#define PL_IO_PHY_DIAG_CRC24 1U
#define PL_IO_PHY_DIAG_CRC32 2U
#define PL_IO_PHY_DIAG_DISCONTINUITY 3U

/* whole, non-destructive snapshot. counts: P[15:0], C[23:16].
 * Payload and received_crc_bits pack the first dewhitened input bit in bit0.
 * Only P payload bits are valid; all tail/padding bits are zero. Any ioctl
 * error invalidates the entire output, including errors after user copy.
 * EFAULT retries snapshot anew; normal READ/READ2/POLL cache is independent. */
struct pl_io_phy_bits_ext {
	__u32 counts, payload_tail, received_crc_bits, flags;
};
struct pl_io_phy_diag_bits {
	struct pl_io_phy_diag diag;
	struct pl_io_phy_bits_ext bits[4];
	__u8 payload[4][2048];
};
#define PL_IO_PHY_DIAG_BITS _IOR('H', 0x98, struct pl_io_phy_diag_bits)
#define PL_IO_PHY_DIAG_BITS_VERSION 0x00010002U
#define PL_IO_PHY_BITS_SEALED 1U
#define PL_IO_PHY_BITS_CAPTURE_FAULT 2U

/* Finite prepack IQ capture. Little-endian fields; IQ word is {Q[15:0],I[15:0]}.
 * INFO is observational, READ never consumes. Any ioctl error invalidates
 * the entire returned buffer, including a health error after user copy. */
struct pl_io_phy_iq_arm {
	__u64 epoch, first;
};
struct pl_io_phy_iq_info {
	__u32 version, flags;
	__u64 epoch, base, first, last;
	__u32 count, capacity;
	__u64 target, snapshot_sample;
};
struct pl_io_phy_iq_chunk {
	__u64 epoch;
	__u32 offset, count;
	__u32 iq[256];
};

/* Dedicated request-trace image only (control 0x1000d). Stage order:
 * body OK lanes 0..3, deduplicated frame, queue push, mailbox pop.
 * Count saturates at three. Sync is epoch-relative low32. */
struct pl_io_request_trace {
	struct pl_io_phy_iq_info iq;
	__u32 stages[7][4]; /* first sync, count[21:20]|info, last sync, last info */
};
#define PL_IO_TRACE_ARM _IOW('H', 0x9c, struct pl_io_phy_iq_arm)
#define PL_IO_TRACE_INFO _IOR('H', 0x9d, struct pl_io_request_trace)
#define PL_IO_TRACE_READ _IOWR('H', 0x9e, struct pl_io_phy_iq_chunk)
#define PL_IO_TRACE_CAPACITY 16384U
#define PL_IO_TRACE_VERSION 0x00010002U

#define PL_IO_PHY_IQ_ARM _IOW('H', 0x99, struct pl_io_phy_iq_arm)
#define PL_IO_PHY_IQ_INFO _IOR('H', 0x9a, struct pl_io_phy_iq_info)
#define PL_IO_PHY_IQ_READ _IOWR('H', 0x9b, struct pl_io_phy_iq_chunk)
#define PL_IO_PHY_IQ_VERSION 0x00010001U
#define PL_IO_PHY_IQ_CAPACITY 73728U
#define PL_IO_PHY_IQ_USED 1U
#define PL_IO_PHY_IQ_ARMED 2U
#define PL_IO_PHY_IQ_CAPTURING 4U
#define PL_IO_PHY_IQ_SEALED 8U
#define PL_IO_PHY_IQ_FAILED 16U

/* explicit link context. link: bit0 connect(A2), bit1 CRC32. */
struct pl_io_phy_start2 {
	__u64 epoch;
	__u32 seed, link, lid, crc_init;
	__u32 reserved[2];
};
#define PL_IO_PHY_START2 _IOW('H', 0x8f, struct pl_io_phy_start2)
#define PL_IO_PHY_RECONFIG _IOW('H', 0x9c, struct pl_io_phy_start2)
/* Retarget the selected, sealed A2 context at a negotiated PHY instant. */
struct pl_io_link_phy_update {
	struct pl_io_phy_start2 phy;
	__aligned_u64 session, connection, context, security;
	__u32 context_gen, security_gen;
};
#define PL_IO_LINK_PHY_UPDATE _IOW('H', 0x9d, struct pl_io_link_phy_update)
#define PL_IO_PHY_LINK_CONNECT 1U
#define PL_IO_PHY_LINK_CRC32 2U
/* 16 MS/s, 8 or 4 samples/symbol. ACTIVE selects the retained A2 link. */
#define PL_IO_PHY_RX_2M (1U << 8)
#define PL_IO_PHY_RX_4M (2U << 8)
#define PL_IO_PHY_ACCESS_16M (3U << 8)         /* 1M A1 TX/RX against raw 16 MHz ADC time */
#define PL_IO_PHY_ACCESS_16M_CAPABLE (1U << 6) /* HEALTH.mailbox */
#define PL_IO_PHY_RX_FACTORY (4U << 8)         /* passive FT1 factory; rate 0 uses 4 MS/s */
#define PL_IO_PHY_FACTORY_1M_CAPABLE (1U << 9) /* HEALTH.mailbox */
#define PL_IO_PHY_FT2_CONNECT (4U << 8) /* ordinary A2, requires ACTIVE */
/* Extended active FT2 modes share the 16 MS/s clock and 2 Msym/s PHY. */
#define PL_IO_PHY_FT2_PILOT4 (5U << 8)
#define PL_IO_PHY_FT2_FACTORY_TX (6U << 8)
#define PL_IO_PHY_FT2_FACTORY_TX_PILOT4 (7U << 8)
#define PL_IO_PHY_FT2_RATE_1M (1U << 12)
#define PL_IO_PHY_FT2_RATE_4M (2U << 12)
#define PL_IO_PHY_FT2_RATE_MASK (3U << 12)
#define PL_IO_PHY_FT2_MULTIRATE_CAPABLE (1U << 11)
/* Ordinary FT2: omit RX data pilots, keep the TX pilot mode. */
#define PL_IO_PHY_FT2_RX_NO_PILOT (1U << 14)
#define PL_IO_PHY_FT2_RX_NO_PILOT_CAPABLE (1U << 14)
#define PL_IO_PHY_FT2_RX_MCS8_CAPABLE (1U << 13)
#define PL_IO_PHY_RECONFIG_CAPABLE (1U << 12) /* HEALTH.mailbox */
#define PL_IO_PHY_FT2_EXTENDED_CAPABLE (1U << 10)
#define PL_IO_PHY_FT2_ACTIVE_CAPABLE (1U << 8)
#define PL_IO_PHY_FT2_RX (7U << 8) /* passive factory 2M QPSK MCS6, pilot16, 255 bytes */
#define PL_IO_PHY_FT2_RX_CAPABLE (1U << 7)
#define PL_IO_PHY_RX_MODE_MASK (7U << 8)
#define PL_IO_PHY_ACTIVE (1U << 11)
/* With LINK_CONNECT, rate 3 and ACTIVE select FT1 1M A2 at 16 MS/s. */
#define PL_IO_PHY_FT1_1M_16M (PL_IO_PHY_ACTIVE | PL_IO_PHY_ACCESS_16M)
#define PL_IO_PHY_FT1_1M_16M_CAPABLE (1U << 15) /* HEALTH.mailbox */
#define PL_IO_PHY_ACTIVE_CAPABLE (1U << 5)
#define PL_IO_PHY_ACTIVE_STATE (1U << 23)
#define PL_IO_PHY_RX_CAPABLE (1U << 3) /* HEALTH.mailbox */
#define PL_IO_PHY_RX_PERMITTED (1U << 4)
#define PL_IO_PHY_RX_STATE_SHIFT 20U /* HEALTH.source_state */

/* Private frame TX. Payload/context only, never software IQ. */
struct pl_io_phy_tx_load {
	__u64 epoch, job;
	__u32 flags, length, lid, seed, crc_init, rawinfo;
	__u8 payload[2048];
};
struct pl_io_phy_tx_fire {
	__u64 epoch, job;
};
struct pl_io_phy_tx_status {
	__u32 version, flags, status, command_ack;
	__u32 command_seq, ack_seq, reject_seq, reject_code;
	__u32 result_code, result_count, source_count, expected_count;
	__u32 payload_count, frame_bits, reserved[2];
	__u64 result_epoch, result_job, loaded_epoch, loaded_job;
};
#define PL_IO_PHY_TX_LOAD _IOW('H', 0x8c, struct pl_io_phy_tx_load)
#define PL_IO_PHY_TX_FIRE _IOW('H', 0x8d, struct pl_io_phy_tx_fire)
#define PL_IO_PHY_TX_STATUS _IOR('H', 0x8e, struct pl_io_phy_tx_status)
#define PL_IO_PHY_TX_VERSION 0x00010001U
#define PL_IO_PHY_TX_CONNECT 1U
#define PL_IO_PHY_TX_CRC32 2U
/* TIMED_REPLY EVENT, CONNECT only: payload comes from the TIMED_REPLY service cache pump
 * (0x43C30000 ctrl[31] set and pump started first); payload[] is ignored. */
#define PL_IO_PHY_TX_CACHE 4U
#define PL_IO_PHY_TX_AVAILABLE 1U
#define PL_IO_PHY_TX_TERMINAL 2U
#define PL_IO_PHY_TX_DIAGNOSTIC 4U
#define PL_IO_PHY_TX_QUARANTINED 8U
#define PL_IO_PHY_TX_PREPARED 16U
#define PL_IO_PHY_TX_GATED 32U
/* next slot0 LOAD is gated to start at RX pair count time. The
 * status reserved[0..1] then report the first DAC sample's count. */
struct pl_io_phy_tx_gate {
	__u64 time;
	__u32 enable, reserved;
};
#define PL_IO_PHY_TX_GATE _IOW('H', 0x90, struct pl_io_phy_tx_gate)
/* conditional reply slot (candidate). LOAD reuses pl_io_phy_tx_load with
 * flags CONNECT required. ARM hands the executor one window; it alone fires. */
struct pl_io_phy_reply_arm {
	__u64 epoch, job, win_lo, win_hi;
	__u32 ifs, slot;
	__s32 comp;
	__u32 pre, flags, reserved;
};
struct pl_io_phy_reply_status {
	__u32 version, status, command_ack, reject_code;
	__u32 result_code, result_count, exec_word, peer_info;
	__u64 result_epoch, result_job, first_time, fire_time, anchor, exec_fire_time;
	__u32 counts[8];
	__u32 flags, reserved;
	/* 0x00010003: sample of the record the PL published for the tracked
	 * peer frame (earliest body-CRC-passing lane), same domain as anchor,
	 * which stays the timing anchor (earliest header lane). 0 = not
	 * reported. Associate records by this field, never by anchor. */
	__u64 body_anchor;
};
#define PL_IO_PHY_REPLY_LOAD _IOW('H', 0x91, struct pl_io_phy_tx_load)
#define PL_IO_PHY_REPLY_ARM _IOW('H', 0x92, struct pl_io_phy_reply_arm)
#define PL_IO_PHY_REPLY_CANCEL _IOW('H', 0x93, __u64)
#define PL_IO_PHY_REPLY_STATUS _IOR('H', 0x94, struct pl_io_phy_reply_status)
#define PL_IO_PHY_REPLY_VERSION 0x00010003U
#define PL_IO_PHY_REPLY_MODE_SLOT 1U
#define PL_IO_PHY_REPLY_PEER_CRC32 2U
#define PL_IO_PHY_REPLY_E 4U
#define PL_IO_PHY_REPLY_PEER_NESN 8U
#define PL_IO_PHY_REPLY_ALLOW_SELF 16U
#define PL_IO_PHY_REPLY_TERMINAL 1U
#define PL_IO_PHY_REPLY_SNAPSHOT 2U
#define PL_IO_PHY_REPLY_FLIPPED 4U
/* STATUS.reserved reports tail pairs (0xffffffff = unknown); no size change.
 * Unknown tail exhausts at the FIRST relevant DAC take, including partial
 * transmission followed by cancellation; it remains exhausted until reset.
 * TAIL_UNKNOWN is set only then; a finite (board) tail masks peer tags up to
 * each take's last DAC sample + tail + 8 and re-ARM stays possible.
 * ALLOW_SELF bypasses only slot0, never the reply source. */
#define PL_IO_PHY_REPLY_MASK_ABSOLUTE 8U
#define PL_IO_PHY_REPLY_TAIL_UNKNOWN 16U
/* Capability only; body_anchor validity still requires this job's body-ok lanes. */
#define PL_IO_PHY_REPLY_ADMITTED_RECORD 32U

#endif
