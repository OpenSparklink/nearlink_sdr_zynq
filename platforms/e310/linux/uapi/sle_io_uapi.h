/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
#ifndef SLE_IO_UAPI_H
#define SLE_IO_UAPI_H
#include <linux/types.h>
#include <linux/ioctl.h>

/* Objects are little endian, explicitly padded and 8-byte aligned. xfer is
 * native endian. INFO takes a zeroed CAPS/TIME object with kind/schema/bytes;
 * xfer.returned_bytes must be zero on input.
 * CAPS may additionally request an exact nonzero build_id and profile_id.
 * EXPERIMENTAL OBJECTS: the exclusive legacy /dev/sle-pl_io-rx-record fd also
 * accepts INFO/EXEC/PREPARE when io is present. No concurrent second fd.
 * Accepted EXEC returns returned_bytes=0 (MMIO ACK=0, response_bytes=0).
 * This is acceptance only, NOT durable completion; RETAINED replaces it with the
 * frozen RESULT voucher and durable credit. Hardware rejects return the frozen 32 B
 * voucher in the buffer and returned_bytes=32; ioctl itself returns zero.
 * END_SESSION drains objects and renews the session identity on this fd; use
 * it before legacy STOP/START2 changes the epoch, then fetch CAPS and rebind.
 * BIND without a valid INIT epoch returns -EPIPE. An exact nonzero CAPS
 * profile request requires an active binding; zero remains discovery.
 * Profile 1 below is an unqualified OBJECTS 1M/GFSK profile; eligible stays zero.
 * TIMEBASE has no selected profile: nonzero profile_id is unsupported. No binding,
 * production qualification or event execution is implied by discovery. */
#define SLIO_MAGIC 0x31494c53U
#define SLIO_ABI_MAJOR 1
#define SLIO_ABI_MINOR 0
/* RETAINED is explicitly negotiated; keep the legacy/uart_interop acceptance version above. */
#define SLIO_ABI_MINOR_RETAINED 1
#define SLIO_APERTURE 0x4000U
#define SLIO_SCHEMA 1
enum {
	SLIO_CAPS = 1,
	SLIO_TIME = 2,
	SLIO_CONTEXT = 3,
	SLIO_SECURITY = 4,
	SLIO_FRAME = 5,
	SLIO_EVENT = 6,
	SLIO_RESULT = 7,
	SLIO_CONTROL = 8,
	SLIO_STOP = 9,
	SLIO_CALIBRATION = 10,
	SLIO_TRACE = 11,
	SLIO_RADIO_PROFILE = 0x8001,
	SLIO_HOP_PLAN = 0x8002,
	SLIO_RECOVERY = 0x8003, /* driver-only read-only INFO snapshot; no PL object */
	SLIO_RX_STATUS = 0x8004 /* RETAINED experimental read-only pool observation */
};
enum {
	SLIO_CAP_MMIO = 0,
	SLIO_CAP_DMA_OBJECTS = 1,
	SLIO_CAP_G = 2,
	SLIO_CAP_T = 3,
	SLIO_CAP_PASSIVE_TRACK = 4,
	SLIO_CAP_HARD_TX_DISABLE = 5,
	SLIO_CAP_LMAC_OWNER = 6,
	SLIO_CAP_CCM_AC2 = 7,
	SLIO_CAP_RADIO_TIMED = 8,
	SLIO_CAP_CONTEXT_UPDATE = 9,
	SLIO_CAP_TRACE_META = 10,
	SLIO_CAP_CALIBRATED_TIME = 11,
	SLIO_CAP_A1 = 12,
	SLIO_CAP_A2 = 13,
	SLIO_CAP_EMPTY_A2 = 14,
	SLIO_CAP_CRC32 = 15,
	SLIO_CAP_EXTENDED_LENGTH = 16,
	SLIO_CAP_EVENT_RX_SEED = 17, /* reserved EVENT reloads PHY seed in every RX mode */
	SLIO_CAP_SEC_SUBSYSTEM = 18, /* SEC register bank is decoded */
	SLIO_CAP_PHY_INSTANT = 19,
	SLIO_CAP_IRQ = 20,
	SLIO_CAP_FT2_CACHED_REPLY =
	        21 /* sealed symbols, EVENT whitening and sink-based retirement */
};
enum {
	SLIO_REG_MAGIC = 0x000,
	SLIO_REG_ABI = 0x004,
	SLIO_REG_APERTURE = 0x008,
	SLIO_REG_STATUS = 0x00c,
	SLIO_REG_INSTANCE = 0x010,
	SLIO_REG_BUILD = 0x020,
	SLIO_REG_IMPLEMENTED = 0x040,
	SLIO_REG_IRQ_MASK = 0x058,
	SLIO_REG_IRQ_PENDING = 0x05c,
	SLIO_REG_ACK = 0x06c,
	SLIO_REG_CODE = 0x070,
	SLIO_REG_IRQ = 0x078,
	SLIO_REG_IRQ_CLEAR = 0x07c,
	SLIO_REG_TIME_REQUEST = 0x080,
	SLIO_REG_TIME_ACK = 0x084,
	SLIO_REG_DOMAIN = 0x098,
	SLIO_REG_PROFILE = 0x09c,
	SLIO_REG_COMMAND_RESULTS = 0x0a0,
	SLIO_REG_RX_RESULTS = 0x0a4,
	SLIO_REG_HEALTH = 0x0ac,
	SLIO_REG_STOP_REQUEST = 0x0b0,
	SLIO_REG_STOP_ACK = 0x0b4,
	SLIO_REG_STOP_CONSUME = 0x0b8,
	SLIO_REG_DMA_ABI = 0x600,
	SLIO_REG_DMA_CTRL = 0x604,
	SLIO_REG_DMA_STATUS = 0x608,
	SLIO_REG_DMA_BASE = 0x60c,
	SLIO_REG_DMA_SQ_TAIL = 0x610,
	SLIO_REG_DMA_SQ_HEAD = 0x614,
	SLIO_REG_DMA_CQ_HEAD = 0x618,
	SLIO_REG_DMA_CQ_TAIL = 0x61c,
	SLIO_REG_DMA_RX_TAIL = 0x620,
	SLIO_REG_DMA_RX_HEAD = 0x624,
	SLIO_REG_DMA_COAL = 0x628,
	SLIO_REG_DMA_STATS = 0x62c,
};
#define SLIO_DMA_ABI 0x00010000U
#define SLIO_DMA_ENABLE (1U << 0)
#define SLIO_DMA_RESET (1U << 1)
#define SLIO_DMA_ENABLED (1U << 0)
#define SLIO_DMA_BUSY (1U << 1)
#define SLIO_DMA_QUIET (1U << 2)
#define SLIO_DMA_AXI_ERROR (1U << 3)
#define SLIO_DMA_CQ_FULL (1U << 4)
#define SLIO_DMA_RX_POOL_EMPTY (1U << 5)

