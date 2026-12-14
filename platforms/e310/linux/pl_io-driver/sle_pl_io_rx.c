// SPDX-License-Identifier: GPL-2.0-only
/* Exclusive PHY control and snapshot owner. Unknown STOP fences quarantine the binding. */
#include <linux/capability.h>
#include <linux/cred.h>
#include <linux/clk.h>
#include <linux/err.h>
#include <linux/dma-mapping.h>
#include <linux/fs.h>
#include <linux/hrtimer.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/math64.h>
#include <linux/poll.h>
#include <linux/ktime.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/version.h>
#include <linux/wait.h>
#include <linux/workqueue.h>
#include "pl_io_control.h"
#include "pl_io_phy_tx_regs.h"
#include "sle_io_uapi.h"

#define PL_IO_STOP_TIMEOUT_US 1000000U
#define PL_IO_MAX_FAST_SPIN_US 100U

static char *irq_mode = "hybrid";
module_param(irq_mode, charp, 0444);
MODULE_PARM_DESC(irq_mode, "Completion mode: hybrid, irq or poll");
static int io_irq, ctrl_irq;
/* 0444 protects sysfs. Also reject overrides passed to insmod. */
static int reject_irq_override(const char *value, const struct kernel_param *kp)
{
	return -EPERM;
}
static const struct kernel_param_ops active_irq_ops = {
        .set = reject_irq_override,
        .get = param_get_int,
};
module_param_cb(io_irq, &active_irq_ops, &io_irq, 0444);
__MODULE_PARM_TYPE(io_irq, "int");
MODULE_PARM_DESC(io_irq, "Active Linux I/O IRQ, zero when polling");
module_param_cb(ctrl_irq, &active_irq_ops, &ctrl_irq, 0444);
__MODULE_PARM_TYPE(ctrl_irq, "int");
MODULE_PARM_DESC(ctrl_irq, "Active Linux control IRQ, zero when polling");
static unsigned int fast_spin_us = 10;
module_param(fast_spin_us, uint, 0644);
MODULE_PARM_DESC(fast_spin_us, "Hybrid short-command spin in microseconds (maximum 100)");

static unsigned int irq_coal_count = 1;
module_param(irq_coal_count, uint, 0644);
MODULE_PARM_DESC(irq_coal_count, "DMA completion IRQ count (1..32)");
static unsigned int irq_coal_us;
module_param(irq_coal_us, uint, 0644);
MODULE_PARM_DESC(irq_coal_us, "DMA completion IRQ timeout (0..1000 microseconds)");

struct slio_slot {
	u64 id;
	u32 gen, bytes, packet_class, a1_type;
	bool sealed, plain_security_start;
};
struct slio_link {
	bool rx_no_pilot;
	struct slio_context context;
	struct slio_ref security_ref;
	u64 security_connection;
	struct slio_slot slots[3];
};
enum pl_io_owner {
	PL_IO_CPU,
	PL_IO_QUARANTINED = 3
};

/* Retired raw ioctl encoding, retained to reject it explicitly. */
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
/* Ordinary FT2: omit RX data pilots, keep the TX pilot mode. */
#define PL_IO_PHY_FT2_RX_NO_PILOT (1U << 14)
#define PL_IO_PHY_FT2_RX_NO_PILOT_CAPABLE (1U << 14)
#define PL_IO_PHY_FT2_RX_MCS8_CAPABLE (1U << 13)
#define PL_IO_PHY_RECONFIG_CAPABLE (1U << 12)
#define HC_CMD_PHY_RECONFIG 13
#define PL_IO_PHY_LINK_CONNECT 1U
#define PL_IO_PHY_LINK_CRC32 2U
/* 16 MS/s, 8 or 4 samples/symbol. ACTIVE selects the retained A2 link. */
#define PL_IO_PHY_RX_2M (1U << 8)
#define PL_IO_PHY_RX_4M (2U << 8)
#define PL_IO_PHY_ACCESS_16M (3U << 8)         /* 1M A1 TX/RX against raw 16 MHz ADC time */
#define PL_IO_PHY_ACCESS_16M_CAPABLE (1U << 6) /* HEALTH.mailbox */
#define PL_IO_PHY_RX_FACTORY (4U << 8)         /* passive FT1 factory; rate 0 uses 4 MS/s */
#define PL_IO_PHY_FACTORY_1M_CAPABLE (1U << 9) /* HEALTH.mailbox */
#define PL_IO_PHY_FT2_CONNECT (4U << 8)        /* ordinary A2, requires ACTIVE */
/* Extended active FT2 modes share the 16 MS/s clock and 2 Msym/s PHY. */
#define PL_IO_PHY_FT2_PILOT4 (5U << 8)
#define PL_IO_PHY_FT2_FACTORY_TX (6U << 8)
#define PL_IO_PHY_FT2_FACTORY_TX_PILOT4 (7U << 8)
#define PL_IO_PHY_FT2_RATE_1M (1U << 12)
#define PL_IO_PHY_FT2_RATE_4M (2U << 12)
#define PL_IO_PHY_FT2_RATE_MASK (3U << 12)
#define PL_IO_PHY_FT2_MULTIRATE_CAPABLE (1U << 11)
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
#include "pl_io_phy_tx.h"

struct slio_radio_reservation {
	struct slio_radio request;
	u64 frequency_hz, schedule_gen, event_end;
	bool claimed;
};

struct slio_radio_resident {
	u32 generation;
	u8 rf_channel;
	bool valid, loading;
};

struct pl_io_rx {
	void *dma_cpu;
	dma_addr_t dma_phys;
	u32 dma_sq_tail, dma_cq_tail, dma_cq_phase, dma_rx_tail;
	u32 dma_wait_seq, dma_ack_code, dma_ack_reason;
	__le32 dma_time_words[10];
	u16 dma_tx_slot_bitmap;
	int dma_wait_slot;
	bool dma_active, dma_ever_enabled, dma_stop_proven;
	bool dma_waiting, dma_wait_time, dma_wait_done, dma_wait_event;
	void __iomem *io;
	struct resource *io_res;
	struct miscdevice io_misc;
	u64 io_session;
	u32 io_token, io_command_token, io_profile_gen;
	u64 io_epoch, io_command, io_object_high[3];
	bool io_schedule_inflight, io_transport, io_requires_transport;
	u32 io_transport_revision;
	bool io_bound, io_retained_transport, io_rx_lmac, io_tx_lmac, io_ccm;
	u32 io_mode, io_event_action;
	u64 io_event_high, io_event_id, io_event_command, io_event_schedule;
	bool io_event_pending;
	struct slio_reject io_reject;
	struct slio_phy_instant io_phy_instant;
	struct slio_radio_reservation io_radio[SLIO_RADIO_DEPTH];
	struct slio_radio_resident io_radio_slots[8];
	u8 io_radio_head, io_radio_count;
	bool io_radio_fault;
	u32 io_radio_token;
	u64 io_radio_high, io_radio_batch;
	bool io_phy_first_event;
	struct slio_link io_links[8];
	struct {
		u64 token, pl_handle, session;
		__le64 epoch, connection, context;
		__le32 profile, generation;
	} io_sec_slots[SLIO_SEC_SLOTS];
	u64 io_sec_next_token;
	u32 io_sec_tag;
	struct {
		u32 tag, slot, command;
		u64 session;
		__le64 epoch, connection, context;
		__le32 profile, generation;
	} io_sec_job;
	bool io_sec_declared;
	struct slio_ref io_retained_security_ref;
	u8 io_active_link;
	bool io_resident_capable, io_resident_session;
	/* One RETAINED EVENT, including its two independent physical observations.
	 * Serialized by mutex, shared by the ioctls and the lifecycle collector. */
	struct slio_header io_retained_identity;
	struct slio_result io_retained_results[3];
	struct slio_ref io_retained_frames[2];
	u64 io_retained_next, io_retained_ids[3], io_retained_frame_next;
	struct slio_result io_retained_command_result, io_retained_fault_result;
	struct slio_header io_retained_command_identity;
	struct slio_ref io_retained_command_context;
	u64 io_retained_command_id;
	bool io_retained_command_pending, io_retained_command_fetched, io_retained_fault_fetched,
	        io_retained_fault_acked;
	u8 io_retained_fetched, io_retained_acked, io_retained_frame_live, io_retained_frame_seen;
	/* Single settler ledger and STOP mailbox owner (pl_io_core.h), device
	 * lifetime: survives unbind/close so an unconsumed STOP stays visible. */
	struct slio_retained_state *io_retained_state;
	wait_queue_head_t io_wait;
	u32 io_wait_seq;
	wait_queue_head_t io_cmd_wait, io_sec_wait, io_instant_wait, io_fastlock_wait, io_stop_wait;
	wait_queue_head_t ctrl_wait;
	/* Hardirq never takes mutex. io_irq_lock serializes IRQ MMIO and mask changes. */
	spinlock_t io_irq_lock;
	u32 io_irq_mask, io_irq_blocked;
	int io_irq, ctrl_irq;
	bool io_irq_enabled, ctrl_irq_enabled, irq_hybrid;
	struct hrtimer io_collect_timer;
	struct delayed_work io_collect_watchdog;
	struct work_struct io_collect_work;
	bool io_registered;
	struct device *dev;
	bool ft2_link;
	bool production_rx; /* DT sle,production-rx: no RX DMA master exists. */
	struct resource *control_res;
	bool production_tx;
	u32 phy_seed, phy_crc_init; /* Accepted PHY configuration, not live registers. */
	u32 phy_link, phy_lid;      /* Accepted RX link context (PL_IO_PHY_LINK_*, LID). */
	void __iomem *control;
	struct clk *clk;
	struct miscdevice misc;
	struct mutex mutex;
	spinlock_t lock;
	struct {
		u32 owner, source_status;
	} info;
	struct pl_io_epoch_info epoch_info;
	bool opened, detached, orphan_pin, misc_registered;
	bool stop_proven;
	bool phy_started, phy_cache_valid;
	u64 iq_armed_epoch, iq_target; /* Accepted ARM identity; never a ready cache. */
	struct pl_io_phy_frame2 phy_cache;
	u64 source_epoch;
	u32 control_sequence;
};
static_assert(sizeof(struct pl_io_phy_start) == 16, "PHY start ABI");
static_assert(
        sizeof(struct pl_io_phy_frame2) == HC_PHY_LAST + 4 - HC_PHY_FRAME, "PHY frame window ABI");
