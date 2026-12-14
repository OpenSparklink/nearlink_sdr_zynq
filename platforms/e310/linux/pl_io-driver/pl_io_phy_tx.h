/* SPDX-License-Identifier: GPL-2.0-only */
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