enum {
	SLIO_IRQ_RESULT = 1U << 0,
	SLIO_IRQ_STOP = 1U << 1,
	SLIO_IRQ_FAULT = 1U << 2,
	SLIO_IRQ_CMD_DONE = 1U << 3,
	SLIO_IRQ_TIME_DONE = 1U << 4,
	SLIO_IRQ_SEC_DONE = 1U << 5,
	SLIO_IRQ_PHY_INSTANT = 1U << 6,
	SLIO_IRQ_FASTLOCK = 1U << 7
};
enum {
	SLIO_ACK_ACCEPTED = 0,
	SLIO_ACK_BUSY = 1,
	SLIO_ACK_BAD_ENCODING = 2,
	SLIO_ACK_BAD_IDENTITY = 3,
	SLIO_ACK_UNSUPPORTED = 4,
	SLIO_ACK_LATE = 5,
	SLIO_ACK_QUARANTINED = 6
};
#define SLIO_REASON_UNSUPPORTED 2U
#define SLIO_TIME_SAMPLE 1U
#define SLIO_TIME_CONTINUITY 2U
#define SLIO_TIME_PROFILE 4U
#define SLIO_TIME_CALIBRATION 8U
#define SLIO_DOMAIN_PREPACK 1U
#define SLIO_OBSERVATION_PREPACK 1U
/* RX: selected-lane sync tag / final accepted bit, in the absolute sample domain. */
#define SLIO_OBSERVATION_RX_FRAME 2U
#define SLIO_FRAME_FIRST_VALID (1U << 0)
#define SLIO_FRAME_LAST_VALID (1U << 1)
#define SLIO_FRAME_SEGMENT_VALID (1U << 2)

/* Frozen object-body encodings. These definitions do not advertise support. */
enum {
	SLIO_MODE_ACTIVE = 1,
	SLIO_MODE_PASSIVE = 2
};
enum {
	SLIO_ROLE_G = 1,
	SLIO_ROLE_T = 2,
	SLIO_ROLE_TRACK = 3
};
enum {
	SLIO_CRC24 = 1,
	SLIO_CRC32 = 2
};
enum {
	SLIO_NEW_CONNECTION = 1,
	SLIO_PRESERVE_LINK_STATE = 2
};
enum {
	SLIO_TX = 1,
	SLIO_RX = 2,
	SLIO_TRACK_UNCERTAIN = 3
};
enum {
	SLIO_A1 = 1,
	SLIO_LL_CONTROL = 2,
	SLIO_LL_DATA = 3,
	SLIO_EMPTY_A2 = 4
};
enum {
	SLIO_TX_PLAIN = 1,
	SLIO_RX_AUTHENTICATED = 2,
	SLIO_RX_UNENCRYPTED = 3,
	SLIO_PASSIVE_CIPHER = 4
};
enum {
	SLIO_BIND_PROFILE = 1,
	SLIO_ACTIVATE_CONTEXT = 2,
	SLIO_CANCEL_EVENT = 3,
	SLIO_RELEASE_OBJECT = 4,
	SLIO_ACK_RESULT = 5,
	SLIO_END_SESSION = 6,
	SLIO_CONSUME_STOP = 7,
	SLIO_FETCH_RESULT = 16,
	SLIO_FETCH_OBJECT = 17,
	SLIO_QUERY_COMMAND = 18,
	SLIO_FETCH_STOP = 19
};
/* RETAINED CONSUME_STOP: target.kind=STOP, target.id=STOP command_id, generation=1;
 * CONTROL h.object_id/object_gen echo that target; op_flags/argument are zero.
 * Idempotent independent receipt, no ordinary credit or persistent RESULT.
 * It neither resumes nor clears quarantine nor establishes restart eligibility.
 * ACK_RESULT only targets RESULT; FETCH_STOP remains non-destructive. */
/* Kept separate from ACK codes: e.g. BAD_ENCODING is ACK=2, reason=1. */
#define SLIO_REASON_BAD_ENCODING 1U
#define SLIO_REASON_STALE_ID 3U
#define SLIO_REASON_ID_CONFLICT 4U
#define SLIO_REASON_NO_CREDIT 5U
#define SLIO_REASON_NOT_READY 6U
#define SLIO_REASON_CONTEXT_MISMATCH 25U
#define SLIO_FRAME_DATA_OFFSET 160U

struct slio_header {
	__le16 kind, schema;
	__le32 bytes, flags, reserved0;
	__aligned_le64 session_id, epoch, command_id, object_id;
	__le32 object_gen, profile_gen, domain_id, reserved1;
};
struct slio_ref {
	__aligned_le64 id;
	__le32 generation;
	__le16 kind, reserved;
};
/* Recovery-only INFO: zero input except kind/schema/bytes. Snapshot under
 * the device mutex, no MMIO or disposal. command_high covers the retired ordinary
 * command watermark and the retained STOP request identity; start disposal above it (UINT64_MAX fails closed).
 * frames names delivered but unreleased RX frames, even after RESULT ACK.
 * stop names an unconsumed STOP, pending or published. Refresh after draining
 * results: the collector may have published additional obligations meanwhile.
 * flags: bit 0 event pending, bit 1 command pending, bit 2 quarantined.
 * Older drivers reject this kind: recovery must fail closed, never guess IDs. */