static_assert(sizeof(struct pl_io_phy_frame) == 352, "legacy PHY ABI");
static_assert(offsetof(struct pl_io_phy_frame, payload) == 96, "legacy PHY payload offset");
static_assert(offsetof(struct pl_io_phy_frame2, payload) == 96, "PHY2 payload offset");
static_assert(sizeof(struct pl_io_phy_frame2) == 2144, "PHY2 ABI");
static_assert(PL_IO_PHY_READ == 0x8160488bUL, "legacy PHY ioctl");
static_assert(PL_IO_PHY_READ2 == 0x88604895UL, "PHY2 ioctl");
static_assert(PL_IO_PHY_POLL == 0x88604896UL, "PHY poll ioctl");
static_assert(sizeof(struct pl_io_phy_diag_record) == 64, "PHY diagnostic record ABI");
static_assert(sizeof(struct pl_io_phy_diag) == 320, "PHY diagnostic ABI");
static_assert(offsetof(struct pl_io_phy_diag, records) == 64, "PHY diagnostic header ABI");
static_assert(offsetof(struct pl_io_phy_diag, lid) == 48, "PHY diagnostic link ABI");
static_assert(
        sizeof(struct pl_io_phy_diag) == HC_PHY_DIAG_LAST + 4 - HC_PHY_DIAG_BASE,
        "PHY diagnostic window ABI");
static_assert(PL_IO_PHY_DIAG == 0x81404897UL, "PHY diagnostic ioctl");
static_assert(sizeof(struct pl_io_phy_bits_ext) == 16, "PHY bits extension ABI");
static_assert(sizeof(struct pl_io_phy_diag_bits) == 8576, "PHY bits ABI");
static_assert(__alignof__(struct pl_io_phy_diag_bits) == 8, "PHY bits alignment");
static_assert(offsetof(struct pl_io_phy_diag_bits, bits) == 320, "PHY bits offset");
static_assert(offsetof(struct pl_io_phy_diag_bits, payload) == 384, "PHY bits payload");
static_assert(
        offsetof(struct pl_io_phy_diag_bits, payload) == HC_PHY_BITS_LAST + 4 - HC_PHY_DIAG_BASE,
        "PHY bits held window");
static_assert(PL_IO_PHY_DIAG_BITS == 0xa1804898UL, "PHY bits ioctl");

static_assert(sizeof(struct pl_io_phy_iq_arm) == 16, "IQ ARM ABI");
static_assert(sizeof(struct pl_io_phy_iq_info) == 64, "IQ INFO ABI");
static_assert(sizeof(struct pl_io_phy_iq_chunk) == 1040, "IQ READ ABI");
static_assert(offsetof(struct pl_io_phy_iq_info, target) == 48, "IQ target ABI");
static_assert(offsetof(struct pl_io_phy_iq_chunk, iq) == 16, "IQ data ABI");
static_assert(PL_IO_PHY_IQ_ARM == 0x40104899UL, "IQ ARM ioctl");
static_assert(PL_IO_PHY_IQ_INFO == 0x8040489aUL, "IQ INFO ioctl");
static_assert(PL_IO_PHY_IQ_READ == 0xc410489bUL, "IQ READ ioctl");

static_assert(sizeof(struct pl_io_phy_tx_load) == 2088, "TX load ABI");
static_assert(offsetof(struct pl_io_phy_tx_load, payload) == 40, "TX payload ABI");
static_assert(sizeof(struct pl_io_phy_tx_fire) == 16, "TX fire ABI");
static_assert(sizeof(struct pl_io_phy_tx_status) == 96, "TX status ABI");
static_assert(sizeof(struct pl_io_phy_start2) == 32, "PHY start2 ABI");
static_assert(sizeof(struct pl_io_phy_tx_gate) == 16, "TX gate ABI");
static_assert(sizeof(struct pl_io_phy_reply_arm) == 56, "reply arm ABI");
static_assert(sizeof(struct pl_io_phy_reply_status) == 128, "reply status ABI");

/* Mailbox operations publish coherent snapshots under rx->mutex. */
static u32 pl_io_control_read(struct pl_io_rx *rx, u32 reg)
{
	return readl(rx->control + reg);
}

static void pl_io_control_write(struct pl_io_rx *rx, u32 reg, u32 value)
{
	writel(value, rx->control + reg);
}

static irqreturn_t pl_io_control_irq(int irq, void *data)
{
	struct pl_io_rx *rx = data;
	u32 pending;

	spin_lock(&rx->io_irq_lock);
	pending = pl_io_control_read(rx, HC_IRQ_STATUS) & 1;
	if (pending) {
		pl_io_control_write(rx, HC_IRQ_CLEAR, pending);
		pl_io_control_read(rx, HC_IRQ_STATUS);
	}
	spin_unlock(&rx->io_irq_lock);
	if (!pending)
		return IRQ_NONE;
	wake_up(&rx->ctrl_wait);
	return IRQ_HANDLED;
}

static void pl_io_control_irq_mask(struct pl_io_rx *rx, u32 mask)
{
	unsigned long flags;

	spin_lock_irqsave(&rx->io_irq_lock, flags);
	pl_io_control_write(rx, HC_IRQ_MASK, mask);
	pl_io_control_read(rx, HC_IRQ_MASK);
	spin_unlock_irqrestore(&rx->io_irq_lock, flags);
}

static bool pl_io_spin_ack(void __iomem *reg, u32 mask, u32 expected)
{
	unsigned int limit = min(READ_ONCE(fast_spin_us), PL_IO_MAX_FAST_SPIN_US);
	u64 deadline;

	if (!limit)
		return false;
	deadline = ktime_get_ns() + (u64)limit * NSEC_PER_USEC;
	do {
		if ((readl(reg) & mask) == expected)
			return true;
		cpu_relax();
	} while (ktime_get_ns() < deadline);
	return false;
}

static int pl_io_control_command(struct pl_io_rx *rx, u32 opcode)
{
	u32 ack, command;
	int ret;

	if (rx->control_sequence == HC_SEQUENCE_MAX)
		return -EOVERFLOW;
	if (pl_io_control_read(rx, HC_BUSY) & 1)
		return -EBUSY;
	command = ++rx->control_sequence << 8;
	if (rx->ctrl_irq_enabled) {
		unsigned long flags;

		spin_lock_irqsave(&rx->io_irq_lock, flags);
		pl_io_control_write(rx, HC_IRQ_CLEAR, 1);
		if (!rx->irq_hybrid)
			pl_io_control_write(rx, HC_IRQ_MASK, 1);
		pl_io_control_write(rx, HC_COMMAND, command | opcode);
		spin_unlock_irqrestore(&rx->io_irq_lock, flags);
		ret = 0;
		if (rx->irq_hybrid && pl_io_spin_ack(rx->control + HC_ACK, ~0xffU, command)) {
			ack = pl_io_control_read(rx, HC_ACK);
		} else {
			/* The old latch was cleared before issue. Keep this command's
			 * latch intact while switching from the spin to interrupt. */
			if (rx->irq_hybrid)
				pl_io_control_irq_mask(rx, 1);
			if (!wait_event_timeout(
			            rx->ctrl_wait,
			            ((ack = pl_io_control_read(rx, HC_ACK)) & ~0xffU) == command,
			            usecs_to_jiffies(PL_IO_STOP_TIMEOUT_US)))
				ret = -ETIMEDOUT;
			pl_io_control_irq_mask(rx, 0);
		}
	} else {
		pl_io_control_write(rx, HC_COMMAND, command | opcode);
		ret = read_poll_timeout(
		        pl_io_control_read, ack, (ack >> 8) == rx->control_sequence, 10,
		        PL_IO_STOP_TIMEOUT_US, false, rx, HC_ACK);
	}
	if (ret || (pl_io_control_read(rx, HC_BUSY) & 1) || (ack & 255))
		return ret ? ret : -EIO;
	rx->info.source_status = pl_io_control_read(rx, HC_STATUS);
	return 0;
}