struct slio_recovery {
	struct slio_header h;
	__aligned_le64 command_high;
	struct slio_ref frames[2], stop;
	__le32 flags, reserved;
};
/* Frozen 256-byte EVENT, little endian. EVENT implements actions 1, 2, 4. */
struct slio_event {
	struct slio_header h;
	struct slio_ref context_ref, tx_offer_ref, lookahead_offer_ref;
	__aligned_le64 slot_origin_sample, rx_open_sample, rx_close_sample;
	__aligned_le64 tx_target_sample, event_end_sample, submit_by_sample;
	__aligned_le64 hop_start_sample, radio_ready_by_sample, expected_rx_sample, frequency_hz;
	struct slio_ref hop_plan_ref;
	__le16 rx_seed, tx_seed;
	__le32 time_valid;
	__aligned_le64 schedule_gen;
	__le16 action, rx_limit, radio_mode, reserved0;
	__le32 guard_samples, max_rx_age_samples;
	__u8 reserved1[16];
};
enum {
	SLIO_TX_FIRST_RX = 1,
	SLIO_RX_THEN_REPLY = 2,
	SLIO_RX_ONLY = 3,
	SLIO_TX_ONLY = 4
};
enum {
	SLIO_OK = 0,
	SLIO_REJECTED = 1,
	SLIO_CANCELLED = 2,
	SLIO_PARTIAL = 3,
	SLIO_UNKNOWN = 4,
	SLIO_FAILED = 5
};
#define SLIO_REASON_SUBMIT_LATE 7U
#define SLIO_REASON_PREPARE_LATE 8U
#define SLIO_REASON_EVENT_EXPIRED 9U
#define SLIO_REASON_NO_RX 10U
#define SLIO_REASON_STOPPED 21U
#define SLIO_REASON_CLOCK_FAULT 22U
#define SLIO_REASON_IO_FAULT 23U
#define SLIO_REASON_UNKNOWN_OWNERSHIP 24U
#define SLIO_REASON_NONE 0U
#define SLIO_REASON_CRC_FAIL 11U
#define SLIO_REASON_TRUNCATED 12U
#define SLIO_REASON_MIC_FAIL 13U
#define SLIO_REASON_DUPLICATE 14U
#define SLIO_REASON_AGE_EXPIRED 15U
#define SLIO_REASON_SEC_LATE 16U
#define SLIO_REASON_RADIO_LATE 17U
#define SLIO_REASON_RADIO_FAULT 18U
#define SLIO_REASON_CANCEL_BEFORE_START 19U
#define SLIO_REASON_CANCEL_AFTER_START 20U
#define SLIO_REASON_MODE_DENIED 26U
#define SLIO_REASON_COUNTER_EXHAUSTED 27U
enum {
	SLIO_RESULT_ACCEPTANCE = 0,
	SLIO_RESULT_COMMAND = 1,
	SLIO_RESULT_EVENT = 2,
	SLIO_RESULT_RX = 3,
	SLIO_RESULT_FAULT = 4
};
#define SLIO_VALID_ACCEPTED (1U << 0)
#define SLIO_VALID_PREPARED (1U << 1)
#define SLIO_VALID_FIRST (1U << 2)
#define SLIO_VALID_LAST (1U << 3)
#define SLIO_VALID_HEADER_ANCHOR (1U << 4)
#define SLIO_VALID_BODY_ANCHOR (1U << 5)
#define SLIO_VALID_FREQUENCY (1U << 6)
#define SLIO_VALID_SLACK (1U << 7)
#define SLIO_VALID_COUNTERS (1U << 8)
#define SLIO_VALID_LINK_STATE (1U << 9)
#define SLIO_VALID_OWNERSHIP_DONE (1U << 10)
#define SLIO_VALID_CLEANUP_DONE (1U << 11)
#define SLIO_VALID_RF_TAIL_KNOWN (1U << 12)
#define SLIO_VALID_RESTART_ALLOWED (1U << 13)
#define SLIO_VALID_MASK 0x3fffU
/* CRC header/body nibbles and MIC use the same verdict encoding. */
enum {
	SLIO_CHECK_NOT_CHECKED = 0,
	SLIO_CHECK_PENDING = 1,
	SLIO_CHECK_PASS = 2,
	SLIO_CHECK_FAIL = 3,
	SLIO_CHECK_DISQUALIFIED = 4
};
#define SLIO_CRC_STATE(header, body) (((header) & 0xfU) | (((body) & 0xfU) << 4))
#define SLIO_CRC_HEADER(state) ((state) & 0xfU)
#define SLIO_CRC_BODY(state) (((state) >> 4) & 0xfU)
#define SLIO_MIC_NOT_CHECKED SLIO_CHECK_NOT_CHECKED
#define SLIO_MIC_PENDING SLIO_CHECK_PENDING
#define SLIO_MIC_PASS SLIO_CHECK_PASS
#define SLIO_MIC_FAIL SLIO_CHECK_FAIL
#define SLIO_MIC_DISQUALIFIED SLIO_CHECK_DISQUALIFIED
#define SLIO_LINK_SN (1U << 0)
#define SLIO_LINK_NESN (1U << 1)
#define SLIO_LINK_NEW_RX (1U << 2)
#define SLIO_LINK_DUPLICATE (1U << 3)
enum {
	SLIO_PEER_ACK_UNOBSERVED = 0,
	SLIO_PEER_ACK_CONFIRMED = 1,
	SLIO_PEER_ACK_UNCERTAIN = 2
};
enum {
	SLIO_RADIO_UNKNOWN = 0,
	SLIO_RADIO_READY = 1,
	SLIO_RADIO_TIMEOUT = 2,
	SLIO_RADIO_FAULT = 3
};
enum {
	SLIO_PRODUCER_PL = 0,
	SLIO_PRODUCER_DRIVER = 1
};
struct slio_result {
	struct slio_header h;
	__aligned_le64 result_id;
	struct slio_ref context_ref, selected_tx_ref, rx_frame_ref, acked_tx_ref;
	__le16 result_kind, status;
	__le32 reason, valid_flags;
	__u8 crc_state, mic_state, link_bits, peer_ack;
	__aligned_le64 accepted_sample, prepared_sample, first_sample, last_sample;
	__aligned_le64 header_anchor, body_anchor, actual_frequency_hz;
	/* Signed two's-complement s64, carried in a little-endian 64-bit word. */
	__aligned_le64 prepare_slack_samples;
	__aligned_le64 tx_counter, rx_counter;
	__le32 radio_status, loss_count, actual_length, producer;
	__aligned_le64 link_state_seq;
};
enum {
	SLIO_QUIESCE = 1,
	SLIO_CLEAR_SESSION = 2
};
#define SLIO_PARTICIPANT_MODE (1U << 0)
#define SLIO_PARTICIPANT_EVENT (1U << 1)
#define SLIO_PARTICIPANT_PHY (1U << 2)
#define SLIO_PARTICIPANT_LMAC (1U << 3)
#define SLIO_PARTICIPANT_SEC (1U << 4)
#define SLIO_PARTICIPANT_RADIO (1U << 5)
#define SLIO_PARTICIPANT_IO (1U << 6)
#define SLIO_PARTICIPANTS_ALL 0x7fU
#define SLIO_COMPLETION_OWNERSHIP_DONE (1U << 0)
#define SLIO_COMPLETION_CLEANUP_DONE (1U << 1)
#define SLIO_COMPLETION_RF_TAIL_KNOWN (1U << 2)
#define SLIO_COMPLETION_RESTART_ALLOWED (1U << 3)
struct slio_stop {
	struct slio_header h;
	__le32 mode, cause, freeze_ack, drain_ack, clear_ack, participants;
	__le32 completion_flags, fault;
	__aligned_le64 last_accepted_command;
	struct slio_ref last_event;
	__aligned_le64 observed_sample;
};
struct slio_context {
	struct slio_header h;
	__aligned_le64 connection_id, effective_event, last_event;
	struct slio_ref security_ref, radio_ref, calibration_ref;
	__le16 mode, role;
	__le32 phy_profile, rx_lid, tx_lid, rx_crc_init, tx_crc_init;
	__u8 rx_crc, tx_crc, initial_sn, initial_nesn;
	__le16 max_rx_wire, max_tx_wire, max_rx_plain, max_tx_plain;
	__le32 timing_profile, ifs_samples, slot_samples, max_rx_age_samples, context_flags;
};
/* Optional CONTEXT form for the first cleartext A2 owner after a PHY restart.
 * No security reference may be installed or associated with this connection. */
struct slio_context_resume {
	struct slio_context context;
	__aligned_le64 rx_counter, tx_counter;
};
/* SECURE experimental TX_ONLY/RX_ONLY AC2; eligible remains zero pending physical
 * qualification. Automatic encrypted reply timing is not advertised. Keys/IVs
 * are byte arrays in wire order.
 * SECURITY is install/revoke only, never a generic FETCH target. */
#define SLIO_SECURITY_AC2 1U
#define SLIO_SECURITY_NEW_SESSION 1U
struct slio_security {
	struct slio_header h;
	__aligned_le64 connection_id;
	__le32 algorithm, install_flags;
	__u8 rx_key[16], tx_key[16], rx_iv[8], tx_iv[8];
	__aligned_le64 initial_rx_counter, initial_tx_counter;
	__u8 rx_direction, tx_direction, mic_bytes, nonce_bytes;
	__u8 reserved[44];
};
/* Payload follows this fixed prefix. bytes = 160 + storage_bytes;
 * storage_bytes = (data_bytes + 7) & ~7, and every tail byte is zero.
 * No flexible array: this prefix is usable unchanged in both C and C++. */
struct slio_frame {
	struct slio_header h;
	struct slio_ref context_ref, security_ref;
	__le32 data_offset, data_bytes, wire_bytes, storage_bytes;
	__le16 direction, packet_class;
	__le32 representation, a1_type, raw_phy_info;
	__aligned_le64 rx_first_sample, rx_last_sample, segment_id;
	__le32 observation_id, time_valid;
};
struct slio_control {
	struct slio_header h;
	__le32 opcode, op_flags;
	struct slio_ref target;
	__aligned_le64 argument;
};
struct slio_caps {
	struct slio_header h;
	__u8 device_id[16], instance_id[16], build_id[32];
	__le32 implemented[4], eligible[4];
	__le32 max_object_bytes, sample_rate_hz, profile_id;
	__le16 role_mask, mode_mask, max_tx_wire, max_rx_wire, max_tx_plain, max_rx_plain;
	__le16 event_slots, command_results, rx_results, rx_slots;
	__le16 tx_candidates, active_ccm, stop_mailboxes, reserved0;
	/* Valid timing bounds: bits 0..4 = submit/guard/stop/age/future.
	 * These are not binding flags. A nonzero profile_id identifies the
	 * installed binding, with h.session_id/epoch/profile_gen. */
	__le32 bound_valid, submit_budget, min_guard, stop_budget, max_age, max_future;
	__le32 transport_mask, selected_mode, caps_generation, qualification_id;
	__u8 reserved1[16];
};
struct slio_time {
	struct slio_header h;
	__aligned_le64 now_sample, epoch_base;
	__le32 valid_flags, observation_id, calibration_gen, reserved;
};
/* INFO, RETAINED only. Zero input except kind/schema/bytes. now_sample and
 * capacity_drops share one source-domain TIME snapshot; drops saturate at
 * 65535 and count unreserved/discarded RX groups, not RF PER. Reset at source
 * reset, not by reading. results[] names settled unacknowledged RX results;
 * frames[] names delivered unreleased frames. Those CPU ledger views share
 * the device mutex but are NOT sampled on the source TIME edge. Empty refs
 * mean absent. No consume, credit grant, event submission or raw MMIO access.
 * An old driver returns EOPNOTSUPP; no fallback to a guessed counter. */
struct slio_rx_status {
	struct slio_header h;
	struct slio_ref results[2], frames[2];
	__aligned_le64 now_sample;
	__le32 capacity_drops, time_valid;
};
struct slio_reject {
	__aligned_le64 command_id, session_id;
	__le32 reason, error_offset, parsed_mask, reserved;
};
struct slio_xfer {
	__u32 size;
	__u16 abi_major, abi_minor;
	__u32 flags, buffer_bytes;
	__aligned_u64 user_address;
	__u32 returned_bytes, reserved;
};
/* EXPERIMENTAL native-endian side channel, outside frozen object schemas.
 * Seed/info describe the already sealed FRAME; job is the legacy FIRE ID.
 * Bounded synchronous preparation only; no RF action or completion claim. */
#define SLIO_EXPERIMENTAL_PHY_1M 1U
#define SLIO_EXPERIMENTAL_PHY_2M 2U
#define SLIO_PHY_FT1_1M_16M 3U /* FT1 1M A2 at 16 MS/s, bidirectional LMAC */
#define SLIO_EXPERIMENTAL_PHY_4M 4U
#define SLIO_PHY_FT2_2M 0x102U
#define SLIO_PHY_FT2_4M 0x104U
/* SLIO_CAP_EXTENDED_LENGTH: T, encrypted FT2 4M DATA with 16:1 pilots. */
#define SLIO_FT2_TX_MAX_WIRE 1524U
#define SLIO_FT2_TX_MAX_PLAIN (SLIO_FT2_TX_MAX_WIRE - 4U)
#define SLIO_PHY_FT2_2M_PILOT4 0x202U
#define SLIO_PHY_FT2_FACTORY_TX 0x302U
#define SLIO_PHY_FT2_FACTORY_TX_PILOT4 0x402U
struct slio_prepare {
	__aligned_u64 session_id, epoch, frame_id, job;
	__u32 frame_gen, profile_gen, seed, info;
	__u32 reserved[4];
};
/* Experimental native-endian EVENT envelopes. All output and reserved bytes
 * MUST be zero on input. No pointers, compat translation, DMA or mmap.
 * Select mode before BIND; immutable until END_SESSION/close has drained.
 * SUBMIT atomically stages metadata then EVENT. ack=0 means accepted only;
 * ack!=0 carries the hardware reject voucher. Never retry the same event ID.
 * WAIT consumes only after copyout succeeds, terminal is present and hold=0.
 * timeout_ms=0 polls once. A missing terminal or a positive timeout expiry
 * returns -EAGAIN without changing state or consuming anything. The caller
 * bounds the event from event_end; protocol errors/UNKNOWN quarantine.
 * Successful action 2 snapshots executor evidence before consume in this
 * ioctl. Evidence times are absolute; zero anchor/body means not reported,
 * as in pl_io_phy_reply_status. No RETAINED RESULT durability is claimed.
 * No prepared timestamp is exported by EVENT: do not invent v1 prepare slack. */
struct slio_mode {
	__u32 size, mode; /* 0 idle, 3 RETAINED, 4 LMAC RX, 5 bidirectional LMAC */
	__u32 reserved[4];
};
#define SLIO_IO_MODE_RETAINED 3U
/* Experimental LMAC receive-side owner only: requires transport revision 4.
 * RX_ONLY, nonempty plaintext A2 <=255 B; no TX/LMAC_OWNER qualification.
 * Uses RETAINED retained transport and LINK_STATE results; exact duplicates have
 * no FRAME, reason DUPLICATE, and retain the observed body anchor. */