#define SLIO_IRQ_LEVEL (SLIO_IRQ_RESULT | SLIO_IRQ_STOP | SLIO_IRQ_FAULT)
#define SLIO_IRQ_LATCHED                                                                           \
	(SLIO_IRQ_CMD_DONE | SLIO_IRQ_TIME_DONE | SLIO_IRQ_SEC_DONE | SLIO_IRQ_PHY_INSTANT |       \
	 SLIO_IRQ_FASTLOCK)

/* Caller holds io_irq_lock. Readback orders mask changes before returning to the GIC. */
static void slio_irq_set_mask(struct pl_io_rx *rx, u32 mask)
{
	if (mask == rx->io_irq_mask)
		return;
	rx->io_irq_mask = mask;
	writel(mask, rx->io + SLIO_REG_IRQ_MASK);
	readl(rx->io + SLIO_REG_IRQ_MASK);
}

static void slio_irq_update_mask(struct pl_io_rx *rx, u32 clear, u32 set)
{
	unsigned long flags;

	spin_lock_irqsave(&rx->io_irq_lock, flags);
	slio_irq_set_mask(rx, (rx->io_irq_mask & ~clear) | set);
	spin_unlock_irqrestore(&rx->io_irq_lock, flags);
}

static void slio_irq_issue(struct pl_io_rx *rx, u32 source, u32 reg, u32 value)
{
	unsigned long flags;

	if (!rx->io_irq_enabled) {
		writel(value, rx->io + reg);
		return;
	}
	spin_lock_irqsave(&rx->io_irq_lock, flags);
	writel(source, rx->io + SLIO_REG_IRQ_CLEAR);
	if (!rx->irq_hybrid || !(source & (SLIO_IRQ_CMD_DONE | SLIO_IRQ_TIME_DONE)))
		slio_irq_set_mask(rx, rx->io_irq_mask | source);
	writel(value, rx->io + reg);
	spin_unlock_irqrestore(&rx->io_irq_lock, flags);
}

#define slio_wait_mmio(rx, queue, reg, value, done, timeout_us)                                    \
	((rx)->io_irq_enabled                                                                      \
	         ? (wait_event_timeout(                                                            \
	                    (rx)->queue, (((value) = readl((rx)->io + (reg))), (done)),            \
	                    usecs_to_jiffies(timeout_us))                                          \
			    ? 0                                                                    \
			    : -ETIMEDOUT)                                                          \
		 : readl_poll_timeout((rx)->io + (reg), value, done, 10, timeout_us))

static int slio_wait_short(struct pl_io_rx *rx, u32 source, u32 reg, u32 token, u32 timeout_us)
{
	u32 ack;
	int ret;

	if (rx->io_irq_enabled && rx->irq_hybrid) {
		if (pl_io_spin_ack(rx->io + reg, U32_MAX, token))
			return 0;
		/* The completion latch is safe to unmask even if ACK just changed. */
		slio_irq_update_mask(rx, 0, source);
	}
	ret = slio_wait_mmio(rx, io_cmd_wait, reg, ack, ack == token, timeout_us);
	if (rx->io_irq_enabled)
		slio_irq_update_mask(rx, source, 0);
	return ret;
}

static void slio_irq_arm_stop(struct pl_io_rx *rx)
{
	if (rx->io_irq_enabled)
		slio_irq_update_mask(rx, 0, SLIO_IRQ_STOP);
}

static irqreturn_t slio_irq(int irq, void *data)
{
	struct pl_io_rx *rx = data;
	u32 pending, level, latched;

	spin_lock(&rx->io_irq_lock);
	pending = readl(rx->io + SLIO_REG_IRQ_PENDING);
	level = pending & SLIO_IRQ_LEVEL;
	latched = pending & SLIO_IRQ_LATCHED;
	if (latched)
		writel(latched, rx->io + SLIO_REG_IRQ_CLEAR);
	if (level) {
		rx->io_irq_blocked |= level;
		slio_irq_set_mask(rx, rx->io_irq_mask & ~level);
	} else if (latched) {
		readl(rx->io + SLIO_REG_IRQ_PENDING);
	}
	spin_unlock(&rx->io_irq_lock);

	if (!pending)
		return IRQ_NONE;
	if ((latched & (SLIO_IRQ_CMD_DONE | SLIO_IRQ_TIME_DONE)) ||
	    (level & (SLIO_IRQ_RESULT | SLIO_IRQ_FAULT)))
		wake_up(&rx->io_cmd_wait);
	if (latched & SLIO_IRQ_SEC_DONE)
		wake_up(&rx->io_sec_wait);
	if (latched & SLIO_IRQ_PHY_INSTANT)
		wake_up(&rx->io_instant_wait);
	if (latched & SLIO_IRQ_FASTLOCK)
		wake_up(&rx->io_fastlock_wait);
	/* A synchronous STOP holds mutex while waiting for this level. */
	if (level & SLIO_IRQ_STOP)
		wake_up(&rx->io_stop_wait);
	if (level)
		queue_work(system_highpri_wq, &rx->io_collect_work);
	return IRQ_HANDLED;
}

static int pl_io_phy_command(struct pl_io_rx *rx, u32 opcode);

/* Caller holds mutex. This intentionally accepts idle/STOP snapshots.
 * Success consumes no ledger entry. Unknown completion in an active PHY
 * session uses the same isolation as frame commands; no cached publication
 * or fresh STOP command can bypass that unknown transaction. */
static int pl_io_observe_locked(struct pl_io_rx *rx, struct pl_io_observation *out)
{
	unsigned long flags;
	int ret;

	memset(out, 0, sizeof(*out));
	spin_lock_irqsave(&rx->lock, flags);
	ret = rx->detached || rx->info.owner == PL_IO_QUARANTINED ? -ESHUTDOWN : 0;
	spin_unlock_irqrestore(&rx->lock, flags);
	if (ret)
		return ret;
	/* A read-only diagnostic must not exhaust STOP/FLUSH/close capacity. */
	if (rx->control_sequence >= HC_SEQUENCE_MAX - PL_IO_OBSERVE_RESERVE)
		return -EOVERFLOW;
	ret = rx->phy_started ? pl_io_phy_command(rx, HC_SNAPSHOT)
	                      : pl_io_control_command(rx, HC_SNAPSHOT);
	if (ret)
		return ret; /* Never return a stale bundle after timeout/error ACK. */
	spin_lock_irqsave(&rx->lock, flags);
	ret = rx->info.owner == PL_IO_QUARANTINED ? -ESHUTDOWN : 0;
	spin_unlock_irqrestore(&rx->lock, flags);
	if (ret)
		return ret;
	out->version = PL_IO_OBSERVATION_VERSION;
	out->control_sequence = rx->control_sequence;
	out->source_state = pl_io_control_read(rx, HC_STATUS);
	out->monitors = pl_io_control_read(rx, HC_MONITORS);
	out->observation_flags = pl_io_control_read(rx, HC_OBS_FLAGS);
	out->prepack_pair_observations = pl_io_control_read(rx, HC_OBS_PAIRS_LO) |
	                                 (u64)pl_io_control_read(rx, HC_OBS_PAIRS_HI) << 32;
	out->source_clock_observations = pl_io_control_read(rx, HC_OBS_CLOCKS_LO) |
	                                 (u64)pl_io_control_read(rx, HC_OBS_CLOCKS_HI) << 32;
	return 0;
}

static int pl_io_source_snapshot(struct pl_io_rx *rx)
{
	u64 epoch;
	int ret = pl_io_control_command(rx, HC_SNAPSHOT);

	if (ret)
		return ret;
	epoch = pl_io_control_read(rx, HC_CURRENT_LO) | (u64)pl_io_control_read(rx, HC_CURRENT_HI)
	                                                        << 32;
	if ((rx->info.source_status &
	     (HC_EPOCH_VALID | HC_PROFILE | HC_ALIGNED | HC_ANCHORED | HC_FAULT)) !=
	            (HC_EPOCH_VALID | HC_PROFILE | HC_ALIGNED | HC_ANCHORED) ||
	    epoch != rx->source_epoch || (pl_io_control_read(rx, HC_MONITORS) & 0x3fU) != 3U)
		return -ESTALE;
	return 0;
}

/* Caller holds mutex; all registers below belong to one SNAPSHOT ACK. */
static int pl_io_epoch_capture(struct pl_io_rx *rx)
{
	u64 base, pairs, samples;
	int ret = pl_io_source_snapshot(rx);
	if (ret)
		return ret;
	base = pl_io_control_read(rx, HC_ANCHOR_LO) | (u64)pl_io_control_read(rx, HC_ANCHOR_HI)
	                                                      << 32;
	pairs = pl_io_control_read(rx, HC_OBS_PAIRS_LO) |
	        (u64)pl_io_control_read(rx, HC_OBS_PAIRS_HI) << 32;
	samples = pl_io_control_read(rx, HC_SAMPLES_LO) | (u64)pl_io_control_read(rx, HC_SAMPLES_HI)
	                                                          << 32;
	if (base == U64_MAX || pairs < base || samples > pairs - base)
		return -ERANGE;
	rx->epoch_info.version = PL_IO_EPOCH_INFO_VERSION;
	rx->epoch_info.epoch = rx->source_epoch;
	rx->epoch_info.base = base;
	rx->epoch_info.init_control_sequence = rx->control_sequence;
	rx->epoch_info.init_pairs = pairs;
	rx->epoch_info.init_samples = samples;
	return 0;
}

/* HC_BUSY capabilities are constants, independent of mailbox/epoch state.
 * Old images read zero: capture and TX DMA present. Never infer absence from
 * an MMIO failure; the control bank exists in every supported image. */
static bool pl_io_image_matches(struct pl_io_rx *rx, u32 capabilities)
{
	return (!rx->ft2_link || (capabilities & PL_IO_PHY_FT2_ACTIVE_CAPABLE)) &&
	       (capabilities & HC_NO_RECORD_CAPTURE) &&
	       !!(capabilities & HC_NO_TX_DMA) == (rx->production_tx || rx->io_requires_transport);
}

static int pl_io_probe_image(struct pl_io_rx *rx)
{
	u32 capabilities;
	if (pl_io_control_read(rx, HC_ID) != HC_ID_VALUE ||
	    pl_io_control_read(rx, HC_VERSION) != HC_VERSION_VALUE)
		return -ENODEV;
	capabilities = pl_io_control_read(rx, HC_BUSY);
	if (!pl_io_image_matches(rx, capabilities)) {
		dev_err(rx->dev,
		        "Image/DT mismatch: HC_BUSY=%#x production-rx=%u production-tx=%u ft2-link=%u; no DMA accessed\n",
		        capabilities, rx->production_rx, rx->production_tx, rx->ft2_link);
		return -ENODEV;
	}
	return capabilities & 1 ? -EBUSY : 0;
}

/* Caller holds rx->lock. */
static int pl_io_quarantine_locked(struct pl_io_rx *rx, int error)
{
	/* The VFS file reference can disappear immediately after release().
	 * Pin on the first unknown ownership fence even if no allocation exists;
	 * remove()/module_exit is too late to protect retained IRQ/MMIO callbacks. */
	if (!rx->orphan_pin) {
		__module_get(THIS_MODULE);
		get_device(rx->dev);
		rx->orphan_pin = true;
	}
	rx->info.owner = PL_IO_QUARANTINED;
	return error;
}

/* Caller holds mutex. STOP disables PHY admission and FLUSH revokes the epoch. */
static int pl_io_stop_locked(struct pl_io_rx *rx)
{
	unsigned long flags;
	int ret;

	rx->phy_cache_valid = false;
	rx->epoch_info.valid = 0;
	rx->stop_proven = false;
	if (rx->info.owner == PL_IO_QUARANTINED)
		return -ESHUTDOWN;
	ret = pl_io_control_command(rx, HC_STOP);
	if (ret)
		goto quarantine;
	pl_io_control_write(rx, HC_FLAGS, 1);
	ret = pl_io_control_command(rx, HC_FLUSH);
	if (ret)
		goto quarantine;
	if ((rx->info.source_status & (HC_ENABLED | HC_PHY_ENABLED | HC_EPOCH_VALID | HC_SLOTS)) ||
	    !(rx->info.source_status & HC_RESET)) {
		ret = -EIO;
		goto quarantine;
	}
	rx->source_epoch = 0;
	rx->phy_started = false;
	rx->phy_link = rx->phy_lid = rx->phy_crc_init = rx->phy_seed = 0;
	rx->stop_proven = true;
	memset(&rx->phy_cache, 0, sizeof(rx->phy_cache));
	return 0;
quarantine:
	spin_lock_irqsave(&rx->lock, flags);
	ret = pl_io_quarantine_locked(rx, ret);
	spin_unlock_irqrestore(&rx->lock, flags);
	return ret;
}

/* Caller holds mutex, never spinlock. Cleanup bypasses this admission gate. */
static int pl_io_health_check(struct pl_io_rx *rx)
{
	if (rx->detached)
		return -ESHUTDOWN;
	if (!(pl_io_control_read(rx, HC_HEALTH) & HC_HEALTH_FAULTS))
		return 0;
	rx->epoch_info.valid = 0;
	if (rx->info.owner != PL_IO_QUARANTINED)
		pl_io_stop_locked(rx);
	return -EIO;
}

/* Caller holds mutex. Unknown mailbox completion pins the owner. */
static int pl_io_phy_unknown(struct pl_io_rx *rx, int error)
{
	unsigned long flags;
	int ret;
	spin_lock_irqsave(&rx->lock, flags);
	ret = pl_io_quarantine_locked(rx, error);
	spin_unlock_irqrestore(&rx->lock, flags);
	return ret;
}

static int pl_io_phy_command(struct pl_io_rx *rx, u32 opcode)
{
	u32 before = rx->control_sequence, ack;
	int ret = pl_io_control_command(rx, opcode);
	if (!ret)
		return 0;
	ack = pl_io_control_read(rx, HC_ACK);
	/* A matching completed rejection is known; a late ACK after timeout is
	 * still unknown to this transaction. Never retry a possibly consumed frame. */
	if (ret == -EIO && rx->control_sequence == before + 1 &&
	    !(pl_io_control_read(rx, HC_BUSY) & 1) && (ack >> 8) == rx->control_sequence &&
	    (ack & 255))
		return ret;
	return pl_io_phy_unknown(rx, ret);
}

/* Publish the epoch bounds only after a successful START2. */
static bool pl_io_epoch_info_ready(const struct pl_io_rx *rx)
{
	return rx->phy_started && rx->epoch_info.valid && rx->info.owner != PL_IO_QUARANTINED;
}

static int pl_io_phy_config_validate(
        const struct pl_io_rx *rx, const struct pl_io_phy_start2 *start, u32 capabilities,
        u32 *link)
{
	u32 mode = (start->link & PL_IO_PHY_RX_MODE_MASK) >> 8;
	bool active = start->link & PL_IO_PHY_ACTIVE;
	bool mode4 = (start->link & PL_IO_PHY_RX_MODE_MASK) == PL_IO_PHY_FT2_CONNECT;
	u32 ft2_rate = start->link & PL_IO_PHY_FT2_RATE_MASK;
	bool extended_ft2 = active && mode == 5;
	bool a2 = active && (mode4 || extended_ft2);
	bool rate3 = (start->link & PL_IO_PHY_RX_MODE_MASK) == PL_IO_PHY_ACCESS_16M;
	bool ft1_1m_16m = rate3 && active;
	bool access_16m = rate3 && !active;
	u32 format = start->link & (PL_IO_PHY_LINK_CONNECT | PL_IO_PHY_LINK_CRC32);
	if ((active && mode > 5) || (!active && (mode == 4 || mode == 7)))
		return -EOPNOTSUPP;
	if (!start->epoch || start->seed > 127 || start->reserved[0] || start->reserved[1] ||
	    (start->link & ~(PL_IO_PHY_RX_MODE_MASK | PL_IO_PHY_ACTIVE | PL_IO_PHY_FT2_RATE_MASK |
	                     PL_IO_PHY_FT2_RX_NO_PILOT | 3U)) ||
	    start->lid > 0xffffff ||
	    (active && (format != PL_IO_PHY_LINK_CONNECT ||
	                (mode != 1 && mode != 2 && !ft1_1m_16m && !a2))) ||
	    ((start->link & PL_IO_PHY_FT2_RX_NO_PILOT) && (!active || !mode4)) ||
	    (ft2_rate && (!a2 || ft2_rate == PL_IO_PHY_FT2_RATE_MASK)) ||
	    (a2 && (!start->lid || !(start->seed & 64))) || (access_16m && format) ||
	    (ft1_1m_16m && !start->lid))
		return -EINVAL;
	if (mode) {
		if (!(capabilities & PL_IO_PHY_RX_CAPABLE) ||
		    ((start->link & PL_IO_PHY_FT2_RX_NO_PILOT) &&
		     !(capabilities & PL_IO_PHY_FT2_RX_NO_PILOT_CAPABLE)) ||
		    (ft2_rate && !(capabilities & PL_IO_PHY_FT2_MULTIRATE_CAPABLE)) ||
		    (extended_ft2 && !(capabilities & PL_IO_PHY_FT2_EXTENDED_CAPABLE)) ||
		    (a2 && (!rx->ft2_link || !(capabilities & PL_IO_PHY_FT2_ACTIVE_CAPABLE))) ||
		    (ft1_1m_16m && !(capabilities & PL_IO_PHY_FT1_1M_16M_CAPABLE)) ||
		    (access_16m &&
		     (!rx->io_transport || !(capabilities & PL_IO_PHY_ACCESS_16M_CAPABLE))) ||
		    (active && (!rx->io_transport || !(capabilities & PL_IO_PHY_ACTIVE_CAPABLE))))
			return -EOPNOTSUPP;
		if ((mode & 4) && !a2 &&
		    (start->seed || format != PL_IO_PHY_LINK_CONNECT || start->lid ||
		     start->crc_init != 0x555555))
			return -EINVAL;
	}
	/* Same context contract as the RTL PHY_ENABLE check. */
	if (start->link & PL_IO_PHY_LINK_CONNECT) {
		if (start->lid == 0xffffff ||
		    (!(start->link & PL_IO_PHY_LINK_CRC32) && start->crc_init > 0xffffff))
			return -EINVAL;
	} else if (start->lid != 0xffffff || format || start->crc_init != 0x555555) {
		return -EINVAL;
	}
	*link = start->lid | ((start->link & PL_IO_PHY_LINK_CONNECT) ? 1U << 24 : 0) |
	        ((start->link & PL_IO_PHY_LINK_CRC32) ? 1U << 25 : 0) | (mode << 26) |
	        ((u32)active << 29) | ((ft2_rate >> 12) << 30);
	return 0;
}