#define SLIO_IO_MODE_LMAC_RX 4U
#define SLIO_IO_MODE_LMAC_BIDIRECTIONAL 5U
/* RETAINED: EVENT_WAIT only attaches non-consuming legacy
 * reply timing; ACK_RESULT consumes the terminal. RX_ONLY has a zero TX
 * reference/target and zero metadata. RX refs use bit 63 of object_id, which
 * is reserved from user TX FRAME IDs while RETAINED is selected.
 * RETAINED lifecycle (collector, poll, retained owner, recovery reopen):
 * - The driver collects published RESULTs in the background while an EVENT,
 *   ordinary command or STOP is open (driver interval, initially 250 us; not
 *   advertised and not a service bound) and settles each identity once. A
 *   FETCH_RESULT/QUERY_COMMAND that finds a settled record returns that same
 *   kernel copy; one that finds none asks the PL once. "Oldest" (target 0)
 *   is the lowest settled result_id. The driver bound and UNKNOWN settlement
 *   run in the collector: after a quarantine FETCH may return -ENODATA until
 *   the driver UNKNOWNs are settled; poll reports them.
 * - poll()/epoll on an RETAINED fd (either node) is level-triggered and has no
 *   side effect: POLLIN|POLLRDNORM while any settled, unacknowledged RESULT
 *   (fault record and driver UNKNOWNs included), an unconsumed published
 *   STOP result or a delivered, unreleased RX FRAME exists; POLLERR while
 *   quarantined (together with POLLIN while something is retrievable);
 *   POLLHUP once the device is detached; 0 while idle. Never PHY_POLL.
 *   Outside RETAINED the former default mask is unchanged.
 * - close() of a bound RETAINED owner neither ends the session nor ACKs, RELEASEs
 *   or cancels anything: after a short bounded quiescing wait the binding,
 *   every unacknowledged result, frame, fault record, STOP state and any
 *   quarantine are retained, with the module and device referenced. Nothing
 *   is transmitted or delivered because of the close.
 * - The next open (either node) of such a retained binding is recovery-only,
 *   on the same session/epoch/profile_gen. Detect it from CAPS right after
 *   open: an ordinary open is never bound, a recovery open reports
 *   nonzero profile_id with h.session_id/epoch/profile_gen of the retained
 *   binding. Allowed: INFO, FETCH (FETCH_RESULT, FETCH_OBJECT, QUERY_COMMAND,
 *   FETCH_STOP), SLE_IO_STOP, EXEC CONTROL ACK_RESULT/RELEASE_OBJECT/
 *   CONSUME_STOP/END_SESSION, and read-only legacy status ioctls. Everything
 *   else (CONTEXT/FRAME/EVENT submission, MODE, BIND, CANCEL, PREPARE,
 *   EVENT_* ioctls, legacy commands) returns -EPERM (legacy RX reads keep
 *   their RETAINED -EOPNOTSUPP). Disposal commands still
 *   need a command_id above the previous owner's (-ESTALE otherwise, with no
 *   effect). The recovery fd stays recovery-only until closed.
 * - END_SESSION (any fd) requires every result acknowledged, every delivered
 *   frame released, no busy STOP and, on a recovery fd, the STOP consumed;
 *   otherwise -EBUSY with nothing changed (-ESHUTDOWN when quarantined). A
 *   proven END_SESSION ends the retention; the next ordinary open gets a
 *   fresh session.
 * RETAINED lifecycle:
 * - SLE_IO_STOP: xfer buffer is one 128 B struct slio_stop request (mode 1/2,
 *   cause, exact bound session/epoch/profile_gen, domain 1, object id/gen and
 *   every result field zero, command_id nonzero = idempotence key). On
 *   success the same buffer receives the 128 B result, returned_bytes=128.
 *   The same bytes again return the retained result without a new STOP;
 *   EFAULT/EINTR never justify a new command_id. -ETIMEDOUT: the driver
 *   bound expired, fault 24 was committed and the driver quarantined.
 * - FETCH_STOP (FETCH, opcode 19): command/object identity zero, target
 *   {id=STOP command_id, generation=1, kind=STOP}, header = STOP identity.
 *   Non-destructive, needs a 128 B buffer, still valid after END_SESSION.
 * - CONSUME_STOP (EXEC, opcode 7, abi_minor 1): returned_bytes=0 receipt.
 *   ACK_RESULT/FETCH_RESULT with a STOP target are -EINVAL.
 * - After a STOP and until END_SESSION, CONTEXT/FRAME/EVENT submissions
 *   return -ESHUTDOWN before any MMIO; CONTROL FETCH/ACK/RELEASE/CANCEL work.
 *   END_SESSION is -EBUSY while a STOP is busy; BIND is -EBUSY until consumed.
 * - A RESULT with producer=1 (SLIO_PRODUCER_DRIVER) is a driver UNKNOWN from
 *   the pre-doorbell ledger: reason 22/23/24, every time/validity field zero.
 *   It is published once; a late PL record for that ID is never shown. */
#define SLIO_PS_RADIO_READY 1U
#define SLIO_PS_CAL_VALID 2U
#define SLIO_PS_RX_ARMED 4U
#define SLIO_REPLY_E 8U
#define SLIO_REPLY_PEER_NESN 16U
struct slio_event_metadata {
	__u32 info, pre;
	__s32 comp;
	__u32 flags, calibration_gen, tail_samples;
	__aligned_u64 epoch_base, calibration_start, calibration_end;
};
struct slio_event_submit {
	__u32 size, flags;
	__u32 reserved[2];
	struct slio_event event;
	struct slio_event_metadata metadata;
	struct slio_reject reject;
	__u32 ack, reserved1;
};
#define SLIO_EVENT_RELEASED 1U
#define SLIO_EVENT_FIRST_VALID 2U
#define SLIO_EVENT_REPLY_VALID 4U
#define SLIO_EVENT_DRIVER_UNKNOWN 8U
struct slio_event_wait {
	__u32 size, timeout_ms; /* 0 poll, 1..100 monotonic wall-clock bound */
	__aligned_u64 session_id, epoch, command_id, event_id;
	__u32 event_gen, profile_gen;
	__u32 status, reason, flags, reserved0;
	__aligned_u64 first_sample, anchor_sample, body_sample;
	__u32 peer_info, reply_flags, reply_code, exec_word;
	__aligned_u64 fire_sample, exec_fire_sample;
	__u32 counts[8], result_count, tail_samples;
	__u32 reserved[6];
};
struct slio_event_cancel {
	__u32 size, flags;
	__aligned_u64 session_id, epoch, command_id, event_id;
	__u32 event_gen, profile_gen;
	struct slio_reject reject;
	__u32 ack, reserved[3];
};
#define SLE_IO_MODE _IOW('S', 0x45, struct slio_mode)
#define SLE_IO_EVENT_SUBMIT _IOWR('S', 0x46, struct slio_event_submit)
#define SLE_IO_EVENT_WAIT _IOWR('S', 0x47, struct slio_event_wait)
#define SLE_IO_EVENT_CANCEL _IOWR('S', 0x48, struct slio_event_cancel)
/* Acceptance-only ioctl, compiled out of release driver/PL. Native-endian
 * metadata like EVENT_WAIT; no mmap or arbitrary MMIO. words is a coherent
 * source snapshot: status, live queue, 4 lane progress, now lo/hi, cut sample,
 * cut epoch, cut base, cut queue, 4 cut progress, cut frame tag, cut length.
 * status: mode[1:0], cut valid[2], copy hold hit[3], hold expired[4],
 * FREEZE[5], cut time valid[6], currently holding[7]. Queue: state[1:0],
 * next copy byte[12:2], retained banks[14:13]. */