static int
pl_io_phy_config_stage(struct pl_io_rx *rx, const struct pl_io_phy_start2 *start, u32 link)
{
	/* Bit 7 belongs to the FT2 receiver configuration. The whitening
	 * seed is always the low seven bits. Both are latched atomically. */
	u32 arg = start->seed | ((start->link & PL_IO_PHY_FT2_RX_NO_PILOT) ? BIT(7) : 0);
	pl_io_control_write(rx, HC_PHY_SEED, arg);
	pl_io_control_write(rx, HC_PHY_LINK, link);
	pl_io_control_write(rx, HC_PHY_INIT, start->crc_init);
	if (pl_io_control_read(rx, HC_PHY_SEED) != arg ||
	    pl_io_control_read(rx, HC_PHY_LINK) != link ||
	    pl_io_control_read(rx, HC_PHY_INIT) != start->crc_init)
		return -EIO;
	return 0;
}

static void pl_io_phy_config_accept(struct pl_io_rx *rx, const struct pl_io_phy_start2 *start)
{
	rx->phy_link = start->link;
	rx->phy_lid = start->lid;
	rx->phy_crc_init = start->crc_init;
	rx->phy_seed = start->seed;
	rx->phy_cache_valid = false;
}

static int pl_io_phy_start2_locked(struct pl_io_rx *rx, const struct pl_io_phy_start2 *start)
{
	u64 prior;
	u32 status, link, mode = (start->link & PL_IO_PHY_RX_MODE_MASK) >> 8;
	bool active = start->link & PL_IO_PHY_ACTIVE;
	u32 capabilities;
	int ret;

	if (rx->detached || rx->info.owner == PL_IO_QUARANTINED)
		return -ESHUTDOWN;
	capabilities = pl_io_control_read(rx, HC_BUSY);
	ret = pl_io_phy_config_validate(rx, start, capabilities, &link);
	if (ret)
		return ret;
	if (mode && (rx->io_bound || !(capabilities & PL_IO_PHY_RX_PERMITTED)))
		return -EBUSY;
	if (!rx->opened || rx->source_epoch || rx->phy_started)
		return -EBUSY;
	if (pl_io_health_check(rx))
		return -EIO;
	if (rx->control_sequence >= HC_SEQUENCE_MAX - PL_IO_OBSERVE_RESERVE)
		return -EOVERFLOW;
	if (!rx->stop_proven)
		return pl_io_phy_unknown(rx, -EIO);
	if (pl_io_control_read(rx, HC_FLAGS) != 1)
		return -EPERM;
	prior = pl_io_control_read(rx, HC_CURRENT_LO) | (u64)pl_io_control_read(rx, HC_CURRENT_HI)
	                                                        << 32;
	if (start->epoch <= prior)
		return -EINVAL;
	memset(&rx->epoch_info, 0, sizeof(rx->epoch_info));
	rx->phy_cache_valid = false;
	rx->stop_proven = false;
	pl_io_control_write(rx, HC_EPOCH_LO, lower_32_bits(start->epoch));
	pl_io_control_write(rx, HC_EPOCH_HI, upper_32_bits(start->epoch));
	ret = pl_io_phy_command(rx, HC_INIT);
	if (ret)
		goto failed;
	rx->source_epoch = start->epoch;
	ret = pl_io_epoch_capture(rx);
	if (ret) {
		/* SNAPSHOT failure after INIT must not be hidden by a fresh command. */
		if (ret != -ESTALE && ret != -ERANGE)
			return pl_io_phy_unknown(rx, ret);
		goto failed;
	}
	ret = pl_io_phy_config_stage(rx, start, link);
	if (ret)
		goto failed;
	ret = pl_io_phy_command(rx, HC_PHY_ENABLE);
	if (ret)
		goto failed;
	status = rx->info.source_status;
	if (!!(status & PL_IO_PHY_ACTIVE_STATE) != active ||
	    ((status >> PL_IO_PHY_RX_STATE_SHIFT) & 7) != mode ||
	    (status & (HC_PHY_ENABLED | HC_EPOCH_VALID | HC_PROFILE | HC_ALIGNED | HC_ANCHORED |
	               HC_ENABLED | HC_FAULT | HC_RESET | HC_SLOTS)) !=
	            (HC_PHY_ENABLED | HC_EPOCH_VALID | HC_PROFILE | HC_ALIGNED | HC_ANCHORED)) {
		ret = -EIO;
		goto failed;
	}
	rx->phy_started = true;
	pl_io_phy_config_accept(rx, start);
	/* Publish the INIT snapshot: its base is the origin of PHY frame
	 * sync_sample and of the TX gate/reply time. STOP and health faults invalidate it. */
	rx->epoch_info.valid = 1;
	return pl_io_health_check(rx);
failed:
	if (rx->info.owner != PL_IO_QUARANTINED && pl_io_stop_locked(rx))
		return -EIO;
	return ret;
}

/* The original A1-only ABI keeps its exact semantics: broadcast context. */
static int pl_io_phy_validate(struct pl_io_rx *rx, const struct pl_io_phy_frame2 *f)
{
	u64 pairs = pl_io_control_read(rx, HC_OBS_PAIRS_LO) |
	            (u64)pl_io_control_read(rx, HC_OBS_PAIRS_HI) << 32;
	u64 epoch = pl_io_control_read(rx, HC_CURRENT_LO) |
	            (u64)pl_io_control_read(rx, HC_CURRENT_HI) << 32;
	u32 status = rx->info.source_status;
	u32 extra = f->flags & ~PL_IO_PHY_FRAME_FLAGS;
	if ((status & (HC_PHY_ENABLED | HC_EPOCH_VALID | HC_PROFILE | HC_ALIGNED | HC_ANCHORED |
	               HC_ENABLED | HC_FAULT | HC_RESET | HC_SLOTS)) !=
	            (HC_PHY_ENABLED | HC_EPOCH_VALID | HC_PROFILE | HC_ALIGNED | HC_ANCHORED) ||
	    epoch != rx->source_epoch || f->epoch != epoch || f->base != rx->epoch_info.base ||
	    f->base == U64_MAX || pairs < f->base || f->snapshot_sample > pairs - f->base ||
	    f->sync_sample > f->snapshot_sample)
		return -ESTALE;
	if (f->version != PL_IO_PHY_FRAME2_VERSION || f->control_seq != rx->control_sequence ||
	    f->cfg_rejected > 1)
		return -EPROTO;
	if (!f->flags) {
		/* Empty reads carry no mode bits, even in an A2/CRC32 session.
		 * Payload is not read; zeroed heap storage is not MMIO tail proof. */
		if (f->length || f->rawinfo || f->phase || f->sync_sample || f->segment)
			return -EPROTO;
		return 0;
	}
	if ((f->flags & PL_IO_PHY_FRAME_FLAGS) != PL_IO_PHY_FRAME_FLAGS ||
	    (extra & ~(PL_IO_PHY_FRAME_CRC32 | PL_IO_PHY_FRAME_A2)) || f->phase > 3 ||
	    f->rawinfo > 0xfffff)
		return -EPROTO;
	if (!!(f->flags & PL_IO_PHY_FRAME_A2) != !!(rx->phy_link & PL_IO_PHY_LINK_CONNECT) ||
	    !!(f->flags & PL_IO_PHY_FRAME_CRC32) != !!(rx->phy_link & PL_IO_PHY_LINK_CRC32))
		return -EPROTO;
	if (f->flags & PL_IO_PHY_FRAME_A2) {
		/* D-A2-CRC (inferred): empty=1 iff length 0 (header-only). */
		if (f->length > 2047 || f->length != (f->rawinfo >> 9) ||
		    !!(f->rawinfo & (1U << 2)) != !f->length ||
		    (!f->length && (f->flags & PL_IO_PHY_FRAME_TRUNCATED)))
			return -EPROTO;
	} else if (
	        f->length > 255 || f->length != ((f->rawinfo >> 12) & 255) ||
	        (f->flags & (PL_IO_PHY_FRAME_TRUNCATED | PL_IO_PHY_FRAME_CRC32))) {
		return -EPROTO;
	}
	return 0;
}

/* Caller holds mutex. Only a cache miss submits a new destructive READ. */
static int pl_io_phy_fill_cache(struct pl_io_rx *rx)
{
	struct pl_io_phy_frame2 *f = &rx->phy_cache;
	unsigned int i, k;
	u32 word;
	int ret;

	if (rx->phy_cache_valid)
		return 0;
	if (rx->control_sequence >= HC_SEQUENCE_MAX - PL_IO_OBSERVE_RESERVE)
		return -EOVERFLOW;
	ret = pl_io_phy_command(rx, HC_PHY_READ);
	if (ret)
		return ret;
	memset(f, 0, sizeof(*f));
	for (i = 0; i < offsetof(struct pl_io_phy_frame2, payload); i += sizeof(word)) {
		word = pl_io_control_read(rx, HC_PHY_FRAME + i);
		memcpy((u8 *)f + i, &word, sizeof(word));
	}
	ret = pl_io_phy_validate(rx, f);
	if (ret)
		return ret;
	if (f->flags) {
		for (i = 0; i < f->length; i += sizeof(word)) {
			word = pl_io_control_read(
			        rx, HC_PHY_FRAME + offsetof(struct pl_io_phy_frame2, payload) + i);
			for (k = 0; k < sizeof(word); k++) {
				u8 byte = word >> (8 * k);
				if (i + k < f->length)
					f->payload[i + k] = byte;
				else if (byte)
					return -EPROTO; /* partial final word must be padded */
			}
		}
	}
	if (!f->flags)
		return -EAGAIN;
	return 0;
}

static int pl_io_phy_poll_locked(struct pl_io_rx *rx, void __user *user)
{
	int ret;
	unsigned long copied;

	if (rx->detached || rx->info.owner == PL_IO_QUARANTINED)
		return -ESHUTDOWN;
	if (pl_io_health_check(rx))
		return -EIO;
	if (!rx->opened || !rx->phy_started || !rx->source_epoch)
		return -EPIPE;
	/* Cache hits need no sequence reserve and retain their historical seq. */
	ret = pl_io_phy_fill_cache(rx);
	if (ret == -EOVERFLOW)
		return ret;
	if (ret && ret != -EAGAIN)
		goto failed;
	if (!rx->phy_cache_valid) {
		/* Health failure performs its own STOP. Do not clean up twice. */
		if (pl_io_health_check(rx))
			return -EIO;
		/* An empty snapshot is publishable only by POLL, never a held
		 * frame. Even EFAULT must cause the next call to sample anew. */
		rx->phy_cache_valid = ret != -EAGAIN;
	}
	copied = copy_to_user(user, &rx->phy_cache, sizeof(rx->phy_cache));
	if (pl_io_health_check(rx))
		return -EIO; /* All user bytes are invalid on failed publication. */
	if (copied)
		return -EFAULT;
	rx->phy_cache_valid = false;
	return 0;
failed:
	if (rx->info.owner != PL_IO_QUARANTINED && pl_io_stop_locked(rx))
		return -EIO;
	return ret;
}

#include "pl_io_core.h"

static int pl_io_phy_reconfig_locked(struct pl_io_rx *rx, const struct pl_io_phy_start2 *start)
{
	u32 capabilities = pl_io_control_read(rx, HC_BUSY);
	u32 mode = start->link & PL_IO_PHY_RX_MODE_MASK;
	bool active = start->link & PL_IO_PHY_ACTIVE;
	u32 link, profile;
	int ret;

	if (!rx->io_transport || !(capabilities & PL_IO_PHY_RECONFIG_CAPABLE))
		return -EOPNOTSUPP;
	if (!rx->io_bound || !rx->phy_started || rx->io_event_pending || rx->io_phy_instant.id ||
	    slio_schedule_inflight(rx) || rx->io_retained_command_pending || (capabilities & 1))
		return -EBUSY;
	if (start->epoch != rx->source_epoch)
		return -ESTALE;
	if (slio_phy_profile(rx) == SLIO_PHY_FT1_1M_16M ||
	    (mode == PL_IO_PHY_ACCESS_16M ? start->link != PL_IO_PHY_ACCESS_16M
	                                  : mode && (!active || mode > PL_IO_PHY_FT2_PILOT4)))
		return -EINVAL;
	ret = pl_io_phy_config_validate(rx, start, capabilities, &link);
	if (ret)
		return ret;
	ret = pl_io_health_check(rx);
	if (ret)
		return ret;
	if (rx->control_sequence >= HC_SEQUENCE_MAX - PL_IO_OBSERVE_RESERVE)
		return -EOVERFLOW;
	ret = pl_io_phy_config_stage(rx, start, link);
	if (ret)
		return ret;
	ret = pl_io_phy_command(rx, HC_CMD_PHY_RECONFIG);
	if (ret)
		return ret;
	pl_io_phy_config_accept(rx, start);
	profile = slio_phy_profile(rx);
	writel(profile, rx->io + SLIO_REG_PHY_PROFILE);
	if (readl(rx->io + SLIO_REG_PROFILE) != profile)
		return slio_unknown(rx, -EIO);
	return 0;
}

static int pl_io_link_phy_update_locked(struct pl_io_rx *rx, const struct pl_io_link_phy_update *u)
{
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	struct slio_context *ctx = &link->context;
	u32 mode = u->phy.link & PL_IO_PHY_RX_MODE_MASK;
	int ret;

	if (!rx->io_bound || !rx->io_tx_lmac || !link->slots[0].sealed || !u->security ||
	    u->session != rx->io_session || u->connection != le64_to_cpu(ctx->connection_id) ||
	    u->context != le64_to_cpu(ctx->h.object_id) ||
	    u->context_gen != le32_to_cpu(ctx->h.object_gen) ||
	    u->security != le64_to_cpu(ctx->security_ref.id) ||
	    u->security_gen != le32_to_cpu(ctx->security_ref.generation) ||
	    u->phy.lid != le32_to_cpu(ctx->rx_lid) ||
	    u->phy.crc_init != le32_to_cpu(ctx->rx_crc_init) ||
	    link->rx_no_pilot != !!(rx->phy_link & PL_IO_PHY_FT2_RX_NO_PILOT) ||
	    le32_to_cpu(ctx->phy_profile) != slio_phy_profile(rx))
		return -ESTALE;
	if (!(rx->phy_link & PL_IO_PHY_ACTIVE) || !(u->phy.link & PL_IO_PHY_ACTIVE) ||
	    !(u->phy.link & PL_IO_PHY_LINK_CONNECT) ||
	    ((u->phy.link ^ rx->phy_link) & PL_IO_PHY_LINK_CRC32) ||
	    (mode != PL_IO_PHY_RX_2M && mode != PL_IO_PHY_RX_4M && mode != PL_IO_PHY_FT2_CONNECT &&
	     mode != PL_IO_PHY_FT2_PILOT4))
		return -EINVAL;
	ret = pl_io_phy_reconfig_locked(rx, &u->phy);
	if (!ret) {
		ctx->phy_profile = cpu_to_le32(slio_phy_profile(rx));
		link->rx_no_pilot = !!(rx->phy_link & PL_IO_PHY_FT2_RX_NO_PILOT);
	}
	return ret;
}