struct slio_diagnostic {
	__u32 size,
	        operation; /* 0 query, 1 watch, 2 copy hold, 3 missing drain, 4 disarm, 5 counters */
	__aligned_u64 session_id, epoch;
	__u32 profile_gen, reserved[3];
	__u32 words[22];
	__u32 reply_counts[3], reply_valid; /* fresh source snapshot: ARM/flip/base */
};
#define SLE_IO_DIAGNOSTIC _IOWR('S', 0x49, struct slio_diagnostic)
/* Experimental RADIO, native endian like EVENT_WAIT. The single-appointment
 * probe uses paired slots 0/1 and zero profile arrays. A successful
 * receipt means the pin changed on the requested sample and the fixed guard
 * elapsed. It does not report a measured PLL lock.
 * Query takes size/op=0 only; cancel/ack take size/op and session/epoch/command/
 * profile identity only. Results remain until explicit acknowledgement. */
#define SLIO_FASTLOCK_SETTLE_SAMPLES 16000U
#define SLIO_FASTLOCK_SLOT0_HZ 2426000000ULL
#define SLIO_FASTLOCK_SLOT1_HZ 2434000000ULL
#define SLIO_FASTLOCK_MODE 2U
enum {
	SLIO_RADIO_QUERY,
	SLIO_RADIO_SUBMIT,
	SLIO_RADIO_CANCEL,
	SLIO_RADIO_ACK
};
enum {
	SLIO_RADIO_JOB_IDLE,
	SLIO_RADIO_JOB_QUEUED,
	SLIO_RADIO_JOB_RUNNING,
	SLIO_RADIO_JOB_DONE,
	SLIO_RADIO_JOB_UNKNOWN
};
struct slio_radio {
	__u32 size, operation;
	__aligned_u64 session_id, epoch, command_id, hop_start_sample, deadline_sample;
	__u32 profile_gen, rx_slot, tx_slot, timeout_ms;
	__u8 rx_profile[16], tx_profile[16];
	__u32 state;
	__s32 error;
	__u32 pl_code, completed_words;
	__aligned_u64 first_sample, last_sample;
	__u32 pll_locks, started, reserved[6];
};
/* Batch wire records are independent of the CPU/PL transport. Batch and
 * appointment IDs increase within a binding. event_id is an appointment
 * ID carried in EVENT.hop_plan_ref, separate from EVENT.h.object_id.
 * QUERY/ACK use the RADIO ioctl and retire results in order. */
#define SLIO_RADIO_DEPTH 8U
#define SLIO_RADIO_BATCH_VERSION 1U
struct slio_radio_batch_entry {
	__aligned_le64 event_id, recall_at, ready_by, event_end;
	__le32 slot_gen;
	__u8 slot, rf_channel;
	__le16 reserved;
};
struct slio_radio_batch {
	__le16 version, header_bytes, entry_bytes, count;
	__aligned_le64 session_id, epoch, batch_id, schedule_gen;
	__le32 profile_gen, reserved;
	struct slio_radio_batch_entry entries[SLIO_RADIO_DEPTH];
};
#define SLIO_RADIO_SLOT_BEGIN 0U
#define SLIO_RADIO_SLOT_PUBLISH 1U
#define SLIO_RADIO_SLOT_ABORT 2U
struct slio_radio_slot {
	__u32 size, operation;
	__aligned_u64 session_id, epoch;
	__u32 profile_gen, slot, slot_gen, rf_channel;
};
#define SLE_IO_RADIO_BATCH _IOW('S', 0x4f, struct slio_radio_batch)
#define SLE_IO_RADIO_SLOT _IOW('S', 0x50, struct slio_radio_slot)
/* Nonblocking slot selection on a bound RETAINED fd. QUERY has slot=0.
 * SELECT takes slot 0..7. A successful SELECT may still be pending. */
#define SLIO_SCHEDULE_QUERY 0U
#define SLIO_SCHEDULE_SELECT 1U
#define SLIO_SCHEDULE_PENDING (1U << 0)
#define SLIO_SCHEDULE_REJECTED (1U << 1)
#define SLIO_SCHEDULE_BOUND (1U << 8)
#define SLIO_SCHEDULE_ACTIVE_SLOT(s) (((s) >> 4) & 7U)
#define SLIO_SCHEDULE_TARGET(s) (((s) >> 12) & 15U)
#define SLIO_SCHEDULE_RESIDENT_SECURITY (1U << 30)
#define SLIO_SCHEDULE_SUPPORTED (1U << 31)
struct slio_schedule {
	__u32 size, operation;
	__aligned_u64 session_id, epoch;
	__u32 profile_gen, slot, status, reserved;
};
#define SLE_IO_SCHEDULE _IOWR('S', 0x4b, struct slio_schedule)
#define SLE_IO_RADIO _IOWR('S', 0x4a, struct slio_radio)
#define SLE_IO_PREPARE _IOW('S', 0x44, struct slio_prepare)
#define SLE_IO_INFO _IOWR('S', 0x40, struct slio_xfer)
#define SLE_IO_EXEC _IOWR('S', 0x41, struct slio_xfer)
#define SLE_IO_FETCH _IOWR('S', 0x42, struct slio_xfer)
#define SLE_IO_STOP _IOWR('S', 0x43, struct slio_xfer)

/* Native-endian scalars, byte arrays in register order. Discovery returns
 * EOPNOTSUPP when the bank or this ABI is unavailable. Only the result member
 * of SEC_OP is written to userspace. A completed PL rejection returns zero
 * from ioctl with a nonzero result.code. All unused result bytes are zero.
 * Handles belong to the exclusive open and its current slot binding.
 */
#define SLIO_SEC_ABI 0x00010000U
#define SLIO_SEC_SLOTS 8U
#define SLIO_SEC_CAP_SYMMETRIC (1U << 0)
#define SLIO_SEC_CAP_DHKEY_INGRESS (1U << 1)
#define SLIO_SEC_CAP_P256 (1U << 2)
#define SLIO_SEC_CAP_G2 (1U << 3)
#define SLIO_SEC_CAP_START_HANDOFF (1U << 4)
#define SLIO_SEC_CAP_PLAIN_RESUME (1U << 5)
#define SLIO_SEC_CAP_ASYNC_P256 (1U << 6)
/* KEYGEN/ECDH only. BEGIN returns -EINPROGRESS on acceptance. COLLECT
 * repeats the request with the same binding, returning -EAGAIN until done.
 * STOP cancels outstanding work. Zero operation remains synchronous. */