static int pl_io_open(struct inode *inode, struct file *file)
{
	struct pl_io_rx *rx = container_of(file->private_data, struct pl_io_rx, misc);
	int ret = 0;

	(void)inode;
	mutex_lock(&rx->mutex);
	/* A retained RETAINED binding reopens recovery-only on the same session. */
	ret = slio_retained_open_mode(
	        rx->io ? rx->io_retained_state : NULL, rx->opened, rx->detached,
	        rx->info.owner == PL_IO_QUARANTINED, rx->io ? rx->io_session : 0);
	if (ret >= 0) {
		if (ret)
			rx->io_retained_state->recovery = true;
		else if (rx->io)
			rx->io_session++;
		rx->opened = true;
		file->private_data = rx;
		ret = 0;
	}
	mutex_unlock(&rx->mutex);
	return ret;
}

static int pl_io_release(struct inode *inode, struct file *file)
{
	struct pl_io_rx *rx = file->private_data;
	int ret;

	(void)inode;
	mutex_lock(&rx->mutex);
	/* A retained binding keeps its resources for recovery. */
	ret = slio_close(rx);
	if (!ret)
		ret = pl_io_stop_locked(rx);
	else if (ret > 0)
		ret = 0;
	rx->opened = false;
	slio_retained_service(rx);
	/* VFS may ignore this error; any quarantined binding still holds its pins. */
	mutex_unlock(&rx->mutex);
	return ret;
}

static long pl_io_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct pl_io_rx *rx = file->private_data;
	struct pl_io_phy_start2 phy_start2;
	struct pl_io_phy_reply_status rp_status;
	struct pl_io_observation observation;
	struct pl_io_health health;
	long ret;

	if (_IOC_TYPE(cmd) == 'S')
		return rx->io ? slio_ioctl(file, cmd, arg) : -EOPNOTSUPP;
	if (cmd == PL_IO_ALLOC || cmd == PL_IO_START || cmd == PL_IO_SUBMIT || cmd == PL_IO_FREE ||
	    cmd == PL_IO_INFO)
		return -EOPNOTSUPP;
	mutex_lock(&rx->mutex);
	if (rx->detached) {
		ret = -ESHUTDOWN;
		goto out;
	}
	switch (cmd) {
	case PL_IO_INJECT:
	case PL_IO_PHY_READ:
	case PL_IO_PHY_READ2:
	case PL_IO_PHY_START:
	case PL_IO_PHY_TX_STATUS:
	case PL_IO_PHY_TX_GATE:
	case PL_IO_PHY_TX_FIRE:
	case PL_IO_PHY_TX_LOAD:
	case PL_IO_PHY_REPLY_LOAD:
	case PL_IO_PHY_REPLY_ARM:
	case PL_IO_PHY_REPLY_CANCEL:
	/* Transport rejects diagnostic opcodes 8–11 without a mailbox ACK. */
	case PL_IO_PHY_DIAG:
	case PL_IO_PHY_DIAG_BITS:
	case PL_IO_TRACE_ARM:
	case PL_IO_TRACE_INFO:
	case PL_IO_TRACE_READ:
	case PL_IO_PHY_IQ_ARM:
	case PL_IO_PHY_IQ_INFO:
	case PL_IO_PHY_IQ_READ:
		ret = -EOPNOTSUPP;
		goto out;
	}
	/* Retained-slot images reject PHY_READ at the AXI mailbox even before
	 * a session binds. Do not turn an unsupported legacy read into a timeout
	 * and quarantine. This immutable transport property is read at probe. */
	if (rx->io_retained_transport &&
	    !(rx->phy_started && !rx->io_bound && !(rx->phy_link & PL_IO_PHY_ACTIVE) &&
	      (rx->phy_link & PL_IO_PHY_RX_MODE_MASK) && rx->phy_link != PL_IO_PHY_ACCESS_16M) &&
	    cmd == PL_IO_PHY_POLL) {
		ret = -EOPNOTSUPP;
		goto out;
	}
	/* EVENT quarantine forbids command/poll mailboxes; HEALTH remains
	 * readable so the node can report the fault.
	 * An RETAINED recovery-only reopen gets the same read-only set (-EPERM). */
	if (rx->io_mode >= 2 &&
	    (rx->info.owner == PL_IO_QUARANTINED || slio_retained_recovering(rx)) &&
	    cmd != PL_IO_HEALTH && cmd != PL_IO_EPOCH_INFO && cmd != PL_IO_PHY_REPLY_STATUS) {
		ret = rx->info.owner == PL_IO_QUARANTINED ? -ESHUTDOWN : -EPERM;
		goto out;
	}
	/* Check ownership before user copies and before any MMIO. */
	if (rx->io_bound && rx->io_mode >= 2 && (cmd == PL_IO_STOP || cmd == PL_IO_PHY_START2)) {
		ret = -EBUSY; /* END_SESSION drains first; RX reads remain available. */
		goto out;
	}
	switch (cmd) {
	case PL_IO_PHY_START2:
		ret = copy_from_user(&phy_start2, (void __user *)arg, sizeof(phy_start2))
		              ? -EFAULT
		              : pl_io_phy_start2_locked(rx, &phy_start2);
		break;
	case PL_IO_LINK_PHY_UPDATE: {
		struct pl_io_link_phy_update update;
		ret = copy_from_user(&update, (void __user *)arg, sizeof(update))
		              ? -EFAULT
		              : pl_io_link_phy_update_locked(rx, &update);
		break;
	}
	case PL_IO_PHY_RECONFIG:
		ret = copy_from_user(&phy_start2, (void __user *)arg, sizeof(phy_start2))
		              ? -EFAULT
		              : pl_io_phy_reconfig_locked(rx, &phy_start2);
		break;
	case PL_IO_PHY_REPLY_STATUS:
		if (!rx->io_transport) {
			ret = -EOPNOTSUPP;
			break;
		}
		slio_transport_reply_status(rx, &rp_status);
		ret = 0;
		if (copy_to_user((void __user *)arg, &rp_status, sizeof(rp_status)))
			ret = -EFAULT;
		break;
	case PL_IO_PHY_POLL:
		ret = pl_io_phy_poll_locked(rx, (void __user *)arg);
		break;
	case PL_IO_STOP:
		ret = pl_io_stop_locked(rx);
		break;
	case PL_IO_EPOCH_INFO:
		if (pl_io_health_check(rx)) {
			ret = -EIO;
			break;
		}
		if (!pl_io_epoch_info_ready(rx)) {
			ret = -EPIPE;
			break;
		}
		ret = copy_to_user((void __user *)arg, &rx->epoch_info, sizeof(rx->epoch_info))
		              ? -EFAULT
		              : 0;
		/* Final health observation linearizes successful trace publication.
		 * On error discard the copied bytes. */
		if (!ret && pl_io_health_check(rx))
			ret = -EIO;
		break;
	case PL_IO_HEALTH:
		health.version = PL_IO_HEALTH_VERSION;
		health.status = pl_io_control_read(rx, HC_HEALTH);
		health.mailbox = pl_io_control_read(rx, HC_BUSY);
		if (!rx->ft2_link)
			health.mailbox &=
			        ~(PL_IO_PHY_FT2_ACTIVE_CAPABLE | PL_IO_PHY_FT2_RX_MCS8_CAPABLE |
				  PL_IO_PHY_FT2_RX_NO_PILOT_CAPABLE);
		health.mailbox &= ~(PL_IO_PHY_FT2_RX_CAPABLE | PL_IO_PHY_FACTORY_1M_CAPABLE);
		health.source_state = pl_io_control_read(rx, HC_STATUS);
		ret = copy_to_user((void __user *)arg, &health, sizeof(health)) ? -EFAULT : 0;
		break;
	case PL_IO_OBSERVE:
		ret = pl_io_observe_locked(rx, &observation);
		if (!ret && copy_to_user((void __user *)arg, &observation, sizeof(observation)))
			ret = -EFAULT;
		break;
	default:
		ret = -ENOTTY;
	}
out:
	slio_retained_service(rx); /* a legacy-path quarantine must reach RETAINED poll */
	mutex_unlock(&rx->mutex);
	return ret;
}

static const struct file_operations pl_io_fops = {
        .owner = THIS_MODULE,
        .open = pl_io_open,
        .release = pl_io_release,
        .unlocked_ioctl = pl_io_ioctl,
        .compat_ioctl = pl_io_ioctl,
        .poll = slio_poll,
};

static int pl_io_irqs_probe(struct platform_device *pdev, struct pl_io_rx *rx)
{
	bool io_capable = rx->io && (readl(rx->io + SLIO_REG_IMPLEMENTED) & BIT(SLIO_CAP_IRQ));
	bool ctrl_capable = pl_io_control_read(rx, HC_BUSY) & HC_IRQ_CAPABLE;
	bool poll = !strcmp(irq_mode, "poll");
	int ret;

	rx->irq_hybrid = !poll && strcmp(irq_mode, "irq");
	if (rx->irq_hybrid && strcmp(irq_mode, "hybrid"))
		dev_warn(rx->dev, "Invalid irq_mode '%s'; using hybrid\n", irq_mode);
	if (io_capable) {
		writel(0, rx->io + SLIO_REG_IRQ_MASK);
		readl(rx->io + SLIO_REG_IRQ_MASK);
	}
	if (ctrl_capable) {
		pl_io_control_write(rx, HC_IRQ_MASK, 0);
		pl_io_control_read(rx, HC_IRQ_MASK);
	}
	if (!poll && io_capable) {
		rx->io_irq = platform_get_irq_byname_optional(pdev, "io");
		if (rx->io_irq == -EPROBE_DEFER)
			return rx->io_irq;
		if (rx->io_irq > 0) {
			ret = request_threaded_irq(
			        rx->io_irq, slio_irq, NULL, IRQF_NO_THREAD, "sle-io", rx);
			if (ret)
				return dev_err_probe(rx->dev, ret, "Requesting io IRQ\n");
			rx->io_irq_enabled = true;
			WRITE_ONCE(io_irq, rx->io_irq);
		}
	}
	if (!poll && ctrl_capable) {
		rx->ctrl_irq = platform_get_irq_byname_optional(pdev, "control");
		if (rx->ctrl_irq == -EPROBE_DEFER)
			return rx->ctrl_irq;
		if (rx->ctrl_irq > 0) {
			ret = request_threaded_irq(
			        rx->ctrl_irq, pl_io_control_irq, NULL, IRQF_NO_THREAD,
			        "sle-pl_io-control", rx);
			if (ret)
				return dev_err_probe(rx->dev, ret, "Requesting control IRQ\n");
			rx->ctrl_irq_enabled = true;
			WRITE_ONCE(ctrl_irq, rx->ctrl_irq);
		}
	}
	dev_info(
	        rx->dev, "irq_mode=%s fast_spin_us=%u io IRQ=%d control IRQ=%d\n",
	        rx->io_irq_enabled || rx->ctrl_irq_enabled ? rx->irq_hybrid ? "hybrid" : "irq"
		                                           : "poll",
	        min(READ_ONCE(fast_spin_us), PL_IO_MAX_FAST_SPIN_US),
	        rx->io_irq_enabled ? rx->io_irq : 0, rx->ctrl_irq_enabled ? rx->ctrl_irq : 0);
	return 0;
}

static int pl_io_probe(struct platform_device *pdev)
{
	struct pl_io_rx *rx;
	int ret;

	rx = kzalloc(sizeof(*rx), GFP_KERNEL);
	if (!rx)
		return -ENOMEM;
	rx->dev = &pdev->dev;
	/* The boot clock survives module reload. Allocation never passes this clock. */
	rx->io_sec_next_token = BIT_ULL(63) | ktime_get_boottime_ns();
	rx->ft2_link = of_property_read_bool(pdev->dev.of_node, "sle,ft2-link");
	rx->production_rx = of_property_read_bool(pdev->dev.of_node, "sle,production-rx");
	rx->production_tx = of_property_read_bool(pdev->dev.of_node, "sle,production-tx");
	rx->control_res = platform_get_resource_byname(pdev, IORESOURCE_MEM, "control");
	if (!rx->production_rx || platform_get_resource_byname(pdev, IORESOURCE_MEM, "dma") ||
	    !rx->control_res || resource_size(rx->control_res) < HC_PHY_LAST + 4) {
		dev_err(rx->dev, "Invalid resources or sle,production-rx/dma mismatch\n");
		ret = -EINVAL;
		goto free_rx;
	}
	/* Identify the PHY control bank before mapping the retained transport. */
	if (!request_mem_region(
	            rx->control_res->start, resource_size(rx->control_res),
	            "sle-pl_io-rx-control")) {
		ret = -EBUSY;
		goto free_rx;
	}
	rx->control = ioremap(rx->control_res->start, resource_size(rx->control_res));
	if (!rx->control) {
		ret = -ENOMEM;
		goto release_control;
	}
	rx->clk = clk_get(&pdev->dev, NULL);
	if (IS_ERR(rx->clk)) {
		ret = PTR_ERR(rx->clk);
		goto unmap_control;
	}
	ret = clk_prepare_enable(rx->clk);
	if (ret)
		goto put_clk;
	rx->io_requires_transport =
	        platform_get_resource_byname(pdev, IORESOURCE_MEM, "io") &&
	        !platform_get_resource_byname(pdev, IORESOURCE_MEM, "tx-control") &&
	        !platform_get_resource_byname(pdev, IORESOURCE_MEM, "tx-dma");
	if (!rx->io_requires_transport) {
		ret = -ENODEV;
		goto disable_clk;
	}
	ret = pl_io_probe_image(rx);
	if (ret)
		goto disable_clk;
	ret = slio_probe(pdev, rx);
	if (ret)
		goto unmap_transport;
	ret = slio_dma_probe(rx);
	if (ret) {
		dev_err(rx->dev, "HP1 coherent DMA initialization failed: %d\n", ret);
		goto unmap_transport;
	}
	rx->control_sequence = pl_io_control_read(rx, HC_ACK) >> 8;
	mutex_init(&rx->mutex);
	spin_lock_init(&rx->lock);
	slio_init(rx);
	ret = pl_io_irqs_probe(pdev, rx);
	if (ret)
		goto stop_irqs;
	rx->info.owner = PL_IO_CPU;
	/* Establish the STOP/FLUSH fence before exposing the device nodes. */
	ret = pl_io_stop_locked(rx);
	if (ret) {
		/* pl_io_quarantine_locked already pinned this unknown initial fence. */
		slio_remove(rx);
		platform_set_drvdata(pdev, rx);
		dev_err(rx->dev,
		        "Initial PL_IO STOP unknown: binding quarantined, resources retained\n");
		return 0;
	}
	rx->misc.minor = MISC_DYNAMIC_MINOR;
	rx->misc.name = "sle-pl_io-rx-record";
	rx->misc.mode = 0600;
	rx->misc.fops = &pl_io_fops;
	rx->misc.parent = &pdev->dev;
	ret = misc_register(&rx->misc);
	if (ret)
		goto stop_irqs;
	rx->misc_registered = true;
	if (rx->io)
		slio_register(rx);
	platform_set_drvdata(pdev, rx);
	return 0;
stop_irqs:
	slio_remove(rx);
unmap_transport:
	slio_unmap(rx);
disable_clk:
	clk_disable_unprepare(rx->clk);
put_clk:
	clk_put(rx->clk);
unmap_control:
	iounmap(rx->control);
release_control:
	release_mem_region(rx->control_res->start, resource_size(rx->control_res));
free_rx:
	kfree(rx);
	return ret;
}

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 11, 0)
static void pl_io_remove(struct platform_device *pdev)
#else
static int pl_io_remove(struct platform_device *pdev)
#endif
{
	struct pl_io_rx *rx = platform_get_drvdata(pdev);
	unsigned long flags;
	int ret = 0;

	if (rx->io_registered)
		misc_deregister(&rx->io_misc);
	if (rx->misc_registered)
		misc_deregister(&rx->misc);
	mutex_lock(&rx->mutex);
	spin_lock_irqsave(&rx->lock, flags);
	/* Probe and last release establish this fence while a live module
	 * reference still exists. Never start a fallible new STOP from module
	 * exit: taking a module reference there cannot reverse an unload. */
	if (rx->opened || !rx->stop_proven || rx->info.owner == PL_IO_QUARANTINED)
		ret = pl_io_quarantine_locked(rx, -ESHUTDOWN);
	spin_unlock_irqrestore(&rx->lock, flags);
	rx->detached = true;
	if (rx->io_retained_state)
		WRITE_ONCE(rx->io_retained_state->collector_armed, false);
	slio_retained_wake(rx);
	mutex_unlock(&rx->mutex);
	slio_remove(rx);
	if (ret) {
		dev_err(rx->dev, "PL_IO owner removed: retaining all resources until reboot\n");
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 11, 0)
		return;
#else
		return 0;
#endif
	}
	slio_unmap(rx);
	clk_disable_unprepare(rx->clk);
	clk_put(rx->clk);
	iounmap(rx->control);
	release_mem_region(rx->control_res->start, resource_size(rx->control_res));
	kfree(rx);
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 11, 0)
	return 0;
#endif
}

static const struct of_device_id pl_io_of_match[] = {{.compatible = "sle,phy-frame"}, {}};
MODULE_DEVICE_TABLE(of, pl_io_of_match);
static struct platform_driver pl_io_driver = {
        .probe = pl_io_probe,
        .remove = pl_io_remove,
        .driver =
                {
                        .name = "sle-pl_io-rx-record",
                        .of_match_table = pl_io_of_match,
                        .suppress_bind_attrs = true,
                },
};
module_platform_driver(pl_io_driver);
MODULE_DESCRIPTION("Exclusive PL_IO PHY control owner; fail-closed STOP");
MODULE_LICENSE("GPL v2");