#define SLIO_SEC_OP_BEGIN 0x100U
#define SLIO_SEC_OP_COLLECT 0x101U
enum {
	SLIO_SEC_LOAD_DHKEY = 0x01, /* Reserved; returns unsupported. */
	SLIO_SEC_CONFIRM = 0x02,
	SLIO_SEC_CHECK = 0x03,
	SLIO_SEC_DERIVE_LTK = 0x04,
	SLIO_SEC_DERIVE_SK = 0x05,
	SLIO_SEC_REVOKE = 0x06,
	SLIO_SEC_SCRUB_ALL = 0x07,
	SLIO_SEC_KEYGEN = 0x10,
	SLIO_SEC_ECDH = 0x11,
};
enum {
	SLIO_SEC_OP_NONCE,
	SLIO_SEC_OP_AUTH,
	SLIO_SEC_OP_NUMERIC
};
enum {
	SLIO_SEC_OK,
	SLIO_SEC_BAD_PARAMETER,
	SLIO_SEC_UNSUPPORTED,
	SLIO_SEC_BAD_HANDLE,
	SLIO_SEC_BAD_STATE,
	SLIO_SEC_MISMATCH,
	SLIO_SEC_BAD_PUBLIC_KEY,
	SLIO_SEC_CRYPTO_FAILED,
	SLIO_SEC_REVOKED,
};
struct slio_sec_caps {
	__u32 abi, capabilities, slots, reserved;
};
struct slio_sec_request {
	__aligned_u64 handle;
	__u32 abi, command, slot, operation, length, reserved;
	/* Command payload per SEC ABI. */
	__u8 input[160];
};
struct slio_sec_result {
	__aligned_u64 handle;
	__u32 code, length;
	/* Only KEYGEN public coordinates or CONFIRM values are returned. */
	__u8 public_output[64];
};
struct slio_sec_op {
	struct slio_sec_request request;
	struct slio_sec_result result;
};
#define SLE_IO_SEC_CAPS _IOR('S', 0x4c, struct slio_sec_caps)
#define SLE_IO_SEC_OP _IOWR('S', 0x4d, struct slio_sec_op)

/* Fixed-clock connected PHY reservation. Native absolute time, in SLIO_TIME samples.
 * ARM, QUERY and CANCEL use the same request identity; check state on success.
 * PROBE returns the hardware ABI version, even before a session is bound. */
#define SLIO_PHY_INSTANT_ABI 0x00010000U
#define SLIO_PHY_INSTANT_PROBE 0U
#define SLIO_PHY_INSTANT_ARM 1U
#define SLIO_PHY_INSTANT_QUERY 2U
#define SLIO_PHY_INSTANT_CANCEL 3U
#define SLIO_PHY_INSTANT_PENDING 1U
#define SLIO_PHY_INSTANT_APPLIED 2U
#define SLIO_PHY_INSTANT_REJECTED 3U
#define SLIO_PHY_INSTANT_EXPIRED 4U
#define SLIO_PHY_INSTANT_CANCELED 5U

struct slio_phy_instant {
	__u32 size, operation, generation, target_profile;
	__aligned_u64 session, epoch, connection, context, security, id;
	__aligned_u64 apply_sample, event_start_sample;
	/* First new EVENT's schedule generation; the old one precedes it by one. */
	__aligned_u64 schedule_gen;
	__u32 context_gen, security_gen;
	/* Output only. APPLIED implies both RX and TX selected active_profile. */
	__u32 state, active_profile, abi_version, reserved;
	__aligned_u64 actual_apply_sample, actual_event_start_sample;
};
#define SLE_IO_PHY_INSTANT _IOWR('S', 0x4e, struct slio_phy_instant)

/* Works with kernel C, userspace C and C++; no native pointer or enum on wire. */
#define SLIO_SIZE(t, n) typedef char slio_size_##t[(sizeof(struct t) == (n)) ? 1 : -1]
SLIO_SIZE(slio_diagnostic, 144);
SLIO_SIZE(slio_radio, 160);
SLIO_SIZE(slio_schedule, 40);
SLIO_SIZE(slio_phy_instant, 128);
#define SLIO_OFFSET(t, f, n)                                                                       \
	typedef char slio_offset_##t##_##f[(__builtin_offsetof(struct t, f) == (n)) ? 1 : -1]
SLIO_SIZE(slio_header, 64);
SLIO_SIZE(slio_ref, 16);
SLIO_SIZE(slio_context, 192);
SLIO_SIZE(slio_context_resume, 208);
SLIO_SIZE(slio_security, 192);
SLIO_OFFSET(slio_security, connection_id, 64);
SLIO_OFFSET(slio_security, algorithm, 72);
SLIO_OFFSET(slio_security, install_flags, 76);
SLIO_OFFSET(slio_security, rx_key, 80);
SLIO_OFFSET(slio_security, tx_key, 96);
SLIO_OFFSET(slio_security, rx_iv, 112);
SLIO_OFFSET(slio_security, tx_iv, 120);
SLIO_OFFSET(slio_security, initial_rx_counter, 128);
SLIO_OFFSET(slio_security, initial_tx_counter, 136);
SLIO_OFFSET(slio_security, rx_direction, 144);
SLIO_OFFSET(slio_security, tx_direction, 145);
SLIO_OFFSET(slio_security, mic_bytes, 146);
SLIO_OFFSET(slio_security, nonce_bytes, 147);
SLIO_OFFSET(slio_security, reserved, 148);
SLIO_SIZE(slio_event, 256);
SLIO_SIZE(slio_result, 256);
SLIO_SIZE(slio_stop, 128);
SLIO_OFFSET(slio_result, h, 0);
SLIO_OFFSET(slio_result, result_id, 64);
SLIO_OFFSET(slio_result, context_ref, 72);
SLIO_OFFSET(slio_result, selected_tx_ref, 88);
SLIO_OFFSET(slio_result, rx_frame_ref, 104);
SLIO_OFFSET(slio_result, acked_tx_ref, 120);
SLIO_OFFSET(slio_result, result_kind, 136);
SLIO_OFFSET(slio_result, status, 138);
SLIO_OFFSET(slio_result, reason, 140);
SLIO_OFFSET(slio_result, valid_flags, 144);
SLIO_OFFSET(slio_result, crc_state, 148);
SLIO_OFFSET(slio_result, mic_state, 149);
SLIO_OFFSET(slio_result, link_bits, 150);
SLIO_OFFSET(slio_result, peer_ack, 151);
SLIO_OFFSET(slio_result, accepted_sample, 152);
SLIO_OFFSET(slio_result, prepared_sample, 160);
SLIO_OFFSET(slio_result, first_sample, 168);
SLIO_OFFSET(slio_result, last_sample, 176);
SLIO_OFFSET(slio_result, header_anchor, 184);
SLIO_OFFSET(slio_result, body_anchor, 192);
SLIO_OFFSET(slio_result, actual_frequency_hz, 200);
SLIO_OFFSET(slio_result, prepare_slack_samples, 208);
SLIO_OFFSET(slio_result, tx_counter, 216);
SLIO_OFFSET(slio_result, rx_counter, 224);
SLIO_OFFSET(slio_result, radio_status, 232);
SLIO_OFFSET(slio_result, loss_count, 236);
SLIO_OFFSET(slio_result, actual_length, 240);
SLIO_OFFSET(slio_result, producer, 244);
SLIO_OFFSET(slio_result, link_state_seq, 248);
SLIO_OFFSET(slio_stop, h, 0);
SLIO_OFFSET(slio_stop, mode, 64);
SLIO_OFFSET(slio_stop, cause, 68);
SLIO_OFFSET(slio_stop, freeze_ack, 72);
SLIO_OFFSET(slio_stop, drain_ack, 76);
SLIO_OFFSET(slio_stop, clear_ack, 80);
SLIO_OFFSET(slio_stop, participants, 84);
SLIO_OFFSET(slio_stop, completion_flags, 88);
SLIO_OFFSET(slio_stop, fault, 92);
SLIO_OFFSET(slio_stop, last_accepted_command, 96);
SLIO_OFFSET(slio_stop, last_event, 104);
SLIO_OFFSET(slio_stop, observed_sample, 120);
SLIO_SIZE(slio_mode, 24);
SLIO_SIZE(slio_event_metadata, 48);
SLIO_SIZE(slio_event_submit, 360);
SLIO_SIZE(slio_event_wait, 184);
SLIO_SIZE(slio_event_cancel, 96);
SLIO_OFFSET(slio_event, slot_origin_sample, 112);
SLIO_OFFSET(slio_event, schedule_gen, 216);
SLIO_OFFSET(slio_event, action, 224);
SLIO_OFFSET(slio_event, reserved1, 240);
SLIO_OFFSET(slio_event_submit, event, 16);
SLIO_OFFSET(slio_event_submit, metadata, 272);
SLIO_OFFSET(slio_event_wait, first_sample, 64);
SLIO_SIZE(slio_frame, 160);
SLIO_SIZE(slio_control, 96);
SLIO_SIZE(slio_caps, 256);
SLIO_SIZE(slio_time, 96);
SLIO_SIZE(slio_rx_status, 144);
SLIO_OFFSET(slio_rx_status, results, 64);
SLIO_OFFSET(slio_rx_status, frames, 96);
SLIO_OFFSET(slio_rx_status, now_sample, 128);
SLIO_OFFSET(slio_rx_status, capacity_drops, 136);
SLIO_SIZE(slio_reject, 32);
SLIO_SIZE(slio_xfer, 32);
SLIO_SIZE(slio_prepare, 64);
SLIO_OFFSET(slio_header, kind, 0);
SLIO_OFFSET(slio_header, schema, 2);
SLIO_OFFSET(slio_header, bytes, 4);
SLIO_OFFSET(slio_header, flags, 8);
SLIO_OFFSET(slio_header, reserved0, 12);
SLIO_OFFSET(slio_header, session_id, 16);
SLIO_OFFSET(slio_header, epoch, 24);
SLIO_OFFSET(slio_header, command_id, 32);
SLIO_OFFSET(slio_header, object_id, 40);
SLIO_OFFSET(slio_header, object_gen, 48);
SLIO_OFFSET(slio_header, profile_gen, 52);
SLIO_OFFSET(slio_header, domain_id, 56);
SLIO_OFFSET(slio_header, reserved1, 60);
SLIO_OFFSET(slio_ref, id, 0);
SLIO_OFFSET(slio_ref, generation, 8);
SLIO_OFFSET(slio_ref, kind, 12);
SLIO_OFFSET(slio_ref, reserved, 14);
SLIO_OFFSET(slio_context, connection_id, 64);
SLIO_OFFSET(slio_context, effective_event, 72);
SLIO_OFFSET(slio_context, last_event, 80);
SLIO_OFFSET(slio_context, security_ref, 88);
SLIO_OFFSET(slio_context, radio_ref, 104);
SLIO_OFFSET(slio_context, calibration_ref, 120);
SLIO_OFFSET(slio_context, mode, 136);
SLIO_OFFSET(slio_context, phy_profile, 140);
SLIO_OFFSET(slio_context, rx_lid, 144);
SLIO_OFFSET(slio_context, tx_crc_init, 156);
SLIO_OFFSET(slio_context, rx_crc, 160);
SLIO_OFFSET(slio_context, initial_nesn, 163);
SLIO_OFFSET(slio_context, max_rx_wire, 164);
SLIO_OFFSET(slio_context, max_tx_plain, 170);
SLIO_OFFSET(slio_context, timing_profile, 172);
SLIO_OFFSET(slio_context, context_flags, 188);
SLIO_OFFSET(slio_frame, context_ref, 64);
SLIO_OFFSET(slio_frame, security_ref, 80);
SLIO_OFFSET(slio_frame, data_offset, 96);
SLIO_OFFSET(slio_frame, storage_bytes, 108);
SLIO_OFFSET(slio_frame, direction, 112);
SLIO_OFFSET(slio_frame, packet_class, 114);
SLIO_OFFSET(slio_frame, representation, 116);
SLIO_OFFSET(slio_frame, raw_phy_info, 124);
SLIO_OFFSET(slio_frame, rx_first_sample, 128);
SLIO_OFFSET(slio_frame, segment_id, 144);
SLIO_OFFSET(slio_frame, observation_id, 152);
SLIO_OFFSET(slio_control, opcode, 64);
SLIO_OFFSET(slio_control, op_flags, 68);
SLIO_OFFSET(slio_control, target, 72);
SLIO_OFFSET(slio_control, argument, 88);
SLIO_OFFSET(slio_caps, device_id, 64);
SLIO_OFFSET(slio_caps, instance_id, 80);
SLIO_OFFSET(slio_caps, build_id, 96);
SLIO_OFFSET(slio_caps, implemented, 128);
SLIO_OFFSET(slio_caps, eligible, 144);
SLIO_OFFSET(slio_caps, max_object_bytes, 160);
SLIO_OFFSET(slio_caps, role_mask, 172);
SLIO_OFFSET(slio_caps, event_slots, 184);
SLIO_OFFSET(slio_caps, bound_valid, 200);
SLIO_OFFSET(slio_caps, transport_mask, 224);
SLIO_OFFSET(slio_caps, reserved1, 240);
SLIO_OFFSET(slio_time, now_sample, 64);
SLIO_OFFSET(slio_time, valid_flags, 80);
SLIO_OFFSET(slio_time, reserved, 92);
SLIO_OFFSET(slio_reject, reason, 16);
SLIO_OFFSET(slio_xfer, abi_major, 4);
SLIO_OFFSET(slio_xfer, flags, 8);
SLIO_OFFSET(slio_xfer, user_address, 16);
SLIO_OFFSET(slio_xfer, returned_bytes, 24);
SLIO_OFFSET(slio_radio, rx_profile, 64);
SLIO_OFFSET(slio_radio, state, 96);
SLIO_OFFSET(slio_radio, first_sample, 112);
SLIO_OFFSET(slio_radio_batch, entries, 48);
SLIO_OFFSET(slio_radio_batch_entry, slot_gen, 32);
#undef SLIO_SIZE
#undef SLIO_OFFSET
#endif
