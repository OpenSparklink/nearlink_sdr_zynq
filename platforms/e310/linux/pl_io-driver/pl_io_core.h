/* SPDX-License-Identifier: GPL-2.0-only */
/* Included by the sole platform owner; legacy operations use rx->mutex.
 * TODO(HIL): close during copy/PREPARE/FIRE and forced timeout quarantine on
 * both boards. Unit validation does not establish the kernel/AXI fence.
 * TODO(HIL): lifecycle concurrency (collector vs FETCH/ACK/STOP, poll wakeups,
 * close/kill with held results and frames, recovery reopen, module pins). */
/* Reserved MMIO extension, kernel-only: never exposed through mmap or PUT. */
enum {
	SLIO_K_END_SESSION = 0x088,
	SLIO_K_SESSION = 0x0c0,
	SLIO_K_EPOCH = 0x0c8,
	SLIO_K_PROFILE_GEN = 0x0d0,
	SLIO_REG_PHY_PROFILE = 0x0d4,
	SLIO_K_BOUND = 0x0d8,
	SLIO_K_QUARANTINE = 0x0e0,
	SLIO_K_CLEAR_DONE = 0x0e4,
	SLIO_K_CANDIDATES = 0x0e8,
	SLIO_K_MAX_BYTES = 0x0ec,
	SLIO_K_MODE = 0x128,
	SLIO_K_EVENT_STATE = 0x12c,
	SLIO_K_TIME_WORDS = 0x180, /* ten coherent words, valid after TIME_ACK */
	SLIO_K_TRANSPORT_REVISION = 0x1b8,
	SLIO_K_RECEIVE_STATE = 0x1bc, /* bit 0: actual bundle retirement ACK */
	SLIO_K_STOP_SW_COMMIT = 0x210,
	SLIO_K_STOP_SW_FREEZE = 0x214,
	SLIO_K_STOP_SW_DRAIN = 0x218,
	SLIO_K_STOP_SW_CLEAR = 0x21c,
	SLIO_K_STOP_SW_COMPLETION = 0x220,
	SLIO_K_STOP_SW_FAULT = 0x224,
	SLIO_K_SCHEDULE_REQUEST = 0x2a0,
	SLIO_K_SCHEDULE_STATUS = 0x2a4,
	SLIO_K_SELF_MASK_TAIL = 0x2ac
};
#define SLIO_TRANSPORT_ID 0x800U
#define SLIO_PHY_INSTANT_DRAIN_SAMPLES 32U
/* The host wire-contract checks compile the MMIO transaction bodies. */
#ifndef __KERNEL__
#define slio_irq_issue(rx, source, reg, value) writel(value, (rx)->io + (reg))
#define slio_irq_arm_stop(rx) ((void)(rx))
#define slio_wait_mmio(rx, queue, reg, value, done, timeout_us)                                    \
	readl_poll_timeout((rx)->io + (reg), value, done, 10, timeout_us)
#define slio_wait_short(rx, source, reg, token, timeout_us)                                        \
	({                                                                                         \
		u32 ack;                                                                           \
		slio_wait_mmio(rx, io_cmd_wait, reg, ack, ack == (token), timeout_us);             \
	})
#define kzalloc(size, flags) calloc(1, size)
#define kfree(ptr) free(ptr)
#endif
#define SLIO_WAIT_US 100000U
static void slio_read_words(struct pl_io_rx *rx, u32 offset, void *out, size_t bytes);
/* RETAINED pure lifecycle helpers.
 * The session owner serializes calls and retains immutable request bytes.
 * These functions do no allocation, MMIO, locking or user copying. Identity
 * checks here supplement admission validation; they never prove hardware drain.
 */
struct slio_retained_facts {
	bool rx_owner, tx_owner; /* Admitted owner format; not wire fields. */
	struct slio_header identity;
	struct slio_ref context_ref, selected_tx_ref, rx_frame_ref, acked_tx_ref;
	u64 result_id;
	u16 result_kind, status;
	u32 reason, valid_flags;
	u8 crc_state, mic_state, link_bits, peer_ack;
	u64 accepted_sample, prepared_sample, first_sample, last_sample;
	u64 header_anchor, body_anchor, actual_frequency_hz;
	s64 prepare_slack_samples;
	u64 tx_counter, rx_counter, link_state_seq;
	u32 radio_status, loss_count, actual_length, producer;
};

static inline bool slio_retained_transport_valid(u32 revision)
{
	return revision == SLIO_TRANSPORT_ID;
}

static inline bool slio_transport_mode_valid(u32 revision, u32 mode)
{
	return slio_retained_transport_valid(revision) &&
	       (mode == 0 || mode == SLIO_IO_MODE_RETAINED || mode == SLIO_IO_MODE_LMAC_RX ||
	        mode == SLIO_IO_MODE_LMAC_BIDIRECTIONAL);
}

static inline void slio_retained_header(struct slio_header *h, u16 kind, u32 bytes)
{
	h->kind = cpu_to_le16(kind);
	h->schema = cpu_to_le16(SLIO_SCHEMA);
	h->bytes = cpu_to_le32(bytes);
	h->flags = h->reserved0 = h->reserved1 = 0;
}

static inline bool slio_retained_ref_valid(const struct slio_ref *ref, u16 kind)
{
	return !memchr_inv(ref, 0, sizeof(*ref)) ||
	       (ref->id && ref->generation && le16_to_cpu(ref->kind) == kind && !ref->reserved);
}

static inline __le64 slio_retained_fact64(u64 value, u32 flags, u32 bit)
{
	return flags & bit ? cpu_to_le64(value) : 0;
}

/* Zero every unobserved field, even when the input facts storage was reused.
 * kind 3 defaults to RETAINED PHY observations. rx_owner explicitly selects the
 * LMAC RX_ONLY commit/duplicate format; it does not enable TX ownership.
 * CRC verdicts come from retained associated observations, never counters.
 */
static inline int
slio_retained_result_encode(struct slio_result *out, const struct slio_retained_facts *f)
{
	u32 valid = f->valid_flags;
	u8 header = SLIO_CRC_HEADER(f->crc_state), body = SLIO_CRC_BODY(f->crc_state);
	bool rx = f->result_kind == SLIO_RESULT_RX;

	if (!f->result_id || f->result_kind > SLIO_RESULT_FAULT || f->status > SLIO_FAILED ||
	    f->reason > SLIO_REASON_COUNTER_EXHAUSTED || (valid & ~SLIO_VALID_MASK) ||
	    header > SLIO_CHECK_DISQUALIFIED || body > SLIO_CHECK_DISQUALIFIED ||
	    f->mic_state > SLIO_MIC_DISQUALIFIED || f->producer > SLIO_PRODUCER_DRIVER ||
	    (f->producer == SLIO_PRODUCER_DRIVER && f->status != SLIO_UNKNOWN))
		return -EINVAL;
	if (f->result_kind != SLIO_RESULT_ACCEPTANCE &&
	    (header == SLIO_CHECK_PENDING || body == SLIO_CHECK_PENDING ||
	     f->mic_state == SLIO_MIC_PENDING))
		return -EINVAL;
	if (rx) {
		bool counters = f->tx_owner && f->status == SLIO_OK &&
		                (f->mic_state == SLIO_MIC_PASS || body == SLIO_CHECK_NOT_CHECKED ||
		                 (f->mic_state == SLIO_MIC_NOT_CHECKED &&
		                  f->reason == SLIO_REASON_DUPLICATE));
		valid &= SLIO_VALID_HEADER_ANCHOR | SLIO_VALID_BODY_ANCHOR |
		         (f->rx_owner ? SLIO_VALID_LINK_STATE : 0) |
		         (counters ? SLIO_VALID_COUNTERS : 0);
		if ((valid & SLIO_VALID_COUNTERS) &&
		    (f->tx_counter > (1ULL << 39) || f->rx_counter > (1ULL << 39)))
			return -EINVAL;
		if (f->mic_state != SLIO_MIC_NOT_CHECKED &&
		    (body != SLIO_CHECK_PASS ||
		     !((f->mic_state == SLIO_MIC_PASS && f->status == SLIO_OK && f->rx_owner) ||
		       (f->mic_state == SLIO_MIC_FAIL && f->status == SLIO_FAILED &&
		        f->reason == SLIO_REASON_MIC_FAIL && !valid && !f->rx_frame_ref.id))))
			return -EINVAL;
		if (f->tx_owner) {
			u8 delivery = f->link_bits & (SLIO_LINK_NEW_RX | SLIO_LINK_DUPLICATE);
			bool fresh = delivery == SLIO_LINK_NEW_RX;
			bool duplicate = delivery == SLIO_LINK_DUPLICATE;
			if (!f->rx_owner || header != SLIO_CHECK_PASS ||
			    !(valid & SLIO_VALID_HEADER_ANCHOR) ||
			    !(valid & SLIO_VALID_LINK_STATE) || !f->link_state_seq ||
			    f->producer != SLIO_PRODUCER_PL || delivery == 12 ||
			    !!(valid & SLIO_VALID_BODY_ANCHOR) != (fresh || duplicate) ||
			    (fresh ? (!f->rx_frame_ref.id || !f->actual_length ||
			              f->actual_length > 255)
			           : (memchr_inv(&f->rx_frame_ref, 0, sizeof(f->rx_frame_ref)) ||
			              f->actual_length)))
				return -EINVAL;
			if (fresh || duplicate) {
				if (body != SLIO_CHECK_PASS || f->status != SLIO_OK ||
				    f->reason != (fresh ? SLIO_REASON_NONE : SLIO_REASON_DUPLICATE))
					return -EINVAL;
			} else if (body == SLIO_CHECK_NOT_CHECKED) {
				if (f->status != SLIO_OK || f->reason)
					return -EINVAL;
			} else if (
			        f->status != SLIO_FAILED ||
			        !((body == SLIO_CHECK_FAIL && f->reason == SLIO_REASON_CRC_FAIL) ||
				  (body == SLIO_CHECK_DISQUALIFIED &&
				   f->reason == SLIO_REASON_TRUNCATED)))
				return -EINVAL;
			if (f->peer_ack > SLIO_PEER_ACK_CONFIRMED ||
			    (f->peer_ack == SLIO_PEER_ACK_CONFIRMED
			             ? (!f->acked_tx_ref.id || !f->acked_tx_ref.generation ||
				        le16_to_cpu(f->acked_tx_ref.kind) != SLIO_FRAME ||
				        f->acked_tx_ref.reserved)
				     : memchr_inv(&f->acked_tx_ref, 0, sizeof(f->acked_tx_ref)) !=
				               NULL))
				return -EINVAL;
		} else if (f->rx_owner && f->status == SLIO_OK) {
			bool fresh = f->reason == SLIO_REASON_NONE;
			u8 delivery = f->link_bits & (SLIO_LINK_NEW_RX | SLIO_LINK_DUPLICATE);
			if ((!fresh && f->reason != SLIO_REASON_DUPLICATE) ||
			    valid != (SLIO_VALID_BODY_ANCHOR | SLIO_VALID_LINK_STATE) ||
			    delivery != (fresh ? SLIO_LINK_NEW_RX : SLIO_LINK_DUPLICATE) ||
			    !f->link_state_seq || f->peer_ack ||
			    memchr_inv(&f->acked_tx_ref, 0, sizeof(f->acked_tx_ref)) ||
			    f->producer != SLIO_PRODUCER_PL ||
			    f->crc_state != SLIO_CRC_STATE(SLIO_CHECK_PASS, SLIO_CHECK_PASS) ||
			    (fresh ? (!f->rx_frame_ref.id || !f->actual_length ||
			              f->actual_length > 255)
			           : (memchr_inv(&f->rx_frame_ref, 0, sizeof(f->rx_frame_ref)) ||
			              f->actual_length)))
				return -EINVAL;
		} else if (f->status == SLIO_OK) {
			if (f->reason != SLIO_REASON_NONE || !f->rx_frame_ref.id ||
			    f->crc_state != SLIO_CRC_STATE(
			                            SLIO_CHECK_PASS,
			                            f->actual_length ? SLIO_CHECK_PASS
						                     : SLIO_CHECK_NOT_CHECKED))
				return -EINVAL;
		} else if (f->status == SLIO_FAILED) {
			if ((valid & SLIO_VALID_LINK_STATE) || header != SLIO_CHECK_PASS ||
			    !((f->reason == SLIO_REASON_CRC_FAIL && body == SLIO_CHECK_FAIL) ||
			      (f->reason == SLIO_REASON_MODE_DENIED && body == SLIO_CHECK_PASS &&
			       f->mic_state == SLIO_MIC_NOT_CHECKED) ||
			      (f->reason == SLIO_REASON_MIC_FAIL && body == SLIO_CHECK_PASS &&
			       f->mic_state == SLIO_MIC_FAIL) ||
			      (f->rx_owner && f->reason == SLIO_REASON_DUPLICATE &&
			       body == SLIO_CHECK_PASS && !valid) ||
			      ((f->reason == SLIO_REASON_TRUNCATED ||
			        f->reason == SLIO_REASON_STOPPED) &&
			       body == SLIO_CHECK_DISQUALIFIED)))
				return -EINVAL;
		} else if (f->status != SLIO_UNKNOWN || (valid & SLIO_VALID_LINK_STATE)) {
			return -EINVAL;
		}
	}
	if (f->result_kind == SLIO_RESULT_ACCEPTANCE) {
		if (f->status != SLIO_OK || f->reason || f->producer || f->crc_state ||
		    f->mic_state)
			return -EINVAL;
		valid &= SLIO_VALID_ACCEPTED;
	}
	if (!(valid & SLIO_VALID_FIRST))
		valid &= ~SLIO_VALID_LAST;
	memset(out, 0, sizeof(*out));
	out->h = f->identity;
	slio_retained_header(&out->h, SLIO_RESULT, sizeof(*out));
	out->result_id = cpu_to_le64(f->result_id);
	out->context_ref = f->context_ref;
	out->result_kind = cpu_to_le16(f->result_kind);
	out->status = cpu_to_le16(f->status);
	out->reason = cpu_to_le32(f->reason);
	out->valid_flags = cpu_to_le32(valid);
	out->crc_state = f->crc_state;
	out->mic_state = f->mic_state;
	out->producer = cpu_to_le32(f->producer);
	out->accepted_sample = slio_retained_fact64(f->accepted_sample, valid, SLIO_VALID_ACCEPTED);
	out->prepared_sample = slio_retained_fact64(f->prepared_sample, valid, SLIO_VALID_PREPARED);
	out->first_sample = slio_retained_fact64(f->first_sample, valid, SLIO_VALID_FIRST);
	out->last_sample = slio_retained_fact64(f->last_sample, valid, SLIO_VALID_LAST);
	out->header_anchor =
	        slio_retained_fact64(f->header_anchor, valid, SLIO_VALID_HEADER_ANCHOR);
	out->body_anchor = slio_retained_fact64(f->body_anchor, valid, SLIO_VALID_BODY_ANCHOR);
	out->actual_frequency_hz =
	        slio_retained_fact64(f->actual_frequency_hz, valid, SLIO_VALID_FREQUENCY);
	out->prepare_slack_samples =
	        slio_retained_fact64((u64)f->prepare_slack_samples, valid, SLIO_VALID_SLACK);
	out->tx_counter = slio_retained_fact64(f->tx_counter, valid, SLIO_VALID_COUNTERS);
	out->rx_counter = slio_retained_fact64(f->rx_counter, valid, SLIO_VALID_COUNTERS);
	if (valid & SLIO_VALID_FIRST)
		out->selected_tx_ref = f->selected_tx_ref;
	if (f->result_kind != SLIO_RESULT_ACCEPTANCE && (!rx || f->status == SLIO_OK)) {
		out->rx_frame_ref = f->rx_frame_ref;
		if (out->rx_frame_ref.id)
			out->actual_length = cpu_to_le32(f->actual_length);
	}
	if (valid & SLIO_VALID_LINK_STATE) {
		if ((f->link_bits & ~0xfU) || f->peer_ack > SLIO_PEER_ACK_UNCERTAIN)
			return -EINVAL;
		out->link_bits = f->link_bits;
		out->peer_ack = f->peer_ack;
		out->link_state_seq = cpu_to_le64(f->link_state_seq);
		if (f->peer_ack == SLIO_PEER_ACK_CONFIRMED) {
			if (!f->acked_tx_ref.id)
				return -EINVAL;
			out->acked_tx_ref = f->acked_tx_ref;
		}
	}
	if (!rx && f->result_kind != SLIO_RESULT_ACCEPTANCE) {
		if (f->radio_status > SLIO_RADIO_FAULT)
			return -EINVAL;
		out->radio_status = cpu_to_le32(f->radio_status);
		out->loss_count = cpu_to_le32(f->loss_count);
	}
	if (!slio_retained_ref_valid(&out->context_ref, SLIO_CONTEXT) ||
	    !slio_retained_ref_valid(&out->selected_tx_ref, SLIO_FRAME) ||
	    !slio_retained_ref_valid(&out->rx_frame_ref, SLIO_FRAME) ||
	    !slio_retained_ref_valid(&out->acked_tx_ref, SLIO_FRAME))
		return -EINVAL;
	return 0;
}

/* Frozen hardware snapshots -> canonical public objects. Raw words carry
 * no public header, optional-field policy or absolute anchor arithmetic.
 * These helpers do not allocate identities, acknowledge, or release credit. */
static inline u64 slio_retained_words64(const __le32 *w)
{
	return (u64)le32_to_cpu(w[0]) | (u64)le32_to_cpu(w[1]) << 32;
}

/* Strict inverse: reject nonzero invalid fields, reserved bytes and pending
 * terminal verdicts. Output is usable only on success. No PL access here. */
static inline int
slio_retained_result_decode(struct slio_retained_facts *f, const struct slio_result *in)
{
	struct slio_result canonical;
	int ret;

	memset(f, 0, sizeof(*f));
	f->identity = in->h;
	f->context_ref = in->context_ref;
	f->selected_tx_ref = in->selected_tx_ref;
	f->rx_frame_ref = in->rx_frame_ref;
	f->acked_tx_ref = in->acked_tx_ref;
	f->result_id = le64_to_cpu(in->result_id);
	f->result_kind = le16_to_cpu(in->result_kind);
	f->status = le16_to_cpu(in->status);
	f->reason = le32_to_cpu(in->reason);
	f->valid_flags = le32_to_cpu(in->valid_flags);
	f->crc_state = in->crc_state;
	f->mic_state = in->mic_state;
	f->link_bits = in->link_bits;
	f->peer_ack = in->peer_ack;
	f->accepted_sample = le64_to_cpu(in->accepted_sample);
	f->prepared_sample = le64_to_cpu(in->prepared_sample);
	f->first_sample = le64_to_cpu(in->first_sample);
	f->last_sample = le64_to_cpu(in->last_sample);
	f->header_anchor = le64_to_cpu(in->header_anchor);
	f->body_anchor = le64_to_cpu(in->body_anchor);
	f->actual_frequency_hz = le64_to_cpu(in->actual_frequency_hz);
	f->prepare_slack_samples = (s64)le64_to_cpu(in->prepare_slack_samples);
	f->tx_counter = le64_to_cpu(in->tx_counter);
	f->rx_counter = le64_to_cpu(in->rx_counter);
	f->radio_status = le32_to_cpu(in->radio_status);
	f->loss_count = le32_to_cpu(in->loss_count);
	f->actual_length = le32_to_cpu(in->actual_length);
	f->producer = le32_to_cpu(in->producer);
	f->link_state_seq = le64_to_cpu(in->link_state_seq);
	f->rx_owner =
	        f->result_kind == SLIO_RESULT_RX &&
	        ((f->valid_flags & SLIO_VALID_LINK_STATE) || f->reason == SLIO_REASON_DUPLICATE);
	f->tx_owner = f->rx_owner && (f->valid_flags & SLIO_VALID_HEADER_ANCHOR);
	ret = slio_retained_result_encode(&canonical, f);
	return ret ?: (memcmp(&canonical, in, sizeof(canonical)) ? -EINVAL : 0);
}

/* The canonical union decoder cannot grant a profile: the admitted mode and
 * peer reservation decide whether owner facts are required/allowed. SELF
 * observations and mode 3 retain the RETAINED contract, including during STOP. */
static inline bool slio_rx_profile_valid(const struct slio_retained_facts *f, unsigned owner)
{
	if (f->result_kind != SLIO_RESULT_RX)
		return true;
	if (owner == 3) {
		if (f->status == SLIO_OK)
			return f->tx_owner && (SLIO_CRC_BODY(f->crc_state) == SLIO_CHECK_PASS
			                               ? (f->mic_state == SLIO_MIC_PASS ||
						          (f->mic_state == SLIO_MIC_NOT_CHECKED &&
						           f->reason == SLIO_REASON_DUPLICATE &&
						           (f->valid_flags & SLIO_VALID_COUNTERS)))
						       : f->mic_state == SLIO_MIC_NOT_CHECKED);
		return f->reason == SLIO_REASON_MIC_FAIL ? f->mic_state == SLIO_MIC_FAIL
		                                         : f->mic_state == SLIO_MIC_NOT_CHECKED;
	}
	if (f->mic_state != SLIO_MIC_NOT_CHECKED || (f->valid_flags & SLIO_VALID_COUNTERS))
		return false;
	if (owner == 2)
		return f->status != SLIO_OK || f->tx_owner;
	return !f->tx_owner && (owner ? (f->status != SLIO_OK || f->rx_owner) : !f->rx_owner);
}

enum {
	SLIO_RETAINED_FAULT_SLOT,
	SLIO_RETAINED_COMMAND_SLOT,
	SLIO_RETAINED_EVENT_SLOT,
	SLIO_RETAINED_PEER_SLOT,
	SLIO_RETAINED_SELF_SLOT,
	SLIO_RETAINED_RESULT_SLOTS
};
enum {
	SLIO_RETAINED_FREE,
	SLIO_RETAINED_RESERVED,
	SLIO_RETAINED_HELD,
	SLIO_RETAINED_ACKED
};
struct slio_retained_result_entry {
	struct slio_header identity;
	struct slio_result terminal;
	struct slio_ref context; /* admitted context, for a driver UNKNOWN only */
	u64 id;
	u32 token, copy_refs;
	u16 kind, state;
	bool accepted, producer_drained;
	bool late; /* PL record after a driver UNKNOWN: cleanup evidence only */
};
struct slio_retained_ledger {
	struct slio_retained_result_entry results[SLIO_RETAINED_RESULT_SLOTS];
	u64 next_result_id; /* zero means exhausted, never wrap into a reused ID */
	u32 subsequent_faults;
	bool quarantined;
};

static inline void
slio_retained_ledger_init(struct slio_retained_ledger *l, const struct slio_header *session)
{
	memset(l, 0, sizeof(*l));
	l->next_result_id = 2;
	l->results[SLIO_RETAINED_FAULT_SLOT].id = 1;
	l->results[SLIO_RETAINED_FAULT_SLOT].kind = SLIO_RESULT_FAULT;
	l->results[SLIO_RETAINED_FAULT_SLOT].state = SLIO_RETAINED_RESERVED;
	l->results[SLIO_RETAINED_FAULT_SLOT].identity = *session;
	slio_retained_header(
	        &l->results[SLIO_RETAINED_FAULT_SLOT].identity, SLIO_RESULT,
	        sizeof(struct slio_result));
}

static inline struct slio_retained_result_entry *
slio_retained_result_find(struct slio_retained_ledger *l, u64 id)
{
	unsigned int i;
	for (i = 0; id && i < SLIO_RETAINED_RESULT_SLOTS; i++)
		if (l->results[i].id == id)
			return &l->results[i];
	return NULL;
}

/* Only a definitive matched rejection (or a locally abandoned bundle that
 * never reached the doorbell) permits this path. Ambiguity requires UNKNOWN. */
static inline int
slio_retained_result_admission(struct slio_retained_ledger *l, u64 id, u32 token, bool accepted)
{
	struct slio_retained_result_entry *e = slio_retained_result_find(l, id);
	if (!e || id == 1 || e->token != token)
		return -ESTALE;
	if (e->state != SLIO_RETAINED_RESERVED || e->accepted)
		return -EALREADY;
	e->accepted = accepted;
	if (!accepted) {
		e->producer_drained = true;
		e->state =
		        SLIO_RETAINED_ACKED; /* ID stays retired even though no terminal exists. */
	}
	return 0;
}

/* The sole publisher. Return 1 for first publication, 0 for an already settled
 * identity. A late PL completion cannot mutate UNKNOWN, allocate or reclaim. */
static inline int slio_retained_result_settle(
        struct slio_retained_ledger *l, const struct slio_result *terminal, u32 token)
{
	struct slio_retained_result_entry *e =
	        slio_retained_result_find(l, le64_to_cpu(terminal->result_id));
	struct slio_retained_facts facts;
	if (!e || e->token != token || memcmp(&e->identity, &terminal->h, sizeof(e->identity)) ||
	    e->kind != le16_to_cpu(terminal->result_kind))
		return -ESTALE;
	if (e->state != SLIO_RETAINED_RESERVED)
		return 0;
	if (slio_retained_result_decode(&facts, terminal))
		return -EINVAL;
	e->terminal = *terminal;
	e->state = SLIO_RETAINED_HELD;
	if (facts.status == SLIO_UNKNOWN || e->kind == SLIO_RESULT_FAULT)
		l->quarantined = true;
	return 1;
}

/* A timeout/lost identity uses the reservation, never a fresh result ID.
 * Only positively observed facts may be supplied. Pending checks are not
 * terminal verdicts; retain completed nibbles and clear pending ones. */
static inline int slio_retained_result_unknown(
        struct slio_retained_ledger *l, u64 id, u32 token,
        const struct slio_retained_facts *observed, u32 reason)
{
	struct slio_retained_result_entry *e = slio_retained_result_find(l, id);
	struct slio_retained_facts f = *observed;
	struct slio_result terminal;
	u8 header = SLIO_CRC_HEADER(f.crc_state), body = SLIO_CRC_BODY(f.crc_state);
	int ret;
	if (!e || e->token != token)
		return -ESTALE;
	f.identity = e->identity;
	f.result_id = e->id;
	f.result_kind = e->kind;
	f.status = SLIO_UNKNOWN;
	f.reason = reason;
	f.producer = SLIO_PRODUCER_DRIVER;
	f.crc_state = SLIO_CRC_STATE(
	        header == SLIO_CHECK_PENDING ? 0 : header, body == SLIO_CHECK_PENDING ? 0 : body);
	if (f.mic_state == SLIO_MIC_PENDING)
		f.mic_state = SLIO_MIC_NOT_CHECKED;
	ret = slio_retained_result_encode(&terminal, &f);
	return ret ?: slio_retained_result_settle(l, &terminal, token);
}

/* ACK does not prove physical drain and does not release any FRAME. */
static inline int slio_retained_result_ack(struct slio_retained_ledger *l, u64 id)
{
	struct slio_retained_result_entry *e = slio_retained_result_find(l, id);
	if (!e)
		return id >= 2 && (!l->next_result_id || id < l->next_result_id) ? 0 : -ESTALE;
	if (e->state == SLIO_RETAINED_RESERVED)
		return -EAGAIN; /* An acceptance voucher cannot be consumed. */
	e->state = SLIO_RETAINED_ACKED;
	return 0;
}

struct slio_retained_stop_state {
	struct slio_stop request, result;
	bool pending, held, consumed, inhibited, quarantined;
};

/* STOP uses command_id as its independent monotonic token. Same-token replay
 * retains the original request/result, including after consumption. */
static inline int
slio_retained_stop_begin(struct slio_retained_stop_state *s, const struct slio_stop *request)
{
	struct slio_header canonical = request->h;
	u64 token = le64_to_cpu(request->h.command_id);
	u32 mode = le32_to_cpu(request->mode);
	slio_retained_header(&canonical, SLIO_STOP, sizeof(*request));
	if (!token || memcmp(&canonical, &request->h, sizeof(canonical)) ||
	    (mode != SLIO_QUIESCE && mode != SLIO_CLEAR_SESSION) ||
	    memchr_inv(&request->freeze_ack, 0, sizeof(*request) - 72))
		return -EINVAL;
	/* Tokens are monotonic within one binding identity; a later binding may
	 * start again only after the earlier result was consumed (bind waits). */
	if (s->request.h.command_id && request->h.session_id == s->request.h.session_id &&
	    request->h.epoch == s->request.h.epoch &&
	    request->h.profile_gen == s->request.h.profile_gen &&
	    request->h.domain_id == s->request.h.domain_id) {
		if (request->h.command_id == s->request.h.command_id)
			return memcmp(&s->request, request, sizeof(*request)) ? -EEXIST : 0;
		if (token <= le64_to_cpu(s->request.h.command_id))
			return -ESTALE;
	}
	if (s->pending || (s->held && !s->consumed))
		return -EAGAIN;
	s->request = *request;
	memset(&s->result, 0, sizeof(s->result));
	s->pending = s->inhibited = true;
	s->held = s->consumed = false;
	return 1;
}

static inline int
slio_retained_stop_settle(struct slio_retained_stop_state *s, const struct slio_stop *result)
{
	u32 participants = le32_to_cpu(result->participants);
	if (memcmp(&s->request.h, &result->h, sizeof(result->h)) ||
	    s->request.mode != result->mode || s->request.cause != result->cause)
		return -ESTALE;
	if (s->held)
		return 0;
	if (!s->pending || (participants & ~SLIO_PARTICIPANTS_ALL) ||
	    ((le32_to_cpu(result->freeze_ack) | le32_to_cpu(result->drain_ack) |
	      le32_to_cpu(result->clear_ack)) &
	     ~participants) ||
	    (le32_to_cpu(result->completion_flags) & ~0xfU) ||
	    !slio_retained_ref_valid(&result->last_event, SLIO_EVENT))
		return -EINVAL;
	s->result = *result;
	s->pending = false;
	s->held = true;
	if (result->fault ||
	    !(le32_to_cpu(result->completion_flags) & SLIO_COMPLETION_OWNERSHIP_DONE))
		s->quarantined = true;
	return 1;
}

/* CONTROL 7 only. ACK_RESULT never consumes STOP; no ordinary credit or
 * recursive result. No resume, quarantine clear or eligibility transition. */
static inline int
slio_retained_stop_consume(struct slio_retained_stop_state *s, const struct slio_control *c)
{
	struct slio_header canonical = c->h;
	slio_retained_header(&canonical, SLIO_CONTROL, sizeof(*c));
	if (memcmp(&canonical, &c->h, sizeof(canonical)) || !c->h.command_id ||
	    le32_to_cpu(c->opcode) != SLIO_CONSUME_STOP || c->op_flags || c->argument ||
	    le16_to_cpu(c->target.kind) != SLIO_STOP || c->target.reserved ||
	    le32_to_cpu(c->target.generation) != 1 || c->h.object_id != c->target.id ||
	    c->h.object_gen != c->target.generation)
		return -EINVAL;
	if (!c->target.id || c->target.id != s->request.h.command_id ||
	    c->h.session_id != s->request.h.session_id || c->h.epoch != s->request.h.epoch ||
	    c->h.profile_gen != s->request.h.profile_gen ||
	    c->h.domain_id != s->request.h.domain_id)
		return -ESTALE;
	if (!s->held)
		return -EAGAIN;
	s->consumed = true;
	return 0;
}

/* Phase 4 has no exact accepted/prepared timestamp. Compare the complete
 * canonical voucher/ordinary terminal, including every invalid/zero field. */
static inline bool slio_retained_receipt_valid(
        const struct slio_result *r, const struct slio_header *identity,
        const struct slio_ref *context, u64 id, u16 kind)
{
	struct slio_result expected = {
	        .h = *identity,
	        .result_id = cpu_to_le64(id),
	        .context_ref = *context,
	        .result_kind = cpu_to_le16(kind)};
	slio_retained_header(&expected.h, SLIO_RESULT, sizeof(expected));
	return id && (kind == SLIO_RESULT_ACCEPTANCE || kind == SLIO_RESULT_COMMAND) &&
	       !memcmp(r, &expected, sizeof(expected));
}

static inline bool
slio_retained_fault_valid(const struct slio_result *r, u64 session, u64 epoch, u32 profile)
{
	struct slio_result expected = {
	        .h = {.session_id = cpu_to_le64(session),
		      .epoch = cpu_to_le64(epoch),
		      .profile_gen = cpu_to_le32(profile),
		      .domain_id = cpu_to_le32(SLIO_DOMAIN_PREPACK)},
	        .result_id = cpu_to_le64(1),
	        .result_kind = cpu_to_le16(SLIO_RESULT_FAULT),
	        .status = cpu_to_le16(SLIO_UNKNOWN),
	        .reason = r->reason};
	u32 reason = le32_to_cpu(r->reason);
	slio_retained_header(&expected.h, SLIO_RESULT, sizeof(expected));
	return (reason == SLIO_REASON_CLOCK_FAULT || reason == SLIO_REASON_IO_FAULT ||
	        reason == SLIO_REASON_UNKNOWN_OWNERSHIP) &&
	       !memcmp(r, &expected, sizeof(expected));
}

/* Phase 7 single settler. The live submission paths allocate every ID and
 * enter it here before their reservation writes and doorbell; this ledger
 * never allocates. It is the only place a terminal becomes visible. */
static inline int slio_retained_result_track(
        struct slio_retained_ledger *l, unsigned int slot, const struct slio_header *identity,
        const struct slio_ref *context, u64 id, u32 token)
{
	struct slio_retained_result_entry *e;
	if (!slot || slot >= SLIO_RETAINED_RESULT_SLOTS || id < 2 || !token)
		return -EINVAL;
	if (l->quarantined)
		return -ESHUTDOWN;
	e = &l->results[slot];
	if (e->state == SLIO_RETAINED_RESERVED || e->state == SLIO_RETAINED_HELD || e->copy_refs)
		return -EAGAIN;
	memset(e, 0, sizeof(*e));
	e->id = id;
	e->identity = *identity;
	slio_retained_header(&e->identity, SLIO_RESULT, sizeof(e->terminal));
	e->context = *context;
	e->token = token;
	e->kind = slot == SLIO_RETAINED_COMMAND_SLOT ? SLIO_RESULT_COMMAND
	          : slot == SLIO_RETAINED_EVENT_SLOT ? SLIO_RESULT_EVENT
	                                             : SLIO_RESULT_RX;
	e->state = SLIO_RETAINED_RESERVED;
	return 0;
}

/* PL retired an unused RX reservation with its drained EVENT bundle. */
static inline int slio_retained_result_retire(struct slio_retained_ledger *l, u64 id)
{
	struct slio_retained_result_entry *e = slio_retained_result_find(l, id);
	if (!e || id == 1)
		return -ESTALE;
	if (e->state == SLIO_RETAINED_RESERVED) {
		e->state = SLIO_RETAINED_ACKED;
		e->producer_drained = true;
	}
	return 0;
}

/* Arbitrate one validated PL record. 1 = first publication, 0 = repeat.
 * *shown is the only record user space may see for this identity: after a
 * driver UNKNOWN, the late PL record is cleanup evidence and stays hidden. */
static inline int slio_retained_publish(
        struct slio_retained_ledger *l, const struct slio_result *pl,
        const struct slio_result **shown)
{
	struct slio_retained_result_entry *e =
	        slio_retained_result_find(l, le64_to_cpu(pl->result_id));
	int ret;
	if (!e)
		return -ESTALE;
	ret = slio_retained_result_settle(l, pl, e->token);
	if (ret < 0)
		return ret;
	if (!ret && memcmp(&e->terminal, pl, sizeof(*pl))) {
		/* An immutable PL record changed, or a retired ID came back. */
		if (le32_to_cpu(e->terminal.producer) != SLIO_PRODUCER_DRIVER)
			return -EPROTO;
		e->late = true;
	}
	*shown = &e->terminal;
	return ret;
}

/* Settle every open (reserved, possibly accepted) identity as a driver
 * UNKNOWN: producer 1, the proven reason, no time or validity field. The PL
 * fault slot is never synthesized. Returns the number newly settled. */
static inline int slio_retained_unknown_open(struct slio_retained_ledger *l, u32 reason)
{
	unsigned int i;
	int n = 0, ret;
	if (reason < SLIO_REASON_CLOCK_FAULT || reason > SLIO_REASON_UNKNOWN_OWNERSHIP)
		return -EINVAL;
	for (i = SLIO_RETAINED_COMMAND_SLOT; i < SLIO_RETAINED_RESULT_SLOTS; i++) {
		struct slio_retained_result_entry *e = &l->results[i];
		struct slio_retained_facts f = {.context_ref = e->context};
		if (!e->id || e->state != SLIO_RETAINED_RESERVED)
			continue;
		ret = slio_retained_result_unknown(l, e->id, e->token, &f, reason);
		if (ret < 0)
			return ret;
		n += ret;
	}
	return n;
}

/* The reason the driver can prove. Health bit 1 is the PL clock fault; a
 * transport/MMIO failure is IO_FAULT; anything else is lost ownership. */
static inline u32 slio_retained_cause(int error, u32 health)
{
	if (health & 2)
		return SLIO_REASON_CLOCK_FAULT;
	return error == -ETIMEDOUT || error == -EIO ? SLIO_REASON_IO_FAULT
	                                            : SLIO_REASON_UNKNOWN_OWNERSHIP;
}

/* Driver terminal bound, in samples after the accepted event_end. This is a
 * driver choice, not an advertised stop_budget: bound_valid stays clear. */
#define SLIO_RETAINED_TERMINAL_MARGIN (1ULL << 22)
static inline u32 slio_retained_overdue(u64 event_end, u64 now, u32 time_valid)
{
	if (!(time_valid & SLIO_TIME_SAMPLE))
		return SLIO_REASON_CLOCK_FAULT;
	return now >= event_end && now - event_end >= SLIO_RETAINED_TERMINAL_MARGIN
	               ? SLIO_REASON_UNKNOWN_OWNERSHIP
		       : 0;
}

/* Phase 6 request staging rules (STOP word_bad) plus a zero
 * object_id/gen: a STOP names no object. Exact current binding identity. */
static inline int
slio_retained_stop_request_valid(const struct slio_stop *r, u64 session, u64 epoch, u32 profile)
{
	struct slio_header canonical = r->h;
	u32 mode = le32_to_cpu(r->mode);
	slio_retained_header(&canonical, SLIO_STOP, sizeof(*r));
	if (memcmp(&canonical, &r->h, sizeof(canonical)) || !r->h.command_id || r->h.object_id ||
	    r->h.object_gen || le32_to_cpu(r->h.domain_id) != SLIO_DOMAIN_PREPACK ||
	    (mode != SLIO_QUIESCE && mode != SLIO_CLEAR_SESSION) ||
	    memchr_inv(&r->freeze_ack, 0, sizeof(*r) - offsetof(struct slio_stop, freeze_ack)))
		return -EINVAL;
	if (le64_to_cpu(r->h.session_id) != session || le64_to_cpu(r->h.epoch) != epoch ||
	    le32_to_cpu(r->h.profile_gen) != profile)
		return -ESTALE;
	return 0;
}

/* Byte-exact lifecycle result: words 0..17 echo, all participants, staged ack
 * monotonicity, completion bits 0/1 only and only on their evidence. */
static inline int
slio_retained_stop_result_valid(const struct slio_stop *req, const struct slio_stop *r)
{
	u32 f = le32_to_cpu(r->freeze_ack), d = le32_to_cpu(r->drain_ack);
	u32 c = le32_to_cpu(r->clear_ack), done = le32_to_cpu(r->completion_flags);
	u32 fault = le32_to_cpu(r->fault);
	bool clear = le32_to_cpu(req->mode) == SLIO_CLEAR_SESSION;
	if (memcmp(req, r, offsetof(struct slio_stop, freeze_ack)) ||
	    le32_to_cpu(r->participants) != SLIO_PARTICIPANTS_ALL ||
	    ((f | d | c) & ~SLIO_PARTICIPANTS_ALL) || (d && f != SLIO_PARTICIPANTS_ALL) ||
	    (c && (!clear || d != SLIO_PARTICIPANTS_ALL)) ||
	    (done & ~(SLIO_COMPLETION_OWNERSHIP_DONE | SLIO_COMPLETION_CLEANUP_DONE)) ||
	    ((done & SLIO_COMPLETION_OWNERSHIP_DONE) && d != SLIO_PARTICIPANTS_ALL) ||
	    ((done & SLIO_COMPLETION_CLEANUP_DONE) && c != SLIO_PARTICIPANTS_ALL) ||
	    (fault && (fault < SLIO_REASON_CLOCK_FAULT || fault > SLIO_REASON_UNKNOWN_OWNERSHIP)) ||
	    !slio_retained_ref_valid(&r->last_event, SLIO_EVENT))
		return -EPROTO;
	return 0;
}

/* IO participant contribution, committed by the STOP ioctl while it holds
 * the device mutex. FREEZE: the driver admission cut refuses kinds 3/5/6
 * before any MMIO. DRAIN: no other ioctl transport, staging or user copy is
 * in flight (mutex) and the collector is quiescent and parked (lifecycle,
 * slio_retained_io_contribution). CLEAR (mode 2 only): the driver dropped its object and
 * context tables. Evidence bit 0 (ownership): the driver is not quarantined,
 * so every PL-visible identity entered the ledger before its doorbell and none
 * is ambiguous. Bit 1 (cleanup): bit 0 plus the mode 2 table drop. A
 * quarantined driver (cause 22..24) commits that cause as the STOP fault. */
struct slio_retained_contribution {
	u32 freeze, drain, clear, evidence, fault;
};
static inline struct slio_retained_contribution slio_retained_stop_contribution(u32 mode, u32 cause)
{
	bool clear = mode == SLIO_CLEAR_SESSION;
	return (struct slio_retained_contribution){
	        .freeze = SLIO_PARTICIPANT_IO,
	        .drain = SLIO_PARTICIPANT_IO,
	        .clear = clear ? SLIO_PARTICIPANT_IO : 0,
	        .evidence = cause ? 0
		                  : SLIO_COMPLETION_OWNERSHIP_DONE |
		                            (clear ? SLIO_COMPLETION_CLEANUP_DONE : 0),
	        .fault = cause};
}

/* FETCH_STOP: target names the STOP (kind STOP, id = its command_id, gen 1);
 * queries carry no command/object identity. Served from the retained,
 * already validated kernel copy; never consumes. */
static inline int slio_retained_stop_fetch_valid(
        const struct slio_retained_stop_state *s, const struct slio_control *c)
{
	struct slio_header canonical = c->h;
	slio_retained_header(&canonical, SLIO_CONTROL, sizeof(*c));
	if (memcmp(&canonical, &c->h, sizeof(canonical)) || c->h.command_id || c->h.object_id ||
	    c->h.object_gen || le32_to_cpu(c->opcode) != SLIO_FETCH_STOP || c->op_flags ||
	    c->argument || le16_to_cpu(c->target.kind) != SLIO_STOP || c->target.reserved ||
	    le32_to_cpu(c->target.generation) != 1 || !c->target.id)
		return -EINVAL;
	if (!s->request.h.command_id)
		return -ENODATA;
	if (c->target.id != s->request.h.command_id || c->h.session_id != s->request.h.session_id ||
	    c->h.epoch != s->request.h.epoch || c->h.profile_gen != s->request.h.profile_gen ||
	    c->h.domain_id != s->request.h.domain_id)
		return -ESTALE;
	return s->held ? 0 : -EAGAIN;
}

/* Phase 6 binding rules: 0dc is refused while a STOP is busy; 0d8 waits for
 * consumption; until unbind kinds 3/5/6 are cut (PL code 6 reason 21). */
static inline int slio_retained_stop_clear_ok(const struct slio_retained_stop_state *s)
{
	return s->pending ? -EBUSY : 0;
}
static inline int slio_retained_stop_bind_ok(const struct slio_retained_stop_state *s)
{
	return s->pending || (s->held && !s->consumed) ? -EBUSY : 0;
}
static inline int slio_retained_stop_admit(const struct slio_retained_stop_state *s, u16 kind)
{
	return s->inhibited && (kind == SLIO_CONTEXT || kind == SLIO_SECURITY ||
	                        kind == SLIO_FRAME || kind == SLIO_EVENT)
	               ? -ESHUTDOWN
		       : 0;
}

/* RETAINED execution capacity stays one EVENT; kernel retention retains two RX pairs in PS.
 * tx_candidates comes from the PL register. One
 * independent STOP mailbox without a STOP bound: bound_valid bit 2 stays
 * clear and no restart without a rebind is promised. */
static inline void slio_retained_caps(struct slio_caps *caps)
{
	caps->selected_mode = cpu_to_le32(SLIO_IO_MODE_RETAINED);
	caps->event_slots = cpu_to_le16(1);
	caps->command_results = cpu_to_le16(1);
	caps->rx_results = caps->rx_slots = cpu_to_le16(4);
	caps->stop_mailboxes = cpu_to_le16(1);
	caps->active_ccm = 0;
	caps->bound_valid &= ~cpu_to_le32(4);
	caps->stop_budget = 0;
}

/* kernel retention application retention is independent of the single executing bundle.
 * Reserve a complete worst-case bundle before admission; no allocation or
 * application callback can prevent reception after the doorbell. */
#define SLIO_RETAINED_APP_BUNDLES 2U
#define SLIO_RETAINED_FRAME_BYTES 2208U
struct slio_retained_app_bundle {
	struct slio_header identity;
	struct slio_result results[3];
	struct slio_ref frames[2];
	struct slio_event_wait wait;
	struct slio_control release_pending[2];
	u64 ids[3];
	__le32 payload[2][SLIO_RETAINED_FRAME_BYTES / 4];
	u32 frame_bytes[2];
	unsigned int waiters;
	u8 published, seen, acked, frame_valid, frame_released;
	u8 hw_acked, hw_released;
	bool live, received, drained;
};
struct slio_retained_app_pool {
	struct slio_retained_app_bundle bundles[SLIO_RETAINED_APP_BUNDLES];
	unsigned int active; /* index + 1; zero means no hardware transaction */
};
static inline void slio_retained_app_gc(struct slio_retained_app_bundle *b)
{
	if (b->live && b->drained && !b->waiters && b->acked == b->published &&
	    b->frame_released == b->frame_valid)
		memzero_explicit(b, sizeof(*b));
}
static inline bool slio_retained_app_busy(const struct slio_retained_app_pool *p)
{
	unsigned int i;
	for (i = 0; i < SLIO_RETAINED_APP_BUNDLES; i++)
		if (p->bundles[i].live)
			return true;
	return false;
}
static inline int slio_retained_app_reserve(struct slio_retained_app_pool *p)
{
	unsigned int i;
	if (p->active)
		return -EAGAIN;
	for (i = 0; i < SLIO_RETAINED_APP_BUNDLES; i++) {
		struct slio_retained_app_bundle *b = &p->bundles[i];
		if (b->live)
			continue;
		memzero_explicit(b, sizeof(*b));
		b->live = true;
		p->active = i + 1;
		return 0;
	}
	return -EAGAIN;
}
/* A proven rejection is the only pre-reception way to abandon this credit. */
static inline void slio_retained_app_reject(struct slio_retained_app_pool *p)
{
	if (p->active) {
		memzero_explicit(&p->bundles[p->active - 1], sizeof(p->bundles[0]));
		p->active = 0;
	}
}
static inline struct slio_retained_app_bundle *
slio_retained_app_result(struct slio_retained_app_pool *p, u64 id, unsigned int *index)
{
	struct slio_retained_app_bundle *found = NULL;
	u64 oldest = U64_MAX;
	unsigned int i, j;
	for (i = 0; i < SLIO_RETAINED_APP_BUNDLES; i++) {
		struct slio_retained_app_bundle *b = &p->bundles[i];
		if (!b->live)
			continue;
		for (j = 0; j < 3; j++) {
			if (id ? b->ids[j] != id
			       : !(b->published & (1U << j)) || (b->acked & (1U << j)))
				continue;
			if (id || b->ids[j] < oldest) {
				oldest = b->ids[j];
				found = b;
				*index = j;
			}
		}
	}
	return found;
}
static inline struct slio_retained_app_bundle *slio_retained_app_frame(
        struct slio_retained_app_pool *p, const struct slio_ref *ref, unsigned int *index)
{
	unsigned int i, j;
	for (i = 0; i < SLIO_RETAINED_APP_BUNDLES; i++) {
		struct slio_retained_app_bundle *b = &p->bundles[i];
		for (j = 0; b->live && j < 2; j++)
			if (ref->id && !memcmp(ref, &b->frames[j], sizeof(*ref))) {
				*index = j;
				return b;
			}
	}
	return NULL;
}
/* User ACK never touches the hardware. RELEASE-first remains pending until
 * that frame's RESULT is ACKed; retry does not require a newer public ID. */
static inline int
slio_retained_app_dispose(struct slio_retained_app_bundle *b, unsigned int i, bool frame)
{
	u8 bit = 1U << i;
	if (frame) {
		if (!(b->frame_valid & bit) || !(b->seen & (bit << 1)))
			return -ESTALE;
		if (!(b->acked & (bit << 1)))
			return -EAGAIN;
		b->frame_released |= bit;
		memzero_explicit(b->payload[i], sizeof(b->payload[i]));
	} else {
		if (!(b->published & bit) || !(b->seen & bit))
			return -EAGAIN;
		b->acked |= bit;
	}
	slio_retained_app_gc(b);
	return 0;
}
static inline bool slio_retained_app_readable(const struct slio_retained_app_pool *p)
{
	unsigned int i;
	for (i = 0; i < SLIO_RETAINED_APP_BUNDLES; i++) {
		const struct slio_retained_app_bundle *b = &p->bundles[i];
		if (b->live &&
		    ((b->published & ~b->acked) || (b->frame_valid & ~b->frame_released)))
			return true;
	}
	return false;
}
/* Snapshot pages contain the oldest two outstanding frame identities.
 * Re-reading after disposal exposes the next page without changing the ABI. */
static inline void
slio_retained_app_frames(const struct slio_retained_app_pool *p, struct slio_ref out[2])
{
	unsigned int i, j;
	memset(out, 0, sizeof(struct slio_ref) * 2);
	for (i = 0; i < SLIO_RETAINED_APP_BUNDLES; i++) {
		const struct slio_retained_app_bundle *b = &p->bundles[i];
		for (j = 0; b->live && j < 2; j++) {
			const struct slio_ref *f = &b->frames[j];
			if (!(b->frame_valid & (1U << j)) || (b->frame_released & (1U << j)))
				continue;
			if (!out[0].id || le64_to_cpu(f->id) < le64_to_cpu(out[0].id)) {
				out[1] = out[0];
				out[0] = *f;
			} else if (!out[1].id || le64_to_cpu(f->id) < le64_to_cpu(out[1].id))
				out[1] = *f;
		}
	}
}

/* Device-lifetime RETAINED owner state: survives unbind, END_SESSION and close so
 * an unconsumed STOP result stays fetchable and consumable. Phase 8 fields
 * are written under the device mutex; poll reads them without it (single
 * words, re-evaluated after every wake). */
struct slio_retained_state {
	struct slio_transport_state *transport;
	struct slio_retained_app_pool app;
	struct slio_retained_ledger ledger;
	struct slio_retained_stop_state stop;
	struct slio_control release_pending[2]; /* exact live RX RELEASE across EAGAIN */
	u64 event_end, event_accepted_ns, bound_checked_ns;
	unsigned int peer_rx_owner;
	u32 stop_token, cause;   /* cause: first proven 22..24, zero if none */
	u32 drained_token;       /* STOP token whose DRAIN bit 6 was committed */
	u32 collect_interval_us; /* driver choice, not advertised, not a bound */
	bool collector_armed;    /* a pass is scheduled or running */
	bool collect_in_pass;
	bool rx_unsettled; /* last pass: PL held RX results the ledger had not */
	bool retained;     /* binding kept after its owner closed (orphan) */
	bool recovery;     /* the open fd is a recovery-only reopen */
	bool pinned;       /* retention took rx->orphan_pin; dropped at END_SESSION */
	/* Other software STOP participants (LMAC/SEC/RADIO on PS), OR-merged
	 * into the single IO commit. Always zero in this image. */
	struct slio_retained_contribution extra;
};

/* Phase 8 pure rules (retained result lifecycle design phase row 8). No MMIO, locking or copies. */

/* The caller already validated the live FRAME and binding. RELEASE-first
 * can leave an intent in PL until ACK; its exact request may complete after
 * that ACK advances the command watermark. Never lower the watermark or
 * admit changed bytes under the retained command identity. A recovery owner
 * may instead use a fresh command above the watermark for this same frame. */
static inline int slio_retained_release_begin(
        struct slio_control *pending, const struct slio_control *request, u64 *high)
{
	u64 command = le64_to_cpu(request->h.command_id);
	if (pending->h.command_id == request->h.command_id && pending->h.command_id)
		return memcmp(pending, request, sizeof(*request)) ? -EEXIST : 0;
	if (command <= *high)
		return -ESTALE;
	*high = command;
	*pending = *request;
	return 0;
}

/* An identity whose terminal can still appear: reserved after its doorbell.
 * The fault record (slot 0) stays reserved for the binding and is not one. */
static inline bool slio_retained_open(const struct slio_retained_ledger *l)
{
	unsigned int i;
	for (i = SLIO_RETAINED_COMMAND_SLOT; i < SLIO_RETAINED_RESULT_SLOTS; i++)
		if (l->results[i].id && l->results[i].state == SLIO_RETAINED_RESERVED)
			return true;
	return false;
}

static inline bool slio_retained_reserved(const struct slio_retained_ledger *l, unsigned int slot)
{
	return l->results[slot].id && l->results[slot].state == SLIO_RETAINED_RESERVED;
}
/* The collector runs only while an EVENT, ordinary command or STOP is open
 * on a bound, attached RETAINED session; it stops when nothing is open. Once the
 * EVENT terminal exists the PL has published its whole bundle, so a still
 * reserved RX identity is open only while the PL holds more RX results than
 * the ledger settled (rx_unsettled, refreshed by each pass), or for UNKNOWN
 * arbitration after a quarantine. */
static inline bool slio_retained_collect_needed(
        const struct slio_retained_state *m, bool bound, bool detached, bool quarantined)
{
	const struct slio_retained_ledger *l = &m->ledger;
	bool rx = slio_retained_reserved(l, SLIO_RETAINED_PEER_SLOT) ||
	          slio_retained_reserved(l, SLIO_RETAINED_SELF_SLOT);
	if (!bound || detached)
		return false;
	return m->stop.pending || (m->app.active && !quarantined && !l->quarantined) ||
	       slio_retained_reserved(l, SLIO_RETAINED_COMMAND_SLOT) ||
	       slio_retained_reserved(l, SLIO_RETAINED_EVENT_SLOT) ||
	       (rx && (m->rx_unsettled || quarantined || l->quarantined));
}

/* DRAIN bit 6 was committed for the outstanding STOP: no collector transport
 * until that token publishes (reads of the published STOP stay allowed). */
static inline bool slio_retained_parked(const struct slio_retained_state *m)
{
	return m->stop.pending && m->drained_token && m->drained_token == m->stop_token;
}

/* Quiescence proof for DRAIN bit 6, evaluated by the STOP path while it
 * holds the device mutex: the admission cut is in place, no collector pass
 * is inside its critical section and no retained copy reference is live.
 * Every collector MMIO and every ioctl user copy runs under that mutex. */
static inline bool slio_retained_drain_quiet(const struct slio_retained_state *m)
{
	unsigned int i;
	if (!m->stop.inhibited || m->collect_in_pass)
		return false;
	for (i = 0; i < SLIO_RETAINED_RESULT_SLOTS; i++)
		if (m->ledger.results[i].copy_refs)
			return false;
	return true;
}

/* The IO participant's evidence for the single 0x210 commit: FREEZE once the
 * admission cut exists, DRAIN and completion evidence only when quiet. */
static inline struct slio_retained_contribution
slio_retained_io_contribution(const struct slio_retained_state *m, u32 mode, u32 cause)
{
	struct slio_retained_contribution w = slio_retained_stop_contribution(mode, cause);
	if (!m->stop.inhibited)
		w.freeze = 0;
	if (!slio_retained_drain_quiet(m))
		w.drain = w.clear = w.evidence = 0;
	return w;
}

/* Level-triggered poll mask, mapped to EPOLL* by slio_poll. */
enum {
	SLIO_RETAINED_POLL_IN = 1,
	SLIO_RETAINED_POLL_ERR = 2,
	SLIO_RETAINED_POLL_HUP = 4
};
static inline u32 slio_retained_poll_mask(
        const struct slio_retained_state *m, bool quarantined, bool detached, u32 frames_live)
{
	u32 mask = 0;
	unsigned int i;
	if (detached)
		return SLIO_RETAINED_POLL_HUP;
	/* EVENT/RX visibility belongs to the application pool. A physical
	 * ledger entry may stay HELD after application ACK, especially after
	 * quarantine; it must not keep poll readable forever. */
	for (i = 0; i < SLIO_RETAINED_EVENT_SLOT; i++)
		if (m->ledger.results[i].state == SLIO_RETAINED_HELD)
			mask = SLIO_RETAINED_POLL_IN;
	if ((m->stop.held && !m->stop.consumed) || frames_live ||
	    slio_retained_app_readable(&m->app))
		mask = SLIO_RETAINED_POLL_IN;
	if (quarantined || m->ledger.quarantined)
		mask |= SLIO_RETAINED_POLL_ERR;
	return mask;
}

/* Open admission. 1 = recovery-only reopen of the retained binding (same
 * session and epoch, also when quarantined), 0 = ordinary open. */
static inline int slio_retained_open_mode(
        const struct slio_retained_state *m, bool opened, bool detached, bool quarantined,
        u64 session)
{
	if (opened || detached)
		return -EBUSY;
	if (m && m->retained)
		return 1;
	if (quarantined)
		return -ESHUTDOWN;
	return session == U64_MAX ? -EOVERFLOW : 0;
}

/* Recovery-only reopen: retrieval, disposal, STOP and END_SESSION. No
 * submission, MODE, BIND, CANCEL or legacy PREPARE: nothing can transmit. */
static inline int slio_retained_recovery_admit(unsigned int cmd, u16 kind, u32 opcode)
{
	if (cmd == SLE_IO_INFO || cmd == SLE_IO_FETCH || cmd == SLE_IO_STOP)
		return 0;
	if (cmd == SLE_IO_EXEC && kind == SLIO_CONTROL &&
	    (opcode == SLIO_ACK_RESULT || opcode == SLIO_RELEASE_OBJECT ||
	     opcode == SLIO_CONSUME_STOP || opcode == SLIO_END_SESSION))
		return 0;
	return -EPERM;
}

/* END_SESSION prerequisites: nothing open or unacknowledged, every delivered
 * frame released, no busy STOP and, for a recovery fd, the STOP consumed. */
static inline int slio_retained_end_ok(
        const struct slio_retained_state *m, bool event_pending, bool command_pending,
        u32 frames_live)
{
	unsigned int i;
	if (m->ledger.quarantined)
		return -ESHUTDOWN;
	if (slio_retained_stop_clear_ok(&m->stop) ||
	    (m->recovery && m->stop.held && !m->stop.consumed))
		return -EBUSY;
	if (event_pending || command_pending || frames_live || slio_retained_open(&m->ledger) ||
	    slio_retained_app_busy(&m->app))
		return -EBUSY;
	for (i = 0; i < SLIO_RETAINED_RESULT_SLOTS; i++)
		if (m->ledger.results[i].state == SLIO_RETAINED_HELD ||
		    m->ledger.results[i].copy_refs)
			return -EBUSY;
	return 0;
}

static int slio_unknown(struct pl_io_rx *rx, int error)
{
	struct slio_retained_state *m = rx->io_retained_state;
	/* Record the first provable cause; open identities settle from it. */
	if (m && !m->cause) {
		u32 health = readl(rx->io + SLIO_REG_HEALTH);
		m->cause = slio_retained_cause(error, (health & 1) << 1);
	}
	if (m)
		m->ledger.quarantined = true;
	if (rx->info.owner == PL_IO_QUARANTINED)
		return error;
	writel(1, rx->io + SLIO_K_QUARANTINE);
	readl(rx->io + SLIO_K_QUARANTINE);
	dev_err(rx->dev, "sle-io session %llu quarantined: %d; completion unknown\n",
	        (unsigned long long)rx->io_session, error);
	return pl_io_phy_unknown(rx, error);
}
/* Quarantine with an explicitly proven reason (22..24). */
static int slio_retained_fail(struct pl_io_rx *rx, int error, u32 reason)
{
	if (!rx->io_retained_state->cause)
		rx->io_retained_state->cause = reason;
	return slio_unknown(rx, error);
}
static bool slio_retained_quarantined(struct pl_io_rx *rx)
{
	return rx->info.owner == PL_IO_QUARANTINED || rx->io_retained_state->ledger.quarantined;
}
/* Called under the device mutex: identities only, no MMIO or ownership change.
 * A delivered frame remains discoverable after its RESULT was ACKed. */
static void slio_retained_recovery_snapshot(struct pl_io_rx *rx, struct slio_recovery *out)
{
	struct slio_retained_state *m = rx->io_retained_state;
	u64 stop_command = le64_to_cpu(m->stop.request.h.command_id);
	unsigned int i;
	memset(out, 0, sizeof(*out));
	out->h.epoch = cpu_to_le64(rx->io_epoch);
	out->h.profile_gen = cpu_to_le32(rx->io_profile_gen);
	out->h.domain_id = cpu_to_le32(SLIO_DOMAIN_PREPACK);
	out->command_high =
	        cpu_to_le64(rx->io_command > stop_command ? rx->io_command : stop_command);
	for (i = 0; i < 2; i++)
		if (rx->io_retained_frame_live & (1U << i))
			out->frames[i] = rx->io_retained_frames[i];
	if (slio_retained_app_busy(&m->app))
		slio_retained_app_frames(&m->app, out->frames);
	if ((m->stop.pending || m->stop.held) && !m->stop.consumed)
		out->stop = (struct slio_ref){
		        .id = m->stop.request.h.command_id,
		        .generation = cpu_to_le32(1),
		        .kind = cpu_to_le16(SLIO_STOP)};
	out->flags = cpu_to_le32(
	        (rx->io_event_pending ? 1 : 0) | (rx->io_retained_command_pending ? 2 : 0) |
	        (slio_retained_quarantined(rx) ? 4 : 0));
	out->h.kind = cpu_to_le16(SLIO_RECOVERY);
	out->h.schema = cpu_to_le16(SLIO_SCHEMA);
	out->h.bytes = cpu_to_le32(sizeof(*out));
	out->h.session_id = cpu_to_le64(rx->io_session);
}
/* The open fd is a recovery-only reopen (slio_retained_recovery_admit). */
static bool slio_retained_recovering(const struct pl_io_rx *rx)
{
	return rx->io_retained_state && rx->io_retained_state->recovery;
}
/* Publish only the committed slot while holding the ioctl mutex. */
static void slio_schedule_observe(struct pl_io_rx *rx, u32 status)
{
	rx->io_schedule_inflight = !!(status & SLIO_SCHEDULE_PENDING);
	if (rx->io_resident_capable && rx->io_tx_lmac)
		rx->io_active_link = SLIO_SCHEDULE_ACTIVE_SLOT(status);
}
static bool slio_schedule_inflight(struct pl_io_rx *rx)
{
	if (rx->io_schedule_inflight || (rx->io_resident_capable && rx->io_bound && rx->io_tx_lmac))
		slio_schedule_observe(rx, readl(rx->io + SLIO_K_SCHEDULE_STATUS));
	return rx->io_schedule_inflight;
}
static void slio_retained_unretain(struct pl_io_rx *rx);
static u32 slio_sec_caps(struct pl_io_rx *rx);
#ifdef __KERNEL__
static int slio_dma_stop(struct pl_io_rx *rx, bool stop_acked);
static void slio_dma_free(struct pl_io_rx *rx);
static int slio_dma_start(struct pl_io_rx *rx);
#endif
static int slio_transport_end(struct pl_io_rx *rx);
static void slio_transport_forget_link(struct pl_io_rx *rx, u32 slot);
static int slio_transport_time(struct pl_io_rx *rx, struct slio_time *time, u32 *drops);
static int slio_transport_bind(struct pl_io_rx *rx, const struct slio_control *c, u64 *epoch);
static int
slio_transport_exec(struct pl_io_rx *rx, const struct slio_header *h, struct slio_xfer *x);
static int slio_transport_event_window(struct pl_io_rx *rx, const struct slio_event *e);
static int slio_transport_event_submit(struct pl_io_rx *rx, struct slio_event_submit *s);
static int slio_transport_cancel(
        struct pl_io_rx *rx, const struct slio_header *h, u32 *ack, struct slio_reject *reject);
static void slio_transport_collect(struct pl_io_rx *rx);
static bool slio_transport_failed(struct pl_io_rx *rx);
static int slio_transport_stop(struct pl_io_rx *rx, const struct slio_stop *request, u32 token);
static int slio_transport_stop_read(struct pl_io_rx *rx, struct slio_stop *r);
static int slio_transport_wait(struct pl_io_rx *rx, struct slio_event_wait *w);
static void slio_fastlock_clear(struct pl_io_rx *rx);
static bool slio_fastlock_idle(struct pl_io_rx *rx);
/* END_SESSION and the close of an unbound or non-RETAINED owner share this drain
 * fence. A bound RETAINED owner is retained at close instead (slio_close). */
static int slio_clear(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;
	int ret;
	if (rx->info.owner == PL_IO_QUARANTINED)
		return -ESHUTDOWN;
	if (rx->io_radio_token && !slio_fastlock_idle(rx))
		return -EBUSY;
	/* END_SESSION is legal only after disposal and STOP consumption. */
	if (rx->io_mode == SLIO_IO_MODE_RETAINED && rx->io_bound) {
		ret = slio_retained_end_ok(
		        m, rx->io_event_pending, rx->io_retained_command_pending,
		        rx->io_retained_frame_live);
		if (ret)
			return ret;
		if (((readl(rx->io + SLIO_REG_STATUS) & 16) &&
		     readl(rx->io + SLIO_REG_STOP_ACK) != m->stop_token) ||
		    (readl(rx->io + SLIO_REG_IRQ) & 5))
			return -EBUSY;
	}
	if (!rx->io_bound)
		return 0;
	ret = slio_transport_end(rx);
	if (ret)
		return ret;
	rx->io_event_pending = false;
	rx->io_event_high = rx->io_event_id = rx->io_event_command = rx->io_event_schedule = 0;
	rx->io_bound = false;
	slio_fastlock_clear(rx);
	memset(&rx->io_phy_instant, 0, sizeof(rx->io_phy_instant));
	rx->io_phy_first_event = false;
	memset(rx->io_sec_slots, 0, sizeof(rx->io_sec_slots));
	rx->io_sec_job.tag = 0;
	rx->io_schedule_inflight = false;
	m->stop.inhibited = false; /* The PL cut ends with the binding; a held result stays. */
	rx->io_epoch = 0;
	rx->io_command = 0;
	memset(rx->io_object_high, 0, sizeof(rx->io_object_high));
	memset(rx->io_links, 0, sizeof(rx->io_links));
	rx->io_resident_session = false;
	rx->io_active_link = 0;
	if (m && m->retained)
		slio_retained_unretain(rx); /* proven END_SESSION ends the orphan */
	return 0;
}
static void slio_write64(struct pl_io_rx *rx, u32 reg, u64 value)
{
	writel(lower_32_bits(value), rx->io + reg);
	writel(upper_32_bits(value), rx->io + reg + 4);
}
#include "pl_io_fastlock.h"
/* Synchronous CONTROL transport, in tb_control.sv submit_words order.
 * All callers hold the device mutex, including response copying. */
/* Reserve and retain identity before any MMIO can expose a modifying command.
 * No PL identity allocator. A rejected/ambiguous attempt never reuses its ID. */
static int
slio_retained_ordinary_reserve(struct pl_io_rx *rx, const struct slio_header *h, u32 token)
{
	u16 kind = le16_to_cpu(h->kind);
	struct slio_ref context = {0};
	int ret;
	if (rx->io_retained_command_pending)
		return -EAGAIN;
	if (!rx->io_retained_next || rx->io_retained_next >= (1ULL << 63))
		return -EOVERFLOW;
	if (kind == SLIO_CONTEXT)
		context = (struct slio_ref){
		        .id = h->object_id,
		        .generation = h->object_gen,
		        .kind = cpu_to_le16(SLIO_CONTEXT)};
	else if (kind == SLIO_FRAME)
		context = ((const struct slio_frame *)h)->context_ref;
	/* The settler ledger entry precedes every reservation write. */
	ret = slio_retained_result_track(
	        &rx->io_retained_state->ledger, SLIO_RETAINED_COMMAND_SLOT, h, &context,
	        rx->io_retained_next, token);
	if (ret)
		return ret;
	rx->io_retained_command_identity = *h;
	rx->io_retained_command_context = context;
	rx->io_retained_command_id = rx->io_retained_next++;
	rx->io_retained_command_pending = true;
	rx->io_retained_command_fetched = false;
	rx->io_command = le64_to_cpu(h->command_id);
	return 0;
}

/* Queries do not carry a command identity. QUERY_COMMAND resolves the retained
 * ordinary ledger entry; general QUERY/UNKNOWN, CONTROL 7 and STOP remain later work. */
static int
slio_retained_control_valid(struct pl_io_rx *rx, const struct slio_control *c, bool fetch)
{
	const struct slio_header *h = &c->h;
	u32 op = le32_to_cpu(c->opcode);
	bool query = fetch && op == SLIO_QUERY_COMMAND;
	if (le16_to_cpu(h->kind) != SLIO_CONTROL || le16_to_cpu(h->schema) != SLIO_SCHEMA ||
	    le32_to_cpu(h->bytes) != sizeof(*c) || h->flags || h->reserved0 || h->reserved1 ||
	    le32_to_cpu(h->domain_id) != SLIO_DOMAIN_PREPACK || c->op_flags ||
	    (!query && c->argument) || c->target.reserved)
		return -EINVAL;
	if (!rx->io_bound || le64_to_cpu(h->session_id) != rx->io_session ||
	    le64_to_cpu(h->epoch) != rx->io_epoch ||
	    le32_to_cpu(h->profile_gen) != rx->io_profile_gen)
		return -ESTALE;
	if (fetch) {
		if (op != SLIO_FETCH_RESULT && op != SLIO_FETCH_OBJECT && !query)
			return -EOPNOTSUPP;
		if (h->command_id || h->object_id || h->object_gen)
			return -EINVAL;
		if (query)
			return c->argument && !memchr_inv(&c->target, 0, sizeof(c->target))
			               ? 0
				       : -EINVAL;
	} else {
		if (op != SLIO_ACK_RESULT && op != SLIO_RELEASE_OBJECT)
			return -EOPNOTSUPP;
		if (!h->command_id || h->object_id != c->target.id ||
		    h->object_gen != c->target.generation || !c->target.id)
			return -EINVAL;
	}
	if (op == SLIO_FETCH_RESULT || op == SLIO_ACK_RESULT)
		return le16_to_cpu(c->target.kind) == SLIO_RESULT && !c->target.generation
		               ? 0
			       : -EINVAL;
	return le16_to_cpu(c->target.kind) == SLIO_FRAME && c->target.id &&
	                       le32_to_cpu(c->target.generation) == 1
	               ? 0
		       : -EINVAL;
}

static void slio_retained_drain_complete(struct pl_io_rx *rx)
{
	/* Once the EVENT RESULT exists, the formatter has closed/drained RX and
	 * published the entire bundle. Zero counts now also retire unused IDs. */
	if ((rx->io_retained_acked & 1) && !rx->io_retained_frame_live &&
	    !readl(rx->io + SLIO_REG_COMMAND_RESULTS) && !readl(rx->io + SLIO_REG_RX_RESULTS)) {
		rx->io_event_pending = false;
		/* Unpublished RX reservations were retired with the bundle. */
		slio_retained_result_retire(&rx->io_retained_state->ledger, rx->io_retained_ids[1]);
		slio_retained_result_retire(&rx->io_retained_state->ledger, rx->io_retained_ids[2]);
	}
}

/* Validate one PL RESULT byte for byte against the pre-doorbell identities.
 * Returns the settler slot, or a negative error after quarantine. */
static int
slio_retained_pl_result(struct pl_io_rx *rx, const struct slio_result *r, u32 bytes, u64 target)
{
	struct slio_retained_facts facts;
	const struct slio_retained_result_entry *e;
	u64 id = le64_to_cpu(r->result_id);
	u32 i;
	if (bytes != sizeof(*r) || (target && target != id))
		return slio_unknown(rx, -EPROTO);
	if (rx->io_retained_command_pending && id == rx->io_retained_command_id)
		return slio_retained_receipt_valid(
		               r, &rx->io_retained_command_identity,
		               &rx->io_retained_command_context, id, SLIO_RESULT_COMMAND)
		               ? SLIO_RETAINED_COMMAND_SLOT
			       : slio_unknown(rx, -EPROTO);
	if (id == 1)
		return slio_retained_fault_valid(
		               r, rx->io_session, rx->io_epoch, rx->io_profile_gen)
		               ? SLIO_RETAINED_FAULT_SLOT
			       : slio_unknown(rx, -EPROTO);
	for (i = 0; i < 3 && id != rx->io_retained_ids[i]; i++) {
	}
	/* The admitted context ref (validated against io_context at submit) is
	 * retained in the ledger: a mode 2 STOP drops io_context, not results. */
	e = slio_retained_result_find(&rx->io_retained_state->ledger, id);
	if (i == 3 || !e || slio_retained_result_decode(&facts, r) ||
	    !slio_rx_profile_valid(&facts, i == 1 ? rx->io_retained_state->peer_rx_owner : 0) ||
	    memcmp(&r->h, &rx->io_retained_identity, sizeof(r->h)) ||
	    le16_to_cpu(r->result_kind) != (i ? SLIO_RESULT_RX : SLIO_RESULT_EVENT) ||
	    memcmp(&r->context_ref, &e->context, sizeof(r->context_ref)) ||
	    (r->rx_frame_ref.id && (!i || memcmp(&r->rx_frame_ref, &rx->io_retained_frames[i - 1],
	                                         sizeof(struct slio_ref))))) {
		dev_err(rx->dev,
		        "sle-io invalid RESULT id=%llu kind=%u status=%u reason=%u flags=%#x link=%#x seq=%llu\n",
		        (unsigned long long)id, le16_to_cpu(r->result_kind), le16_to_cpu(r->status),
		        le32_to_cpu(r->reason), le32_to_cpu(r->valid_flags), r->link_bits,
		        (unsigned long long)le64_to_cpu(r->link_state_seq));
		print_hex_dump(
		        KERN_ERR, "sle-io RESULT: ", DUMP_PREFIX_OFFSET, 16, 4, r, sizeof(*r),
		        false);
		return slio_unknown(rx, -EPROTO);
	}
	return SLIO_RETAINED_EVENT_SLOT + i;
}

/* Live per-identity bookkeeping follows only the record user space is shown. */
static void slio_retained_shown(struct pl_io_rx *rx, unsigned int slot, const struct slio_result *r)
{
	unsigned int i = slot - SLIO_RETAINED_EVENT_SLOT;
	if (slot == SLIO_RETAINED_FAULT_SLOT) {
		rx->io_retained_fault_result = *r;
		rx->io_retained_fault_fetched = true;
	} else if (slot == SLIO_RETAINED_COMMAND_SLOT) {
		rx->io_retained_command_result = *r;
		rx->io_retained_command_fetched = true;
	} else {
		if (r->rx_frame_ref.id) {
			rx->io_retained_frame_seen |= 1U << (i - 1);
			rx->io_retained_frame_live |= 1U << (i - 1);
		}
		rx->io_retained_results[i] = *r;
		rx->io_retained_fetched |= 1U << i;
	}
}

/* No EVENT terminal within the driver bound: one TIME snapshot compared with
 * the accepted event_end. It only selects the proven reason; the snapshot is
 * never copied into any RESULT. Gated so a normal event never pays for it. */
#define SLIO_RETAINED_TERMINAL_CHECK_NS (100ULL * NSEC_PER_MSEC)
static void slio_retained_bound_check(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_retained_result_entry *e = &m->ledger.results[SLIO_RETAINED_EVENT_SLOT];
	struct slio_time t;
	u32 reason;
	if (!rx->io_event_pending || e->state != SLIO_RETAINED_RESERVED || !e->accepted ||
	    ktime_get_ns() - m->event_accepted_ns < SLIO_RETAINED_TERMINAL_CHECK_NS)
		return;
	if (slio_transport_time(rx, &t, NULL)) {
		slio_retained_fail(rx, -EIO, SLIO_REASON_IO_FAULT);
		return;
	}
	reason = slio_retained_overdue(
	        m->event_end, le64_to_cpu(t.now_sample), le32_to_cpu(t.valid_flags));
	if (reason)
		slio_retained_fail(rx, -ETIMEDOUT, reason);
}

/* Read and settle a published STOP result; no wait. */
static int slio_retained_stop_read(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_stop result;
	int ret;

	if (slio_transport_stop_read(rx, &result))
		return slio_retained_fail(rx, -EPROTO, SLIO_REASON_UNKNOWN_OWNERSHIP);
	if (slio_retained_stop_result_valid(&m->stop.request, &result))
		return slio_retained_fail(rx, -EPROTO, SLIO_REASON_UNKNOWN_OWNERSHIP);
	ret = slio_dma_stop(rx, true);
	if (ret)
		return ret;
	if (slio_retained_stop_settle(&m->stop, &result) < 0)
		return slio_retained_fail(rx, -EPROTO, SLIO_REASON_UNKNOWN_OWNERSHIP);
	if (result.fault)
		slio_retained_fail(rx, -ECANCELED, le32_to_cpu(result.fault));
	return 0;
}

static int slio_event_wait_active(struct pl_io_rx *rx, struct slio_event_wait *w);
/* Called under the device mutex after the collector settled actual facts.
 * Three commits: copy bytes, acknowledge physical retirement, reuse the live
 * ledger. Public application ACK/RELEASE never supplies retirement evidence. */
/* The poll fallback schedules one pass at a time. In IRQ mode the watchdog
 * checks the terminal bound and retries a temporarily busy result port. */
#define SLIO_RETAINED_COLLECT_US 250U
#define SLIO_RETAINED_TERMINAL_RECHECK_NS (1ULL * NSEC_PER_MSEC)
#define SLIO_RETAINED_WATCHDOG_MS 100U

static void slio_retained_wake(struct pl_io_rx *rx)
{
	WRITE_ONCE(rx->io_wait_seq, rx->io_wait_seq + 1);
	wake_up_all(&rx->io_wait);
}

static bool slio_retained_collection_active(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;

	return m && rx->io_mode == SLIO_IO_MODE_RETAINED &&
	       slio_retained_collect_needed(
	               m, rx->io_bound, rx->detached, slio_retained_quarantined(rx));
}

static bool slio_retained_irq_results(struct pl_io_rx *rx, bool needed)
{
	return rx->io_bound && rx->io_mode == SLIO_IO_MODE_RETAINED &&
	       (needed || !slio_retained_quarantined(rx)) && !slio_transport_failed(rx) &&
	       !slio_retained_parked(rx->io_retained_state);
}

/* Device mutex held. Rearm serviced levels only when the consumer can drain
 * them. STOP remains asserted until explicit UAPI consumption. */
static void slio_retained_irq_rearm(struct pl_io_rx *rx, bool results, bool collected)
{
	struct slio_retained_state *m = rx->io_retained_state;
	unsigned long flags;
	u32 level = 0;

	if (results)
		level |= SLIO_IRQ_RESULT | SLIO_IRQ_FAULT;
	if (m->stop.pending)
		level |= SLIO_IRQ_STOP;
	spin_lock_irqsave(&rx->io_irq_lock, flags);
	if (collected)
		rx->io_irq_blocked &= ~(SLIO_IRQ_RESULT | SLIO_IRQ_FAULT);
	if (!m->stop.pending)
		rx->io_irq_blocked &= ~SLIO_IRQ_STOP;
	slio_irq_set_mask(rx, (rx->io_irq_mask & ~SLIO_IRQ_LEVEL) | (level & ~rx->io_irq_blocked));
	spin_unlock_irqrestore(&rx->io_irq_lock, flags);
}

static void slio_retained_kick(struct pl_io_rx *rx, bool collected)
{
	struct slio_retained_state *m = rx->io_retained_state;
	bool needed = slio_retained_collection_active(rx);

	if (!m || rx->detached)
		return;
	if (rx->io_irq_enabled) {
		bool results = slio_retained_irq_results(rx, needed);

		WRITE_ONCE(m->collector_armed, needed);
		slio_retained_irq_rearm(rx, results, collected);
		if (results && m->app.active && !slio_retained_quarantined(rx))
			queue_delayed_work(
			        system_highpri_wq, &rx->io_collect_watchdog,
			        msecs_to_jiffies(SLIO_RETAINED_WATCHDOG_MS));
		else
			cancel_delayed_work(&rx->io_collect_watchdog);
		return;
	}
	if (!needed || m->collector_armed)
		return;
	WRITE_ONCE(m->collector_armed, true);
	hrtimer_start(
	        &rx->io_collect_timer, ns_to_ktime((u64)m->collect_interval_us * NSEC_PER_USEC),
	        HRTIMER_MODE_REL);
}
/* End of every RETAINED mutex section: re-arm if needed and wake poll waiters. */
static void slio_retained_service(struct pl_io_rx *rx)
{
	if (!rx->io_retained_state)
		return;
	slio_retained_kick(rx, false);
	slio_retained_wake(rx);
}

/* One pass, device mutex held. Order: a published STOP (reads only), the PL
 * quarantine, then PL RESULTs in the ledger collection order, then the driver bound, then
 * UNKNOWN arbitration. While parked only reads and the ledger are used. */
static void slio_retained_collect(struct pl_io_rx *rx)
{
	slio_transport_collect(rx);
}
static void slio_retained_collect_work(struct work_struct *work)
{
	struct pl_io_rx *rx = container_of(work, struct pl_io_rx, io_collect_work);
	struct slio_retained_state *m = rx->io_retained_state;
	u32 before = 0;
	unsigned int active;
	bool pass;
	mutex_lock(&rx->mutex);
	if (rx->detached)
		goto unlock;
	pass = slio_retained_collection_active(rx);
	if (rx->io_irq_enabled && slio_retained_irq_results(rx, pass))
		pass = true;
	active = m->app.active;
	if (pass) {
		if (!rx->io_irq_enabled)
			before = slio_retained_poll_mask(
			        m, rx->info.owner == PL_IO_QUARANTINED, rx->detached,
			        rx->io_retained_frame_live);
		slio_retained_collect(rx);
	}
	WRITE_ONCE(m->collector_armed, false);
	slio_retained_kick(rx, true);
	if (rx->io_irq_enabled || !m->collector_armed || active != m->app.active ||
	    (pass && before != slio_retained_poll_mask(
	                               m, rx->info.owner == PL_IO_QUARANTINED, rx->detached,
	                               rx->io_retained_frame_live)))
		slio_retained_wake(rx);
unlock:
	mutex_unlock(&rx->mutex);
}
static enum hrtimer_restart slio_retained_collect_timer(struct hrtimer *timer)
{
	struct pl_io_rx *rx = container_of(timer, struct pl_io_rx, io_collect_timer);
	queue_work(system_highpri_wq, &rx->io_collect_work);
	return HRTIMER_NORESTART;
}

static void slio_retained_watchdog(struct work_struct *work)
{
	struct pl_io_rx *rx =
	        container_of(to_delayed_work(work), struct pl_io_rx, io_collect_watchdog);

	queue_work(system_highpri_wq, &rx->io_collect_work);
}

/* Serve a settled identity from its kernel copy: no MMIO. Bookkeeping as the
 * PL path (shown before the copy, as in lifecycle). */
static int
slio_retained_serve(struct pl_io_rx *rx, struct slio_xfer *x, struct slio_retained_result_entry *e)
{
	struct slio_result copy = e->terminal;
	slio_retained_shown(rx, e - rx->io_retained_state->ledger.results, &copy);
	x->returned_bytes = sizeof(copy);
	if (x->buffer_bytes < sizeof(copy))
		return -EMSGSIZE;
	return copy_to_user(u64_to_user_ptr(x->user_address), &copy, sizeof(copy)) ? -EFAULT : 0;
}

/* FETCH runs one collector pass, then serves only immutable kernel copies.
 * Application lookup and consumption never query or retire a hardware slot. */
static int slio_retained_fetch(struct pl_io_rx *rx, struct slio_xfer *x)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_retained_result_entry *e = NULL;
	struct slio_retained_app_bundle *b;
	struct slio_control c;
	void __user *user = u64_to_user_ptr(x->user_address);
	const void *object;
	u64 target;
	u32 op, bytes;
	unsigned int i = 0, j;
	int ret;
	if (x->buffer_bytes < sizeof(c) || copy_from_user(&c, user, sizeof(c)))
		return -EFAULT;
	if (le32_to_cpu(c.opcode) == SLIO_FETCH_STOP) {
		ret = slio_retained_stop_fetch_valid(&m->stop, &c);
		if (ret == -EAGAIN && m->stop.pending &&
		    readl(rx->io + SLIO_REG_STOP_ACK) == m->stop_token)
			ret = slio_retained_stop_read(rx)
			              ?: slio_retained_stop_fetch_valid(&m->stop, &c);
		if (ret)
			return ret;
		object = &m->stop.result;
		bytes = sizeof(m->stop.result);
		goto copy;
	}
	ret = slio_retained_control_valid(rx, &c, true);
	if (ret)
		return ret;
	op = le32_to_cpu(c.opcode);
	target = le64_to_cpu(c.target.id);
	if (op == SLIO_QUERY_COMMAND) {
		if (!rx->io_retained_command_pending ||
		    c.argument != rx->io_retained_command_identity.command_id)
			return -ESTALE;
		op = SLIO_FETCH_RESULT;
		target = rx->io_retained_command_id;
	}
	slio_retained_collect(rx);
	if (op == SLIO_FETCH_RESULT) {
		b = slio_retained_app_result(&m->app, target, &i);
		/* The executing ledger has no application lifetime. Only its
		 * ordinary command and first-fault records use the legacy path. */
		for (j = 0; j < SLIO_RETAINED_EVENT_SLOT; j++) {
			struct slio_retained_result_entry *candidate = &m->ledger.results[j];
			if (candidate->state == SLIO_RETAINED_HELD &&
			    (!target || candidate->id == target) && (!e || candidate->id < e->id))
				e = candidate;
		}
		if (e && (!b || e->id < b->ids[i]))
			return slio_retained_serve(rx, x, e);
		if (!b)
			return -ENODATA;
		if (!(b->published & (1U << i)))
			return b->received ? -ENODATA : -EAGAIN;
		if (b->acked & (1U << i))
			return -ENODATA;
		b->seen |= 1U << i;
		object = &b->results[i];
		bytes = sizeof(b->results[i]);
	} else {
		b = slio_retained_app_frame(&m->app, &c.target, &i);
		if (!b)
			return -ESTALE;
		if (!(b->frame_valid & (1U << i)))
			return m->cause == SLIO_REASON_IO_FAULT ? -EIO
			       : b->received                    ? -ESTALE
			                                        : -EAGAIN;
		if (!(b->seen & (2U << i)) || (b->frame_released & (1U << i)))
			return -ESTALE;
		object = b->payload[i];
		bytes = b->frame_bytes[i];
	}
copy:
	x->returned_bytes = bytes;
	if (x->buffer_bytes < bytes)
		return -EMSGSIZE;
	/* Device mutex pins the immutable kernel copy through usercopy, including
	 * EFAULT. No application result or frame is freed by this read. */
	return copy_to_user(user, object, bytes) ? -EFAULT : 0;
}

static int slio_retained_app_control(struct pl_io_rx *rx, const struct slio_control *c)
{
	struct slio_retained_app_pool *p = &rx->io_retained_state->app;
	struct slio_retained_app_bundle *b;
	bool frame = le32_to_cpu(c->opcode) == SLIO_RELEASE_OBJECT;
	u64 id = le64_to_cpu(c->target.id), command = le64_to_cpu(c->h.command_id);
	unsigned int i = 0;
	int ret;
	b = frame ? slio_retained_app_frame(p, &c->target, &i)
	          : slio_retained_app_result(p, id, &i);
	if (!b)
		return frame ? ((id >> 63) && (id & ~(1ULL << 63)) &&
		                                (id & ~(1ULL << 63)) < rx->io_retained_frame_next
		                        ? 0
					: -ESTALE)
			     : (id >= 2 && id < rx->io_retained_next ? 0 : -ESTALE);
	if ((frame ? b->frame_released : b->acked) & (1U << i))
		return 0;
	if (frame) {
		if (!(b->frame_valid & (1U << i)) || !(b->seen & (2U << i)))
			return -ESTALE;
		ret = slio_retained_release_begin(&b->release_pending[i], c, &rx->io_command);
		if (ret)
			return ret;
	} else {
		if (!(b->published & (1U << i)) || !(b->seen & (1U << i)))
			return -EAGAIN;
		if (command <= rx->io_command)
			return -ESTALE;
		rx->io_command = command;
	}
	return slio_retained_app_dispose(b, i, frame);
}

static int slio_retained_dispose(struct pl_io_rx *rx, const struct slio_control *c)
{
	struct slio_retained_ledger *l = &rx->io_retained_state->ledger;
	struct slio_retained_result_entry *e;
	u32 op = le32_to_cpu(c->opcode), bytes = 0, i;
	u64 id = le64_to_cpu(c->target.id);
	int ret = slio_retained_control_valid(rx, c, false);
	if (ret)
		return ret; /* includes ACK_RESULT with a STOP target: -EINVAL */
	if (op == SLIO_RELEASE_OBJECT || (id != 1 && id != rx->io_retained_command_id))
		return slio_retained_app_control(rx, c);
	e = op == SLIO_ACK_RESULT ? slio_retained_result_find(l, id) : NULL;
	if (e && e->state != SLIO_RETAINED_RESERVED &&
	    le32_to_cpu(e->terminal.producer) == SLIO_PRODUCER_DRIVER) {
		bool fetched =
		        id == rx->io_retained_command_id ? rx->io_retained_command_fetched : false;
		/* A driver UNKNOWN is acknowledged in the ledger only: the PL never
		 * published it and quarantine retains the PL resources. */
		if (e->state == SLIO_RETAINED_ACKED)
			return 0;
		for (i = 0; i < 3; i++)
			if (id == rx->io_retained_ids[i])
				fetched = rx->io_retained_fetched & (1U << i);
		if (!fetched)
			return -EAGAIN;
		if (le64_to_cpu(c->h.command_id) <= rx->io_command)
			return -ESTALE;
		rx->io_command = le64_to_cpu(c->h.command_id);
		slio_retained_result_ack(l, id);
		if (id == rx->io_retained_command_id)
			rx->io_retained_command_pending = false;
		for (i = 0; i < 3; i++)
			if (id == rx->io_retained_ids[i])
				rx->io_retained_acked |= 1U << i;
		return 0;
	}
	if (op == SLIO_ACK_RESULT && id == 1) {
		if (rx->io_retained_fault_acked)
			return 0;
		if (!rx->io_retained_fault_fetched)
			return -EAGAIN;
		if (le64_to_cpu(c->h.command_id) <= rx->io_command)
			return -ESTALE;
		rx->io_command = le64_to_cpu(c->h.command_id);
		ret = 0;
		if (!ret && !bytes) {
			rx->io_retained_fault_acked = true;
			slio_retained_result_ack(l, 1);
		}
		return ret ?: (bytes ? slio_unknown(rx, -EPROTO) : 0);
	}
	if (op == SLIO_ACK_RESULT && id == rx->io_retained_command_id) {
		if (!rx->io_retained_command_pending)
			return 0;
		if (!rx->io_retained_command_fetched)
			return -EAGAIN;
		if (le64_to_cpu(c->h.command_id) <= rx->io_command)
			return -ESTALE;
		rx->io_command = le64_to_cpu(c->h.command_id);
		ret = 0;
		if (!ret && !bytes) {
			rx->io_retained_command_pending = false;
			if (e)
				slio_retained_result_ack(l, id);
			if (rx->io_event_pending && !rx->io_retained_state->app.active)
				slio_retained_drain_complete(rx);
		}
		return ret ?: (bytes ? slio_unknown(rx, -EPROTO) : 0);
	}
	return slio_retained_app_control(rx, c);
}

/* CONTROL 7 (ABI minor 1) through the independent STOP path: validated byte
 * for byte against the retained STOP identity, then 0b8 = token. Idempotent
 * receipt; no ordinary credit, resume, quarantine clear or restart. */
static int
slio_retained_stop_consume_exec(struct pl_io_rx *rx, const struct slio_control *c, u16 minor)
{
	struct slio_retained_state *m = rx->io_retained_state;
	bool consumed = m->stop.consumed;
	int ret;
	if (minor != SLIO_ABI_MINOR_RETAINED)
		return -EPROTONOSUPPORT;
	ret = slio_retained_stop_consume(&m->stop, c);
	if (ret || consumed)
		return ret;
	/* Never write 0b8 unless the PL holds exactly this result (else SLVERR). */
	if (readl(rx->io + SLIO_REG_STOP_ACK) != m->stop_token ||
	    !(readl(rx->io + SLIO_REG_STATUS) & 16)) {
		m->stop.consumed = false;
		return slio_retained_fail(rx, -EPROTO, SLIO_REASON_UNKNOWN_OWNERSHIP);
	}
	writel(m->stop_token, rx->io + SLIO_REG_STOP_CONSUME);
	return readl(rx->io + SLIO_REG_STATUS) & 16
	               ? slio_retained_fail(rx, -EIO, SLIO_REASON_IO_FAULT)
		       : 0;
}

/* Contribute the IO participant for the outstanding STOP token (0x210). */

/* SLE_IO_STOP: stage, start, contribute, bounded wait, read. The driver is
 * the sole owner of the 32-bit transport token; command_id is the public
 * idempotence key. A replay of the same bytes returns the retained result
 * and never touches 0b0 again; EFAULT never justifies a new identity. */
static int slio_retained_stop(struct pl_io_rx *rx, struct slio_xfer *x)
{
	struct slio_retained_state *m = rx->io_retained_state;
	void __user *user = u64_to_user_ptr(x->user_address);
	struct slio_stop request;
	u32 status, token;
	int ret;
	if (x->buffer_bytes != sizeof(request))
		return -EINVAL;
	if (copy_from_user(&request, user, sizeof(request)))
		return -EFAULT;
	if (!m->stop.request.h.command_id || memcmp(&m->stop.request, &request, sizeof(request))) {
		ret = slio_retained_stop_request_valid(
		        &request, rx->io_session, rx->io_epoch, rx->io_profile_gen);
		if (!ret && !rx->io_bound)
			ret = -ESTALE;
		if (ret)
			return ret;
		/* 3000/0b0 are SLVERR unless bound and the mailbox is idle. */
		status = readl(rx->io + SLIO_REG_STATUS);
		if (!(status & 1) || (status & 16))
			return -EBUSY;
		token = max(readl(rx->io + SLIO_REG_STOP_ACK), m->stop_token);
		if (token == U32_MAX)
			return -EOVERFLOW;
		if (request.cause && (le32_to_cpu(request.cause) < SLIO_REASON_CLOCK_FAULT ||
		                      le32_to_cpu(request.cause) > SLIO_REASON_UNKNOWN_OWNERSHIP))
			return -EINVAL;
		ret = slio_retained_stop_begin(&m->stop, &request);
		if (ret != 1)
			return ret ?: -EPROTO;
		m->stop_token = ++token;
		memset(rx->io_sec_slots, 0, sizeof(rx->io_sec_slots));
		rx->io_sec_job.tag = 0;
		if (le32_to_cpu(request.mode) == SLIO_CLEAR_SESSION) {
			/* Evidence for CLEAR bit 6 / cleanup: drop driver config tables. */
			memset(rx->io_links, 0, sizeof(rx->io_links));
			rx->io_resident_session = false;
			rx->io_active_link = 0;
		}
		ret = slio_transport_stop(rx, &request, token);
		if (ret)
			return ret;
	}
	if (m->stop.pending) {
		slio_irq_arm_stop(rx);
		ret = slio_wait_mmio(
		        rx, io_stop_wait, SLIO_REG_STOP_ACK, token, token == m->stop_token,
		        SLIO_WAIT_US);
		if (ret) {
			/* Driver bound expired: commit fault 24, which publishes at once. */
			if ((readl(rx->io + SLIO_REG_STATUS) & 16) &&
			    readl(rx->io + SLIO_REG_STOP_ACK) != m->stop_token) {
				slio_irq_arm_stop(rx);
				writel(SLIO_REASON_UNKNOWN_OWNERSHIP,
				       rx->io + SLIO_K_STOP_SW_FAULT);
				ret = slio_wait_mmio(
				        rx, io_stop_wait, SLIO_REG_STOP_ACK, token,
				        token == m->stop_token, 10000);
			}
			slio_retained_fail(rx, -ETIMEDOUT, SLIO_REASON_UNKNOWN_OWNERSHIP);
		}
		if (ret)
			return -ETIMEDOUT;
		ret = slio_retained_stop_read(rx);
		if (ret)
			return ret;
	}
	if (!m->stop.held)
		return -EAGAIN;
	x->returned_bytes = sizeof(m->stop.result);
	return copy_to_user(user, &m->stop.result, sizeof(m->stop.result)) ? -EFAULT : 0;
}

static u32 slio_phy_profile(const struct pl_io_rx *rx)
{
	u32 rate_bits = rx->phy_link & PL_IO_PHY_FT2_RATE_MASK;
	u32 rate = rate_bits == PL_IO_PHY_FT2_RATE_1M   ? 1
	           : rate_bits == PL_IO_PHY_FT2_RATE_4M ? 4
	                                                : 2;
	if (!rx->phy_started || !(rx->phy_link & PL_IO_PHY_ACTIVE))
		return SLIO_EXPERIMENTAL_PHY_1M;
	switch (rx->phy_link & PL_IO_PHY_RX_MODE_MASK) {
	case PL_IO_PHY_ACCESS_16M:
		return SLIO_PHY_FT1_1M_16M;
	case PL_IO_PHY_FT2_CONNECT:
		return (SLIO_PHY_FT2_2M & ~0xffU) | rate;
	case PL_IO_PHY_FT2_PILOT4:
		return (SLIO_PHY_FT2_2M_PILOT4 & ~0xffU) | rate;
	}
	return (rx->phy_link & PL_IO_PHY_RX_MODE_MASK) == PL_IO_PHY_RX_2M
	               ? SLIO_EXPERIMENTAL_PHY_2M
		       : SLIO_EXPERIMENTAL_PHY_4M;
}

/* A context can survive a timed PHY transition. Its storage ceiling is
 * independent of the active PHY; FRAME admission below enforces both. */
static bool slio_extended_tx(const struct pl_io_rx *rx)
{
	return rx->io_tx_lmac && rx->io_ccm &&
	       (readl(rx->io + SLIO_REG_IMPLEMENTED) & BIT(SLIO_CAP_EXTENDED_LENGTH));
}

static bool slio_phy_profile_supported(
        const struct pl_io_rx *rx, u32 profile, u32 capabilities, bool secure, bool access16)
{
	u32 required = PL_IO_PHY_RX_CAPABLE;

	if (profile == SLIO_EXPERIMENTAL_PHY_1M) {
		if (!access16)
			return true;
		if (secure)
			return false;
		required |= PL_IO_PHY_ACCESS_16M_CAPABLE;
		return (capabilities & required) == required;
	}
	if (!rx->io_rx_lmac || !rx->io_tx_lmac)
		return false;
	switch (profile) {
	case SLIO_EXPERIMENTAL_PHY_2M:
	case SLIO_EXPERIMENTAL_PHY_4M:
		required |= PL_IO_PHY_ACTIVE_CAPABLE;
		break;
	case 0x101:
	case 0x102:
	case 0x104:
	case 0x201:
	case 0x202:
	case 0x204:
		if (!rx->ft2_link)
			return false;
		required |= PL_IO_PHY_ACTIVE_CAPABLE | PL_IO_PHY_FT2_ACTIVE_CAPABLE;
		if ((profile & 0xff) != 2)
			required |= PL_IO_PHY_FT2_MULTIRATE_CAPABLE;
		if ((profile >> 8) == 2)
			required |= PL_IO_PHY_FT2_EXTENDED_CAPABLE;
		break;
	default:
		return false;
	}
	return (capabilities & required) == required;
}

/* Versioned transport registers. All times are absolute SLIO_TIME samples. */
enum {
	SLIO_K_PHY_INSTANT_ABI = 0x2c0,
	SLIO_K_PHY_INSTANT_STATE = 0x2c4,
	SLIO_K_PHY_INSTANT_CMD = 0x2c8,
	SLIO_K_PHY_INSTANT_CFG = 0x2cc,
	SLIO_K_PHY_INSTANT_GEN = 0x2d0,
	SLIO_K_PHY_INSTANT_ID = 0x2d4,
	SLIO_K_PHY_INSTANT_APPLY = 0x2dc,
	SLIO_K_PHY_INSTANT_START = 0x2e4,
	SLIO_K_PHY_INSTANT_ACK_GEN = 0x2ec,
	SLIO_K_PHY_INSTANT_ACK_ID = 0x2f0,
	SLIO_K_PHY_INSTANT_ACK_APPLY = 0x2f8,
	SLIO_K_PHY_INSTANT_ACK_START = 0x300,
	SLIO_K_PHY_INSTANT_ACTIVE = 0x308,
};
#define SLIO_PHY_INSTANT_SETTLE_SAMPLES 256U
#define SLIO_PHY_INSTANT_ARM_CMD 1U
#define SLIO_PHY_INSTANT_CANCEL_CMD 2U

static u64 slio_phy_instant_read64(struct pl_io_rx *rx, u32 reg)
{
	u32 low = readl(rx->io + reg);

	return low | (u64)readl(rx->io + reg + 4) << 32;
}

static u32 slio_phy_instant_link(u32 profile)
{
	u32 mode;

	switch (profile) {
	case SLIO_PHY_FT1_1M_16M:
		return PL_IO_PHY_FT1_1M_16M | PL_IO_PHY_LINK_CONNECT;
	case (SLIO_PHY_FT2_2M & ~0xffU) | 4:
		mode = PL_IO_PHY_FT2_CONNECT;
		break;
	case (SLIO_PHY_FT2_2M_PILOT4 & ~0xffU) | 4:
		mode = PL_IO_PHY_FT2_PILOT4;
		break;
	default:
		return 0;
	}
	return mode | PL_IO_PHY_FT2_RATE_4M | PL_IO_PHY_ACTIVE | PL_IO_PHY_LINK_CONNECT;
}

static bool
slio_phy_instant_applied(const struct slio_phy_instant *q, u32 active, u64 apply, u64 start)
{
	return active == q->target_profile && apply == q->apply_sample &&
	       start == q->event_start_sample;
}

static int slio_phy_instant_receipt(struct pl_io_rx *rx, struct slio_phy_instant *q)
{
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	u32 state = readl(rx->io + SLIO_K_PHY_INSTANT_STATE);
	u32 generation = readl(rx->io + SLIO_K_PHY_INSTANT_ACK_GEN);
	u64 id = slio_phy_instant_read64(rx, SLIO_K_PHY_INSTANT_ACK_ID);
	u64 apply = slio_phy_instant_read64(rx, SLIO_K_PHY_INSTANT_ACK_APPLY);
	u64 start = slio_phy_instant_read64(rx, SLIO_K_PHY_INSTANT_ACK_START);
	u32 active = readl(rx->io + SLIO_K_PHY_INSTANT_ACTIVE);

	if (state != readl(rx->io + SLIO_K_PHY_INSTANT_STATE))
		return -EAGAIN;
	if (generation != q->generation || id != q->id)
		return -ESTALE;
	if (state < SLIO_PHY_INSTANT_PENDING || state > SLIO_PHY_INSTANT_CANCELED)
		return -EPROTO;
	if (state == SLIO_PHY_INSTANT_APPLIED) {
		if (!slio_phy_instant_applied(q, active, apply, start) ||
		    readl(rx->io + SLIO_REG_PROFILE) != active)
			return -EPROTO;
		if (rx->io_phy_instant.state != SLIO_PHY_INSTANT_APPLIED) {
			rx->phy_link = slio_phy_instant_link(active);
			rx->phy_cache_valid = false;
			link->context.phy_profile = cpu_to_le32(active);
		}
	} else if (state == SLIO_PHY_INSTANT_REJECTED || state == SLIO_PHY_INSTANT_CANCELED) {
		if (apply || active != slio_phy_profile(rx) ||
		    readl(rx->io + SLIO_REG_PROFILE) != active)
			return -EPROTO;
		rx->io_phy_first_event = false;
	}
	rx->io_phy_instant.state = state;
	q->state = state;
	q->active_profile = active;
	q->actual_apply_sample = apply;
	q->actual_event_start_sample = start;
	return 0;
}

static void slio_phy_instant_cancel(struct pl_io_rx *rx)
{
	const struct slio_phy_instant *q = &rx->io_phy_instant;

	if (!q->id || readl(rx->io + SLIO_K_PHY_INSTANT_STATE) != SLIO_PHY_INSTANT_PENDING)
		return;
	writel(q->generation, rx->io + SLIO_K_PHY_INSTANT_GEN);
	slio_write64(rx, SLIO_K_PHY_INSTANT_ID, q->id);
	slio_irq_issue(
	        rx, SLIO_IRQ_PHY_INSTANT, SLIO_K_PHY_INSTANT_CMD, SLIO_PHY_INSTANT_CANCEL_CMD);
}

static bool slio_phy_instant_rearmable(const struct slio_phy_instant *q, bool first_event)
{
	return !q->id || q->state == SLIO_PHY_INSTANT_REJECTED ||
	       q->state == SLIO_PHY_INSTANT_CANCELED ||
	       (q->state == SLIO_PHY_INSTANT_APPLIED && !first_event);
}

static int slio_phy_instant_arm(struct pl_io_rx *rx, struct slio_phy_instant *q)
{
	const struct slio_link *link = &rx->io_links[rx->io_active_link];
	u32 old = slio_phy_profile(rx), mode = slio_phy_instant_link(q->target_profile), ack;
	struct slio_time time;
	unsigned int i;
	int ret;

	if (!rx->phy_started || rx->io_event_pending || slio_schedule_inflight(rx) ||
	    rx->io_retained_command_pending || rx->io_retained_frame_live ||
	    slio_retained_stop_admit(&rx->io_retained_state->stop, SLIO_EVENT) ||
	    !slio_phy_instant_rearmable(&rx->io_phy_instant, rx->io_phy_first_event))
		return -EBUSY;
	for (i = 0; i < ARRAY_SIZE(rx->io_links); i++)
		if (i != rx->io_active_link && rx->io_links[i].slots[0].sealed)
			return -EBUSY;
	if (!mode || !slio_phy_instant_link(old) ||
	    ((old == SLIO_PHY_FT1_1M_16M) == (q->target_profile == SLIO_PHY_FT1_1M_16M)) ||
	    (rx->phy_link & (PL_IO_PHY_LINK_CRC32 | PL_IO_PHY_FT2_RX_NO_PILOT)) ||
	    le32_to_cpu(link->context.phy_profile) != old)
		return -EOPNOTSUPP;
	if (q->generation <= rx->io_phy_instant.generation || !rx->io_event_schedule ||
	    !q->schedule_gen || q->schedule_gen - 1 != rx->io_event_schedule)
		return -ESTALE;
	if (q->event_start_sample <= q->apply_sample ||
	    q->event_start_sample - q->apply_sample < SLIO_PHY_INSTANT_SETTLE_SAMPLES)
		return -EINVAL;
	ret = slio_transport_time(rx, &time, NULL);
	if (ret)
		return ret;
	if (q->apply_sample <= le64_to_cpu(time.now_sample) ||
	    q->apply_sample - le64_to_cpu(time.now_sample) <= SLIO_PHY_INSTANT_DRAIN_SAMPLES)
		return -ETIME;

	/* Keep the identity even if receipt copy-out or readback fails. STOP can still cut it. */
	rx->io_phy_instant = *q;
	rx->io_phy_first_event = true;
	writel(q->target_profile | (u32)rx->io_active_link << 16, rx->io + SLIO_K_PHY_INSTANT_CFG);
	writel(q->generation, rx->io + SLIO_K_PHY_INSTANT_GEN);
	slio_write64(rx, SLIO_K_PHY_INSTANT_ID, q->id);
	slio_write64(rx, SLIO_K_PHY_INSTANT_APPLY, q->apply_sample);
	slio_write64(rx, SLIO_K_PHY_INSTANT_START, q->event_start_sample);
	slio_irq_issue(rx, SLIO_IRQ_PHY_INSTANT, SLIO_K_PHY_INSTANT_CMD, SLIO_PHY_INSTANT_ARM_CMD);
	ret = slio_wait_mmio(
	        rx, io_instant_wait, SLIO_K_PHY_INSTANT_ACK_GEN, ack, ack == q->generation, 2000);
	return ret ?: slio_phy_instant_receipt(rx, q);
}

static int slio_phy_instant_ioctl(struct pl_io_rx *rx, void __user *user)
{
	const struct slio_link *link = &rx->io_links[rx->io_active_link];
	const struct slio_context *ctx = &link->context;
	const u32 required = BIT(SLIO_CAP_PHY_INSTANT) | BIT(SLIO_CAP_CCM_AC2);
	struct slio_phy_instant q;
	int ret = 0;

	if (rx->detached || rx->info.owner == PL_IO_QUARANTINED)
		return -ESHUTDOWN;
	if (!rx->io_transport || !rx->io_retained_transport ||
	    (readl(rx->io + SLIO_REG_IMPLEMENTED) & required) != required ||
	    readl(rx->io + SLIO_K_PHY_INSTANT_ABI) != SLIO_PHY_INSTANT_ABI)
		return -EOPNOTSUPP;
	if (copy_from_user(&q, user, sizeof(q)))
		return -EFAULT;
	if (q.size != sizeof(q) || q.operation > SLIO_PHY_INSTANT_CANCEL ||
	    memchr_inv(&q.state, 0, sizeof(q) - offsetof(struct slio_phy_instant, state)))
		return -EINVAL;
	if (q.operation == SLIO_PHY_INSTANT_PROBE) {
		if (memchr_inv(
		            &q.generation, 0,
		            offsetof(struct slio_phy_instant, state) -
		                    offsetof(struct slio_phy_instant, generation)))
			return -EINVAL;
	} else {
		if (slio_retained_recovering(rx))
			return -EPERM;
		if (!rx->io_bound || rx->io_mode != SLIO_IO_MODE_RETAINED || !rx->io_tx_lmac ||
		    !rx->io_ccm || !link->slots[0].sealed || q.session != rx->io_session ||
		    q.epoch != rx->io_epoch || q.connection != le64_to_cpu(ctx->connection_id) ||
		    q.context != le64_to_cpu(ctx->h.object_id) ||
		    q.context_gen != le32_to_cpu(ctx->h.object_gen) || !q.security ||
		    q.security != le64_to_cpu(ctx->security_ref.id) ||
		    q.security_gen != le32_to_cpu(ctx->security_ref.generation) ||
		    ctx->rx_crc != SLIO_CRC24 || ctx->tx_crc != SLIO_CRC24 || !q.id ||
		    !q.generation)
			return -ESTALE;
		if (q.operation == SLIO_PHY_INSTANT_ARM) {
			ret = slio_phy_instant_arm(rx, &q);
		} else {
			const struct slio_phy_instant *active = &rx->io_phy_instant;

			if (q.generation != active->generation || q.id != active->id ||
			    q.target_profile != active->target_profile ||
			    q.schedule_gen != active->schedule_gen ||
			    q.apply_sample != active->apply_sample ||
			    q.event_start_sample != active->event_start_sample)
				return -ESTALE;
			if (q.operation == SLIO_PHY_INSTANT_CANCEL) {
				u32 state;

				slio_phy_instant_cancel(rx);
				ret = slio_wait_mmio(
				        rx, io_instant_wait, SLIO_K_PHY_INSTANT_STATE, state,
				        state != SLIO_PHY_INSTANT_PENDING, 2000);
			}
			if (!ret)
				ret = slio_phy_instant_receipt(rx, &q);
		}
	}
	if (ret)
		return ret;
	q.abi_version = SLIO_PHY_INSTANT_ABI;
	return copy_to_user(user, &q, sizeof(q)) ? -EFAULT : 0;
}

static int slio_phy_instant_event_valid(
        const struct slio_phy_instant *q, bool first_event, const struct slio_event *e)
{
	u64 origin = le64_to_cpu(e->slot_origin_sample);
	u64 submit = le64_to_cpu(e->submit_by_sample);
	u64 generation = le64_to_cpu(e->schedule_gen);

	switch (q->state) {
	case SLIO_PHY_INSTANT_PENDING:
		if (generation != q->schedule_gen - 1)
			return -ESTALE;
		return le64_to_cpu(e->event_end_sample) >=
		                       q->apply_sample - SLIO_PHY_INSTANT_DRAIN_SAMPLES
		               ? -ETIME
			       : 0;
	case SLIO_PHY_INSTANT_APPLIED:
		if (first_event && (origin != q->event_start_sample ||
		                    generation != q->schedule_gen || submit <= q->apply_sample ||
		                    submit >= origin || le64_to_cpu(e->tx_target_sample) < origin ||
		                    le64_to_cpu(e->rx_open_sample) < origin))
			return -ESTALE;
		return 0;
	case SLIO_PHY_INSTANT_CANCELED:
	case SLIO_PHY_INSTANT_REJECTED:
		return 0;
	default:
		return -ESTALE;
	}
}

static bool slio_ft2_active(const struct pl_io_rx *rx)
{
	return rx->phy_started && (rx->phy_link & PL_IO_PHY_ACTIVE) &&
	       (rx->phy_link & PL_IO_PHY_RX_MODE_MASK) >= PL_IO_PHY_FT2_CONNECT;
}

static int slio_bind(struct pl_io_rx *rx, const struct slio_control *c)
{
	u64 epoch;
	int ret;
	u32 phy = slio_phy_profile(rx);
	if (rx->io_bound ||
	    (rx->phy_started && !(rx->phy_link & PL_IO_PHY_ACTIVE) &&
	     (rx->phy_link & PL_IO_PHY_RX_MODE_MASK) && rx->phy_link != PL_IO_PHY_ACCESS_16M))
		return -EBUSY;
	if (readl(rx->io + SLIO_K_CANDIDATES) != 2 || readl(rx->io + SLIO_K_MAX_BYTES) != 2208)
		return -EOPNOTSUPP;
	if (le32_to_cpu(c->op_flags) != SLIO_MODE_ACTIVE || le64_to_cpu(c->argument) != phy ||
	    (phy != SLIO_EXPERIMENTAL_PHY_1M && !rx->io_tx_lmac))
		return -EOPNOTSUPP;
	if (c->h.object_id || c->h.object_gen || c->h.profile_gen ||
	    memchr_inv(&c->target, 0, sizeof(c->target)))
		return -EINVAL;
	if (rx->io_profile_gen == U32_MAX)
		return -EOVERFLOW;
	ret = slio_transport_bind(rx, c, &epoch);
	if (ret)
		return ret;
	/* BOUND remains closed until the STOP result is consumed. */
	if (rx->io_mode == SLIO_IO_MODE_RETAINED &&
	    (slio_retained_stop_bind_ok(&rx->io_retained_state->stop) ||
	     (readl(rx->io + SLIO_REG_STATUS) & 16)))
		return -EBUSY;
	if (rx->io_mode == SLIO_IO_MODE_RETAINED) {
		rx->io_retained_next = 2;
		rx->io_retained_frame_next = 1;
		rx->io_retained_command_id = 0;
		rx->io_retained_command_pending = false;
		rx->io_retained_fault_fetched = rx->io_retained_fault_acked = false;
		rx->io_retained_fetched = rx->io_retained_acked = 0;
		rx->io_retained_frame_live = rx->io_retained_frame_seen = 0;
		memset(rx->io_retained_ids, 0, sizeof(rx->io_retained_ids));
	}
	/* The SEC slot latches its session scope before BOUND closes this window. */
	slio_write64(rx, SLIO_K_SESSION, rx->io_session);
	slio_write64(rx, SLIO_K_EPOCH, epoch);
	writel(rx->io_profile_gen + 1, rx->io + SLIO_K_PROFILE_GEN);
	writel(phy, rx->io + SLIO_REG_PHY_PROFILE);
	writel(1, rx->io + SLIO_K_BOUND);
	if (readl(rx->io + SLIO_K_BOUND) != 1 ||
	    (phy != SLIO_EXPERIMENTAL_PHY_1M && readl(rx->io + SLIO_REG_PROFILE) != phy))
		return slio_unknown(rx, -EIO);
	rx->io_profile_gen++;
	rx->io_epoch = epoch;
	rx->io_bound = true;
	rx->io_command = le64_to_cpu(c->h.command_id);
	if (rx->io_mode == SLIO_IO_MODE_RETAINED) {
		/* Fresh settler ledger; slot 0 is the PL fault record (ID 1). */
		struct slio_header session = {
		        .session_id = cpu_to_le64(rx->io_session),
		        .epoch = cpu_to_le64(epoch),
		        .profile_gen = cpu_to_le32(rx->io_profile_gen),
		        .domain_id = cpu_to_le32(SLIO_DOMAIN_PREPACK)};
		slio_retained_ledger_init(&rx->io_retained_state->ledger, &session);
		memzero_explicit(&rx->io_retained_state->app, sizeof(rx->io_retained_state->app));
		memset(rx->io_retained_state->release_pending, 0,
		       sizeof(rx->io_retained_state->release_pending));
		rx->io_retained_state->cause = 0;
	}
	return slio_dma_start(rx);
}
static int slio_slot_index(struct pl_io_rx *rx, u16 kind, u64 id)
{
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	int i;
	for (i = kind == SLIO_CONTEXT ? 0 : 1; i < (kind == SLIO_CONTEXT ? 1 : 3); i++)
		if (link->slots[i].id == id)
			return i;
	return -1;
}
/* Validate the one immutable kernel copy completely before any staging write.
 * Resource credit and generation lifecycle are also checked by the leaf. */
static int slio_validate(struct pl_io_rx *rx, const struct slio_header *h, u32 bytes)
{
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	u16 kind = le16_to_cpu(h->kind);
	if (le16_to_cpu(h->schema) != SLIO_SCHEMA)
		return -EPROTONOSUPPORT;
	if (le32_to_cpu(h->bytes) != bytes || h->flags || h->reserved0 || h->reserved1 ||
	    le32_to_cpu(h->domain_id) != SLIO_DOMAIN_PREPACK || !h->command_id)
		return -EINVAL;
	if (le64_to_cpu(h->session_id) != rx->io_session ||
	    le64_to_cpu(h->command_id) <= rx->io_command)
		return -ESTALE;
	if (kind != SLIO_CONTEXT && kind != SLIO_SECURITY && kind != SLIO_FRAME &&
	    kind != SLIO_CONTROL)
		return -EOPNOTSUPP;
	if (kind == SLIO_CONTROL && bytes == sizeof(struct slio_control) &&
	    le32_to_cpu(((const struct slio_control *)h)->opcode) == SLIO_BIND_PROFILE)
		return 0; /* Binding validates its identity against a fresh control snapshot. */
	if (!rx->io_bound || le64_to_cpu(h->epoch) != rx->io_epoch ||
	    le32_to_cpu(h->profile_gen) != rx->io_profile_gen)
		return -ESTALE;
	if (kind == SLIO_SECURITY)
		return -EOPNOTSUPP;
	if (kind == SLIO_CONTROL) {
		const struct slio_control *c = (const void *)h;
		if (bytes != sizeof(*c) || c->op_flags || c->argument || c->target.reserved)
			return -EINVAL;
		if (le32_to_cpu(c->opcode) == SLIO_END_SESSION)
			return h->object_id || h->object_gen ||
			                       memchr_inv(&c->target, 0, sizeof(c->target))
			               ? -EINVAL
				       : 0;
		if (le32_to_cpu(c->opcode) != SLIO_RELEASE_OBJECT)
			return -EOPNOTSUPP;
		if (h->object_id != c->target.id || h->object_gen != c->target.generation ||
		    (le16_to_cpu(c->target.kind) != SLIO_CONTEXT &&
		     le16_to_cpu(c->target.kind) != SLIO_FRAME))
			return -EINVAL;
	}
	if (!h->object_id || !h->object_gen)
		return -EINVAL;
	{
		u16 target = kind == SLIO_CONTROL
		                     ? le16_to_cpu(((const struct slio_control *)h)->target.kind)
		                     : kind;
		int at = slio_slot_index(rx, target, le64_to_cpu(h->object_id));
		if (at >= 0) {
			const struct slio_slot *slot = &link->slots[at];
			if (kind == SLIO_CONTROL) {
				if ((rx->io_resident_session && !slot->sealed) ||
				    le32_to_cpu(h->object_gen) != slot->gen)
					return -ESTALE;
			} else if (slot->sealed) {
				return -EEXIST;
			} else if (
			        slot->gen == U32_MAX ||
			        le32_to_cpu(h->object_gen) != slot->gen + 1) {
				return -ESTALE;
			}
		} else if (
		        kind == SLIO_CONTROL || le32_to_cpu(h->object_gen) != 1 ||
		        le64_to_cpu(h->object_id) <= rx->io_object_high[target == SLIO_FRAME]) {
			return -ESTALE;
		}
	}
	if (kind == SLIO_CONTEXT) {
		const struct slio_context *c = (const void *)h;
		u32 capabilities, profile, sample_scale, bound_phy;
		bool reconfig, access16, ft2, secure;
		const struct slio_context_resume *resume = (const void *)h;

		if (bytes != sizeof(*c) && bytes != sizeof(*resume))
			return -EINVAL;
		secure = c->security_ref.id != 0;
		if (bytes == sizeof(*resume)) {
			if (!(slio_sec_caps(rx) & SLIO_SEC_CAP_PLAIN_RESUME))
				return -EOPNOTSUPP;
			if (secure || !rx->io_tx_lmac || link->context.connection_id ||
			    le32_to_cpu(c->context_flags) != SLIO_NEW_CONNECTION ||
			    (le64_to_cpu(resume->rx_counter) | le64_to_cpu(resume->tx_counter)) >=
			            (1ULL << 39))
				return -EINVAL;
		}
		capabilities = pl_io_control_read(rx, HC_BUSY);
		profile = le32_to_cpu(c->phy_profile);
		bound_phy = slio_phy_profile(rx);
		/* Fixed-rate FT1 uses the START2 PHY and a fresh binding. */
		reconfig = (capabilities & PL_IO_PHY_RECONFIG_CAPABLE) &&
		           profile != SLIO_PHY_FT1_1M_16M && bound_phy != SLIO_PHY_FT1_1M_16M;
		access16 = profile == SLIO_EXPERIMENTAL_PHY_1M &&
		           le32_to_cpu(c->rx_lid) == 0xffffff &&
		           rx->phy_link == PL_IO_PHY_ACCESS_16M;
		if (reconfig) {
			if (!slio_phy_profile_supported(
			            rx, profile, capabilities, secure, access16))
				return -EOPNOTSUPP;
			ft2 = profile >= 0x100;
			sample_scale = (profile == SLIO_EXPERIMENTAL_PHY_1M && !access16) ? 1 : 4;
		} else {
			ft2 = slio_ft2_active(rx);
			sample_scale =
			        rx->phy_started && (rx->phy_link & PL_IO_PHY_RX_MODE_MASK) ? 4 : 1;
		}
		/* CCM capability also supports cleartext connections. The installed
		 * SECURITY incarnation below, not the image capability, forbids downgrade.
		 */
		if (secure &&
		    (!link->security_ref.id ||
		     memcmp(&c->security_ref, &link->security_ref, sizeof(c->security_ref)) ||
		     le64_to_cpu(c->connection_id) != link->security_connection))
			return -ESTALE;
		if (!secure && link->security_ref.id)
			return -ESTALE;
		if (!c->connection_id ||
		    le64_to_cpu(c->effective_event) > le64_to_cpu(c->last_event) ||
		    le32_to_cpu(c->rx_lid) == 0 || le32_to_cpu(c->rx_lid) > 0xffffff ||
		    le32_to_cpu(c->tx_lid) == 0 || le32_to_cpu(c->tx_lid) > 0xffffff ||
		    c->initial_sn > 1 || c->initial_nesn > 1 ||
		    le16_to_cpu(c->max_rx_wire) > 2047 || le16_to_cpu(c->max_tx_wire) > 2047 ||
		    le16_to_cpu(c->max_rx_plain) + (secure ? 4 : 0) !=
		            le16_to_cpu(c->max_rx_wire) ||
		    le16_to_cpu(c->max_tx_plain) + (secure ? 4 : 0) !=
		            le16_to_cpu(c->max_tx_wire) ||
		    (c->rx_crc == SLIO_CRC24 && le32_to_cpu(c->rx_crc_init) > 0xffffff) ||
		    (c->tx_crc == SLIO_CRC24 && le32_to_cpu(c->tx_crc_init) > 0xffffff))
			return -EINVAL;
		if (ft2 && (le32_to_cpu(c->ifs_samples) != 2000 ||
		            (c->slot_samples && le32_to_cpu(c->slot_samples) != 2000)))
			return -EINVAL;
		/* V2 stores one LID and CRC initializer per slot for both directions. */
		if (sample_scale > 1 &&
		    (c->tx_lid != c->rx_lid || c->tx_crc_init != c->rx_crc_init ||
		     c->rx_crc != SLIO_CRC24 || c->tx_crc != SLIO_CRC24 ||
		     (!reconfig && (le32_to_cpu(c->rx_lid) != rx->phy_lid ||
		                    le32_to_cpu(c->rx_crc_init) != rx->phy_crc_init))))
			return -EINVAL;
		if (rx->io_rx_lmac &&
		    (le16_to_cpu(c->max_rx_wire) > 255 ||
		     (rx->io_tx_lmac
		              ? le16_to_cpu(c->max_tx_wire) >
		                        (le16_to_cpu(c->role) == SLIO_ROLE_T && slio_extended_tx(rx)
		                                 ? SLIO_FT2_TX_MAX_WIRE
						 : 255)
			      : c->max_tx_wire != 0)))
			return -EOPNOTSUPP;
		if (memchr_inv(&c->radio_ref, 0, 2 * sizeof(struct slio_ref)) ||
		    le16_to_cpu(c->mode) != SLIO_MODE_ACTIVE ||
		    (le16_to_cpu(c->role) != SLIO_ROLE_G && le16_to_cpu(c->role) != SLIO_ROLE_T) ||
		    (!reconfig && profile != bound_phy) ||
		    (c->rx_crc != SLIO_CRC24 && c->rx_crc != SLIO_CRC32) ||
		    (c->tx_crc != SLIO_CRC24 && c->tx_crc != SLIO_CRC32) || c->timing_profile ||
		    c->max_rx_age_samples ||
		    (rx->io_mode < 2 && (c->ifs_samples || c->slot_samples)) ||
		    (rx->io_mode >= 2 &&
		     (le32_to_cpu(c->ifs_samples) > 4096 ||

		      (c->slot_samples &&
		       (le32_to_cpu(c->slot_samples) > 500 * sample_scale ||
		        le32_to_cpu(c->slot_samples) % (100 * sample_scale))))) ||
		    (le32_to_cpu(c->context_flags) != SLIO_NEW_CONNECTION &&
		     !(secure && le32_to_cpu(c->context_flags) == SLIO_PRESERVE_LINK_STATE &&
		       !link->slots[0].sealed && !link->context.security_ref.id &&
		       c->connection_id == link->context.connection_id &&
		       !memcmp(&c->mode, &link->context.mode,
		               offsetof(struct slio_context, initial_sn) -
		                       offsetof(struct slio_context, mode)) &&
		       c->ifs_samples == link->context.ifs_samples &&
		       c->slot_samples == link->context.slot_samples)))
			return -EOPNOTSUPP;
	}
	if (kind == SLIO_FRAME) {
		const struct slio_frame *f = (const void *)h;
		const struct slio_context *c = &link->context;
		u32 n, storage, packet;
		bool secure = c->security_ref.id != 0;
		if (rx->io_rx_lmac && !rx->io_tx_lmac)
			return -EOPNOTSUPP; /* RX-only owner cannot acquire TX candidates. */
		if (rx->io_mode == SLIO_IO_MODE_RETAINED && (le64_to_cpu(h->object_id) >> 63))
			return -EINVAL; /* Reserved driver RX-object namespace. */
		if (bytes < sizeof(*f))
			return -EINVAL;
		n = le32_to_cpu(f->data_bytes);
		storage = (n + 7) & ~7U;
		packet = le16_to_cpu(f->packet_class);
		/* FRAME packing maps A2 subtype zero (business DATA) to
		 * SLIO_LL_CONTROL. Subtype three must keep the short limit. */
		if (rx->io_tx_lmac && n > (secure ? 251U : 255U) &&
		    (!secure || packet != SLIO_LL_CONTROL || n > SLIO_FT2_TX_MAX_PLAIN ||
		     le16_to_cpu(c->role) != SLIO_ROLE_T ||
		     le32_to_cpu(c->phy_profile) != SLIO_PHY_FT2_4M ||
		     slio_phy_profile(rx) != SLIO_PHY_FT2_4M || !slio_extended_tx(rx)))
			return -EOPNOTSUPP;
		if (rx->io_tx_lmac &&
		    ((packet == SLIO_A1 &&
		      (secure || (rx->phy_link != PL_IO_PHY_ACCESS_16M && rx->phy_link != 0) ||
		       !(pl_io_control_read(rx, HC_BUSY) & PL_IO_PHY_RECONFIG_CAPABLE))) ||
		     (!rx->io_resident_session && le32_to_cpu(h->object_gen) != 1)))
			return -EOPNOTSUPP; /* Older bidirectional transports carry generation 1 implicitly. */
		if (n > 2047 || le32_to_cpu(f->data_offset) != sizeof(*f) ||
		    le32_to_cpu(f->wire_bytes) != n + (secure && n ? 4 : 0) ||
		    le32_to_cpu(f->storage_bytes) != storage || bytes != sizeof(*f) + storage ||
		    memchr_inv((const u8 *)f + sizeof(*f) + n, 0, storage - n) ||
		    f->context_ref.reserved || f->security_ref.reserved || f->raw_phy_info ||
		    f->rx_first_sample || f->rx_last_sample || f->segment_id || f->observation_id ||
		    f->time_valid)
			return -EINVAL;
		if (!link->slots[0].sealed || f->context_ref.id != c->h.object_id ||
		    f->context_ref.generation != c->h.object_gen ||
		    le16_to_cpu(f->context_ref.kind) != SLIO_CONTEXT)
			return -ESTALE;
		if (memcmp(&f->security_ref, &c->security_ref, sizeof(f->security_ref)) ||
		    le16_to_cpu(f->direction) != SLIO_TX ||
		    le32_to_cpu(f->representation) != SLIO_TX_PLAIN || packet < SLIO_A1 ||
		    packet > SLIO_EMPTY_A2)
			return -EOPNOTSUPP;
		if (n > le16_to_cpu(c->max_tx_plain) ||
		    le32_to_cpu(f->wire_bytes) > le16_to_cpu(c->max_tx_wire))
			return -EINVAL;
		if (packet == SLIO_A1) {
			if (n > 255 || (le32_to_cpu(f->a1_type) & 0xfffff8f8U) ||
			    le32_to_cpu(c->tx_lid) != 0xffffff || c->tx_crc != SLIO_CRC24 ||
			    le32_to_cpu(c->tx_crc_init) != 0x555555)
				return -EINVAL;
		} else if (
		        f->a1_type || ((packet == SLIO_EMPTY_A2) != (n == 0)) ||
		        le32_to_cpu(c->tx_lid) == 0xffffff)
			return -EINVAL;
	}
	return 0;
}
/* Publish public identities only after the doorbell has completed successfully. */
static int slio_object_accepted(struct pl_io_rx *rx, const struct slio_header *h)
{
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	const struct slio_control *c = (const void *)h;
	u16 kind = le16_to_cpu(h->kind);
	int slot;

	rx->io_command = le64_to_cpu(h->command_id);
	slot = slio_slot_index(
	        rx, kind == SLIO_CONTROL ? le16_to_cpu(c->target.kind) : kind,
	        le64_to_cpu(h->object_id));
	if (kind == SLIO_CONTROL) {
		if (slot >= 0)
			link->slots[slot].sealed = false;
	} else {
		if (slot < 0)
			for (slot = kind == SLIO_CONTEXT ? 0 : 1; slot < 3; slot++)
				if (!link->slots[slot].sealed)
					break;
		if (slot == 3)
			return slio_unknown(rx, -EPROTO);
		rx->io_object_high[kind == SLIO_FRAME] =
		        max(rx->io_object_high[kind == SLIO_FRAME], le64_to_cpu(h->object_id));
		link->slots[slot].id = le64_to_cpu(h->object_id);
		link->slots[slot].gen = le32_to_cpu(h->object_gen);
		link->slots[slot].sealed = true;
		if (kind == SLIO_CONTEXT) {
			memcpy(&link->context, h, sizeof(link->context));
			link->rx_no_pilot =
			        false; /* installed only by the negotiated link update */
		} else {
			const struct slio_frame *f = (void *)h;
			link->slots[slot].bytes = le32_to_cpu(f->data_bytes);
			link->slots[slot].packet_class = le16_to_cpu(f->packet_class);
			link->slots[slot].a1_type = le32_to_cpu(f->a1_type);
			/* FRAME packing uses SLIO_LL_DATA for the A2 wire subtype 3. */
			link->slots[slot].plain_security_start =
			        !f->security_ref.id &&
			        link->slots[slot].packet_class == SLIO_LL_DATA &&
			        link->slots[slot].bytes == 3 && !memcmp(f + 1, "\x06\0\0", 3);
		}
	}
	return 0;
}
static int slio_exec(struct pl_io_rx *rx, struct slio_xfer *x)
{
	struct slio_header *h;
	struct slio_control *c;
	void __user *user = u64_to_user_ptr(x->user_address);
	u16 kind;
	bool switching;
	int ret;
	h = memdup_user(user, x->buffer_bytes);
	if (IS_ERR(h))
		return PTR_ERR(h);
	c = (void *)h;
	if (slio_retained_recovering(rx)) {
		ret = slio_retained_recovery_admit(
		        SLE_IO_EXEC, le16_to_cpu(h->kind),
		        x->buffer_bytes == sizeof(*c) ? le32_to_cpu(c->opcode) : 0);
		if (ret)
			goto out;
	}
	if (rx->io_mode == SLIO_IO_MODE_RETAINED && x->buffer_bytes == sizeof(*c) &&
	    le16_to_cpu(h->kind) == SLIO_CONTROL && le32_to_cpu(c->opcode) == SLIO_CONSUME_STOP) {
		ret = slio_retained_stop_consume_exec(rx, c, x->abi_minor);
		goto out;
	}
	if (rx->io_mode == SLIO_IO_MODE_RETAINED && x->buffer_bytes == sizeof(*c) &&
	    le16_to_cpu(h->kind) == SLIO_CONTROL &&
	    (le32_to_cpu(c->opcode) == SLIO_ACK_RESULT ||
	     (le32_to_cpu(c->opcode) == SLIO_RELEASE_OBJECT &&
	      (le64_to_cpu(c->target.id) >> 63)))) {
		ret = slio_retained_dispose(rx, c);
		goto out;
	}
	if (rx->info.owner == PL_IO_QUARANTINED) {
		ret = -ESHUTDOWN;
		goto out;
	}
	switching = slio_schedule_inflight(rx);
	ret = slio_validate(rx, h, x->buffer_bytes);
	if (ret)
		goto out;
	kind = le16_to_cpu(h->kind);
	if (rx->io_phy_first_event &&
	    (kind == SLIO_CONTEXT || kind == SLIO_SECURITY ||
	     (kind == SLIO_CONTROL && le32_to_cpu(c->opcode) == SLIO_RELEASE_OBJECT &&
	      le16_to_cpu(c->target.kind) == SLIO_CONTEXT))) {
		ret = -EBUSY;
		goto out;
	}
	if (switching && (rx->io_resident_session || kind != SLIO_CONTROL ||
	                  (le32_to_cpu(c->opcode) != SLIO_RELEASE_OBJECT &&
	                   le32_to_cpu(c->opcode) != SLIO_END_SESSION))) {
		ret = -EBUSY;
		goto out;
	}
	if (rx->io_event_pending &&
	    !(kind == SLIO_CONTROL && le32_to_cpu(c->opcode) == SLIO_END_SESSION)) {
		ret = -EBUSY;
		goto out;
	}
	if (kind == SLIO_CONTROL && le32_to_cpu(c->opcode) == SLIO_BIND_PROFILE) {
		ret = slio_bind(rx, c);
		goto out;
	}
	if (kind == SLIO_CONTROL && le32_to_cpu(c->opcode) == SLIO_END_SESSION) {
		if (rx->io_session == U64_MAX) {
			ret = -EOVERFLOW;
			goto out;
		}
		ret = slio_clear(rx);
		if (!ret)
			rx->io_session++; /* Fresh identity on the same exclusive fd. */
		goto out;
	}
	if (x->buffer_bytes > readl(rx->io + SLIO_K_MAX_BYTES)) {
		ret = -EMSGSIZE;
		goto out;
	}
	/* STOP admission cut before any reservation or staging write. */
	if (rx->io_mode == SLIO_IO_MODE_RETAINED) {
		ret = slio_retained_stop_admit(&rx->io_retained_state->stop, kind);
		if (ret)
			goto out;
	}
	if (readl(rx->io + SLIO_REG_STATUS) & 6) {
		ret = -EBUSY;
		goto out;
	}
	ret = slio_transport_exec(rx, h, x);
	if (ret || x->returned_bytes)
		goto out;
	ret = slio_object_accepted(rx, h);
out:
	/* Even an unsupported/rejected SECURITY request may contain real keys. */
	if (le16_to_cpu(h->kind) == SLIO_SECURITY || le16_to_cpu(h->kind) == SLIO_FRAME)
		memzero_explicit(h, x->buffer_bytes);
	kfree(h);
	return ret;
}
/* A retained (orphaned) binding reopens in recovery mode on the same
 * session/epoch: no new session number and no rebind. */
static int slio_open(struct inode *inode, struct file *file)
{
	struct pl_io_rx *rx = container_of(file->private_data, struct pl_io_rx, io_misc);
	int ret;
	(void)inode;
	mutex_lock(&rx->mutex);
	ret = slio_retained_open_mode(
	        rx->io_retained_state, rx->opened, rx->detached,
	        rx->info.owner == PL_IO_QUARANTINED, rx->io_session);
	if (ret >= 0) {
		if (ret)
			rx->io_retained_state->recovery = true;
		else
			rx->io_session++;
		rx->opened = true;
		file->private_data = rx;
		ret = 0;
	}
	mutex_unlock(&rx->mutex);
	return ret;
}

/* Keep the binding past its owner and hold the module and device through
 * the existing orphan_pin (taken once, by retention or quarantine). */
static void slio_retained_retain(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;
	unsigned long flags;
	m->retained = true;
	spin_lock_irqsave(&rx->lock, flags);
	if (!rx->orphan_pin) {
		__module_get(THIS_MODULE);
		get_device(rx->dev);
		rx->orphan_pin = true;
		m->pinned = true;
	}
	spin_unlock_irqrestore(&rx->lock, flags);
}
/* After a proven END_SESSION only, from an ioctl (its file holds the module).
 * A quarantine pin is never dropped: quarantine refuses END_SESSION. */
static void slio_retained_unretain(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;
	unsigned long flags;
	bool drop;
	m->retained = false;
	spin_lock_irqsave(&rx->lock, flags);
	drop = m->pinned && rx->orphan_pin && rx->info.owner != PL_IO_QUARANTINED;
	if (drop)
		rx->orphan_pin = false;
	m->pinned = false;
	spin_unlock_irqrestore(&rx->lock, flags);
	if (drop) {
		put_device(rx->dev);
		module_put(THIS_MODULE);
	}
}

/* Exit (retained result lifecycle design section 1): bounded quiescing without implicit ACK or
 * RELEASE and without END_SESSION for a bound RETAINED owner. Nothing is cancelled
 * on the PL; the collector settles what it can within the bound (it keeps
 * running afterwards while anything is open), then the binding, results,
 * frames, fault record, STOP state and quarantine stay and the session is
 * orphaned. Device mutex held; dropped only for the bounded wait (the file
 * is still open, so no other owner can appear). 1 = retained. */
#define SLIO_RETAINED_EXIT_BOUND_MS 20U
static int slio_close(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;

	if (rx->detached)
		return 0;
	memset(rx->io_sec_slots, 0, sizeof(rx->io_sec_slots));
	rx->io_sec_job.tag = 0;
	slio_fastlock_cancel(rx);
	if (!m || rx->io_mode != SLIO_IO_MODE_RETAINED || !rx->io_bound) {
		if (m)
			m->recovery = false;
		return slio_clear(rx);
	}
	slio_retained_kick(rx, false);
	if (m->collector_armed) {
		mutex_unlock(&rx->mutex);
		wait_event_timeout(
		        rx->io_wait, !READ_ONCE(m->collector_armed),
		        msecs_to_jiffies(SLIO_RETAINED_EXIT_BOUND_MS));
		mutex_lock(&rx->mutex);
	}
	if (rx->detached)
		return 0;
	m->recovery = false;
	slio_retained_retain(rx);
	return 1;
}
static int slio_release(struct inode *inode, struct file *file)
{
	struct pl_io_rx *rx = file->private_data;
	int ret;
	(void)inode;
	mutex_lock(&rx->mutex);
	ret = slio_close(rx);
	rx->opened = false;
	slio_retained_service(rx);
	mutex_unlock(&rx->mutex);
	return ret > 0 ? 0 : ret;
}
static void slio_read_words(struct pl_io_rx *rx, u32 offset, void *out, size_t bytes)
{
	__le32 *words = out;
	size_t i;
	for (i = 0; i < bytes / 4; i++)
		words[i] = cpu_to_le32(readl(rx->io + offset + i * 4));
}
static int slio_info(struct pl_io_rx *rx, struct slio_xfer *x)
{
	union {
		struct slio_caps caps;
		struct slio_time time;
		struct slio_recovery recovery;
		struct slio_rx_status rx_status;
	} object = {};
	struct slio_header *h = &object.caps.h;
	void __user *user = u64_to_user_ptr(x->user_address);
	__le32 build[8];
	u32 bytes;
	u16 kind;
	int ret;
	if (copy_from_user(h, user, sizeof(*h)))
		return -EFAULT;
	kind = le16_to_cpu(h->kind);
	if (kind != SLIO_CAPS && kind != SLIO_TIME && kind != SLIO_RECOVERY &&
	    kind != SLIO_RX_STATUS)
		return -EOPNOTSUPP;
	if (kind == SLIO_RX_STATUS &&
	    (rx->io_mode != SLIO_IO_MODE_RETAINED || x->abi_minor != SLIO_ABI_MINOR_RETAINED))
		return -EOPNOTSUPP;
	if (kind == SLIO_RECOVERY && !slio_retained_recovering(rx))
		return -EPERM;
	bytes = kind == SLIO_CAPS        ? sizeof(object.caps)
	        : kind == SLIO_RECOVERY  ? sizeof(object.recovery)
	        : kind == SLIO_RX_STATUS ? sizeof(object.rx_status)
	                                 : sizeof(object.time);
	if (x->buffer_bytes != bytes || le32_to_cpu(h->bytes) != bytes)
		return -EINVAL;
	if (le16_to_cpu(h->schema) != SLIO_SCHEMA)
		return -EPROTONOSUPPORT;
	if (copy_from_user(&object, user, bytes))
		return -EFAULT;
	/* Revalidate the prefix in the complete copy; userspace can race either copy. */
	if (le16_to_cpu(h->kind) != kind || le16_to_cpu(h->schema) != SLIO_SCHEMA ||
	    le32_to_cpu(h->bytes) != bytes)
		return -EINVAL;
	if (kind == SLIO_TIME && slio_schedule_inflight(rx))
		return -EBUSY;
	if (kind == SLIO_CAPS) {
		if (object.caps.profile_id &&
		    (!rx->io_bound || le32_to_cpu(object.caps.profile_id) != slio_phy_profile(rx) ||
		     !readl(rx->io + SLIO_K_MAX_BYTES)))
			return -EOPNOTSUPP;
		object.caps.profile_id = 0;
		slio_read_words(rx, SLIO_REG_BUILD, build, sizeof(build));
		if (memchr_inv(object.caps.build_id, 0, sizeof(build)) &&
		    memcmp(object.caps.build_id, build, sizeof(build)))
			return -ESTALE;
		memset(object.caps.build_id, 0, sizeof(build));
	}
	if (memchr_inv((u8 *)&object + 8, 0, bytes - 8))
		return -EINVAL;
	memset(&object, 0, sizeof(object));
	if (kind == SLIO_RECOVERY) {
		slio_retained_recovery_snapshot(rx, &object.recovery);
	} else if (kind == SLIO_CAPS) {
		memcpy(object.caps.build_id, build, sizeof(build));
		slio_read_words(rx, SLIO_REG_INSTANCE, object.caps.instance_id, 16);
		slio_read_words(rx, SLIO_REG_IMPLEMENTED, object.caps.implemented, 16);
		/* Existing probes whitelist object features. DMA and IRQ are driver-owned. */
		object.caps.implemented[0] &=
		        cpu_to_le32(~((1U << SLIO_CAP_DMA_OBJECTS) | (1U << SLIO_CAP_IRQ)));
		object.caps.max_object_bytes =
		        cpu_to_le32(readl(rx->io + SLIO_K_MAX_BYTES) ?: sizeof(object.caps));
		object.caps.tx_candidates = cpu_to_le16(readl(rx->io + SLIO_K_CANDIDATES));
		if (rx->io_mode == SLIO_IO_MODE_RETAINED)
			slio_retained_caps(&object.caps);
		if (le32_to_cpu(object.caps.implemented[0]) & (1U << SLIO_CAP_CCM_AC2))
			object.caps.active_ccm = cpu_to_le16(1);
		if (rx->io_rx_lmac) {
			object.caps.selected_mode = cpu_to_le32(
			        rx->io_tx_lmac ? SLIO_IO_MODE_LMAC_BIDIRECTIONAL
				               : SLIO_IO_MODE_LMAC_RX);
			object.caps.max_rx_wire = object.caps.max_rx_plain = cpu_to_le16(255);
			object.caps.max_tx_wire = object.caps.max_tx_plain =
			        cpu_to_le16(rx->io_tx_lmac ? 255 : 0);
		}
		if (rx->io_tx_lmac && rx->io_ccm) {
			object.caps.max_rx_plain = object.caps.max_tx_plain = cpu_to_le16(251);
			if (slio_extended_tx(rx)) {
				object.caps.max_tx_wire = cpu_to_le16(SLIO_FT2_TX_MAX_WIRE);
				object.caps.max_tx_plain = cpu_to_le16(SLIO_FT2_TX_MAX_PLAIN);
			}
		}
		if (rx->io_bound) {
			object.caps.profile_id = cpu_to_le32(slio_phy_profile(rx));
			object.caps.h.profile_gen = cpu_to_le32(rx->io_profile_gen);
			object.caps.h.epoch = cpu_to_le64(rx->io_epoch);
			/* Binding is reported by profile_id and its identity above.
			 * bound_valid describes proven timing bounds, not ownership. */
		}
		object.caps.transport_mask =
		        cpu_to_le32(BIT(SLIO_CAP_MMIO) | BIT(SLIO_CAP_DMA_OBJECTS));
		/* Unqualified OBJECTS profile: eligible stays zero, including LMAC_OWNER. */
	} else {
		struct slio_time time;
		u32 drops;
		ret = slio_transport_time(rx, &time, &drops);
		if (ret)
			return ret;
		if (kind == SLIO_RX_STATUS) {
			unsigned int i;
			object.rx_status.now_sample = time.now_sample;
			object.rx_status.time_valid = time.valid_flags;
			object.rx_status.capacity_drops = cpu_to_le32(drops);
			/* Collection settles actual PL records, never synthesizes pool
			 * occupancy from capacity. The TIME/drop snapshot remains held. */
			slio_retained_collect(rx);
			for (i = 0; i < SLIO_RETAINED_APP_BUNDLES; i++) {
				const struct slio_retained_app_bundle *b =
				        &rx->io_retained_state->app.bundles[i];
				unsigned int j;
				for (j = 1; b->live && j < 3; j++) {
					struct slio_ref f = {
					        .id = cpu_to_le64(b->ids[j]),
					        .kind = cpu_to_le16(SLIO_RESULT)};
					struct slio_ref *out = object.rx_status.results;
					if (!(b->published & (1U << j)) || (b->acked & (1U << j)))
						continue;
					if (!out[0].id || b->ids[j] < le64_to_cpu(out[0].id)) {
						out[1] = out[0];
						out[0] = f;
					} else if (!out[1].id || b->ids[j] < le64_to_cpu(out[1].id))
						out[1] = f;
				}
			}
			slio_retained_app_frames(
			        &rx->io_retained_state->app, object.rx_status.frames);
			h->epoch = cpu_to_le64(rx->io_epoch);
			h->profile_gen = cpu_to_le32(rx->io_profile_gen);
			h->domain_id = cpu_to_le32(SLIO_DOMAIN_PREPACK);
		} else
			object.time = time;
	}
	h->kind = cpu_to_le16(kind);
	h->schema = cpu_to_le16(SLIO_SCHEMA);
	h->bytes = cpu_to_le32(bytes);
	h->session_id = cpu_to_le64(rx->io_session);
	if (copy_to_user(user, &object, bytes))
		return -EFAULT;
	x->returned_bytes = bytes;
	return 0;
}
static int slio_xfer_valid(const struct slio_xfer *x)
{
	if (x->size != sizeof(*x) || x->flags || x->reserved || x->returned_bytes ||
	    x->buffer_bytes < sizeof(struct slio_header) || x->buffer_bytes > 4096 ||
	    (x->buffer_bytes & 7) || !x->user_address || (x->user_address & 7) ||
	    x->user_address > ULONG_MAX || x->buffer_bytes - 1 > ULONG_MAX - x->user_address)
		return -EINVAL;
	if (x->abi_major != SLIO_ABI_MAJOR || x->abi_minor > SLIO_ABI_MINOR_RETAINED)
		return -EPROTONOSUPPORT;
	return 0;
}

/* Pure validation of the complete copied envelope, before metadata staging. */
static int slio_event_validate(struct pl_io_rx *rx, const struct slio_event_submit *s)
{
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	const struct slio_event *e = &s->event;
	const struct slio_header *h = &e->h;
	const struct slio_event_metadata *m = &s->metadata;
	u32 action = le16_to_cpu(e->action), tv = le32_to_cpu(e->time_valid);
	u64 origin = le64_to_cpu(e->slot_origin_sample), end = le64_to_cpu(e->event_end_sample);
	u64 open = le64_to_cpu(e->rx_open_sample), close = le64_to_cpu(e->rx_close_sample);
	u64 target = le64_to_cpu(e->tx_target_sample), submit = le64_to_cpu(e->submit_by_sample);
	u32 guard = le32_to_cpu(e->guard_samples);
	int slot;
	if (s->size != sizeof(*s) || s->flags || s->reserved1 || s->ack ||
	    memchr_inv(s->reserved, 0, sizeof(s->reserved)) ||
	    memchr_inv(&s->reject, 0, sizeof(s->reject)) || le16_to_cpu(h->kind) != SLIO_EVENT ||
	    le32_to_cpu(h->bytes) != sizeof(*e) || h->flags || h->reserved0 || h->reserved1 ||
	    e->reserved0 || memchr_inv(e->reserved1, 0, sizeof(e->reserved1)) ||
	    e->context_ref.reserved || e->tx_offer_ref.reserved ||
	    le32_to_cpu(h->domain_id) != SLIO_DOMAIN_PREPACK)
		return -EINVAL;
	if (le16_to_cpu(h->schema) != SLIO_SCHEMA)
		return -EPROTONOSUPPORT;
	if (!rx->io_bound || rx->io_mode != SLIO_IO_MODE_RETAINED)
		return -EOPNOTSUPP;
	if (rx->io_rx_lmac && !rx->io_tx_lmac && action != SLIO_RX_ONLY)
		return -EOPNOTSUPP;
	if (rx->io_event_pending)
		return -EAGAIN;
	if (rx->io_phy_instant.id) {
		int ret = slio_phy_instant_event_valid(
		        &rx->io_phy_instant, rx->io_phy_first_event, e);

		if (ret)
			return ret;
	}
	if (le64_to_cpu(h->session_id) != rx->io_session || le64_to_cpu(h->epoch) != rx->io_epoch ||
	    le32_to_cpu(h->profile_gen) != rx->io_profile_gen || !h->command_id ||
	    le64_to_cpu(h->command_id) <= rx->io_command || !h->object_id ||
	    le64_to_cpu(h->object_id) <= rx->io_event_high || le32_to_cpu(h->object_gen) != 1)
		return -ESTALE;
	if (!link->slots[0].sealed || e->context_ref.id != link->context.h.object_id ||
	    e->context_ref.generation != link->context.h.object_gen ||
	    le16_to_cpu(e->context_ref.kind) != SLIO_CONTEXT)
		return -ESTALE;
	if (link->rx_no_pilot != !!(rx->phy_link & PL_IO_PHY_FT2_RX_NO_PILOT) ||
	    le32_to_cpu(link->context.phy_profile) != slio_phy_profile(rx) ||
	    ((rx->phy_link == PL_IO_PHY_ACCESS_16M || (rx->io_tx_lmac && rx->phy_link == 0)) &&
	     le32_to_cpu(link->context.rx_lid) != 0xffffff) ||
	    ((rx->phy_link & PL_IO_PHY_ACTIVE) &&
	     (le32_to_cpu(link->context.rx_lid) != rx->phy_lid ||
	      le32_to_cpu(link->context.rx_crc_init) != rx->phy_crc_init)))
		return -ESTALE;
	slot = slio_slot_index(rx, SLIO_FRAME, le64_to_cpu(e->tx_offer_ref.id));
	if (action == SLIO_RX_ONLY) {
		if (memchr_inv(&e->tx_offer_ref, 0, sizeof(e->tx_offer_ref)))
			return -EINVAL;
	} else if (
	        slot < 1 || !link->slots[slot].sealed ||
	        le32_to_cpu(e->tx_offer_ref.generation) != link->slots[slot].gen ||
	        le16_to_cpu(e->tx_offer_ref.kind) != SLIO_FRAME)
		return -ESTALE;
	if ((action != SLIO_TX_FIRST_RX && action != SLIO_RX_THEN_REPLY && action != SLIO_TX_ONLY &&
	     action != SLIO_RX_ONLY) ||
	    (!rx->io_tx_lmac &&
	     memchr_inv(&e->lookahead_offer_ref, 0, sizeof(e->lookahead_offer_ref))) ||
	    (le16_to_cpu(e->radio_mode) != SLIO_FASTLOCK_MODE &&
	     (memchr_inv(&e->hop_plan_ref, 0, sizeof(e->hop_plan_ref)) || e->hop_start_sample)) ||
	    (tv & ~11U) || le16_to_cpu(e->rx_limit) != 1 ||
	    le16_to_cpu(e->radio_mode) > SLIO_FASTLOCK_MODE)
		return -EOPNOTSUPP;
	if (rx->io_tx_lmac) {
		const struct slio_ref *next = &e->lookahead_offer_ref;
		if (m->info || (m->flags & (SLIO_REPLY_E | SLIO_REPLY_PEER_NESN)))
			return -EINVAL; /* Fast header state is owned by PL. */
		if (next->id) {
			int other = slio_slot_index(rx, SLIO_FRAME, le64_to_cpu(next->id));
			if (action == SLIO_RX_ONLY || other < 1 || other == slot ||
			    !link->slots[other].sealed ||
			    le32_to_cpu(next->generation) != link->slots[other].gen ||
			    le16_to_cpu(next->kind) != SLIO_FRAME || next->reserved)
				return -ESTALE;
		} else if (memchr_inv(next, 0, sizeof(*next)))
			return -EINVAL;
	}
	if (le16_to_cpu(e->rx_seed) > 127 || le16_to_cpu(e->tx_seed) > 127 || !e->schedule_gen ||
	    origin >= end ||
	    (action == SLIO_RX_ONLY ? target || (tv & 1)
	                            : (target < origin || target >= end || !(tv & 1))) ||
	    submit > U64_MAX - guard ||
	    (action != SLIO_TX_ONLY &&
	     (!(tv & 2) || open >= close || close >= end || submit + guard > open)) ||
	    (action != SLIO_RX_THEN_REPLY && action != SLIO_RX_ONLY && submit + guard > target) ||
	    (!(tv & 2) && (open || close || e->expected_rx_sample)) ||
	    (!(tv & 8) && e->radio_ready_by_sample) ||
	    (le16_to_cpu(e->radio_mode) != 0 && !(tv & 8)))
		return -EINVAL;
	if (slio_ft2_active(rx)) {
		if ((action != SLIO_TX_ONLY && le16_to_cpu(e->rx_seed) < 64) ||
		    (action != SLIO_RX_ONLY && le16_to_cpu(e->tx_seed) < 64) ||
		    ((action == SLIO_TX_FIRST_RX || action == SLIO_RX_THEN_REPLY) &&
		     e->rx_seed != e->tx_seed) ||
		    (action == SLIO_RX_THEN_REPLY && !link->context.slot_samples && m->comp))
			return -EINVAL;
	}
	if (action == SLIO_RX_ONLY) {
		if (rx->io_tx_lmac && (rx->phy_link == PL_IO_PHY_ACCESS_16M || rx->phy_link == 0) &&
		    link->context.security_ref.id)
			return -EOPNOTSUPP;
		return memchr_inv(m, 0, sizeof(*m)) || !rx->phy_started || open < origin ? -EINVAL
		                                                                         : 0;
	}
	if (m->info > 0xfffff || m->pre > 4096 || m->comp < -65536 || m->comp > 65536 ||
	    (m->flags & ~31U) ||
	    (m->flags & 3) != (le16_to_cpu(e->radio_mode) == SLIO_FASTLOCK_MODE ? 2 : 3) ||
	    !m->calibration_gen || m->tail_samples == U32_MAX || m->calibration_start > origin ||
	    m->calibration_end < end || m->epoch_base > origin ||
	    m->epoch_base != rx->epoch_info.base ||
	    (action != SLIO_TX_ONLY && (!(m->flags & SLIO_PS_RX_ARMED) || !rx->phy_started)) ||
	    (action == SLIO_RX_THEN_REPLY
	             ? (open < m->epoch_base || close - m->epoch_base > U64_MAX - (1U << 20))
		     : (m->pre || m->comp || (m->flags & (SLIO_REPLY_E | SLIO_REPLY_PEER_NESN)))))
		return -EINVAL;
	if (rx->io_tx_lmac) {
		if (link->slots[slot].packet_class == SLIO_A1 &&
		    (action != SLIO_TX_ONLY ||
		     (rx->phy_link != PL_IO_PHY_ACCESS_16M && rx->phy_link != 0) ||
		     link->context.security_ref.id))
			return -EOPNOTSUPP;
		return 0;
	}
	if (link->slots[slot].packet_class == SLIO_A1) {
		if (action == SLIO_RX_THEN_REPLY ||
		    m->info != ((link->slots[slot].bytes << 12) |
		                ((link->slots[slot].a1_type >> 8) << 3) |
		                (link->slots[slot].a1_type & 7)))
			return -EINVAL;
	} else if (
	        (m->info >> 9) != link->slots[slot].bytes || (m->info & 0x180) ||
	        !!(m->info & 4) != (link->slots[slot].packet_class == SLIO_EMPTY_A2))
		return -EINVAL;
	return 0;
}
/* Check admission before reserving SQ identities. */
static int slio_command_ready(struct pl_io_rx *rx)
{
	if (rx->info.owner == PL_IO_QUARANTINED)
		return -ESHUTDOWN;
	if (rx->io_mode == SLIO_IO_MODE_RETAINED && rx->io_retained_command_pending)
		return -EAGAIN;
	if (readl(rx->io + SLIO_REG_STATUS) & 6)
		return -EBUSY;
	if (max(readl(rx->io + SLIO_REG_ACK), rx->io_command_token) == U32_MAX)
		return -EOVERFLOW;
	return 0;
}
static bool slio_event_state_busy(u32 state)
{
	return (state & 9) || ((state & 2) && !(state & 4));
}
static int slio_event_submit(struct pl_io_rx *rx, struct slio_event_submit *s)
{
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	u64 id = le64_to_cpu(s->event.h.object_id);
	int ret = slio_event_validate(rx, s);
	unsigned i;
	if (ret)
		return ret;
	ret = slio_fastlock_event(rx, &s->event);
	if (ret)
		return ret;
	/* Software must reconcile APPLIED before submitting at the new PHY. */
	if (rx->io_phy_instant.state == SLIO_PHY_INSTANT_PENDING &&
	    readl(rx->io + SLIO_K_PHY_INSTANT_STATE) != SLIO_PHY_INSTANT_PENDING)
		return -ESTALE;
	ret = slio_command_ready(rx);
	if (!ret && rx->io_mode == SLIO_IO_MODE_RETAINED)
		ret = slio_retained_quarantined(rx)
		              ? -ESHUTDOWN
		              : slio_retained_stop_admit(&rx->io_retained_state->stop, SLIO_EVENT);
	if (ret)
		return ret;
	if (slio_event_state_busy(readl(rx->io + SLIO_K_EVENT_STATE)))
		return -EBUSY;
	if (rx->io_mode == SLIO_IO_MODE_RETAINED) {
		if (!rx->io_retained_next || rx->io_retained_next >= (1ULL << 63) - 3 ||
		    rx->io_retained_frame_next >= (1ULL << 63) - 2)
			return -EOVERFLOW;
		ret = slio_transport_event_window(rx, &s->event);
		if (ret)
			return ret;
		ret = slio_retained_app_reserve(&rx->io_retained_state->app);
		if (ret)
			return ret;
	}
	if (rx->io_mode == SLIO_IO_MODE_RETAINED) {
		u32 token = max(readl(rx->io + SLIO_REG_ACK), rx->io_command_token) + 1;
		struct slio_retained_ledger *l = &rx->io_retained_state->ledger;
		struct slio_retained_app_bundle *app =
		        &rx->io_retained_state->app.bundles[rx->io_retained_state->app.active - 1];
		unsigned int slots = le16_to_cpu(s->event.action) == SLIO_TX_ONLY ? 1 : 3;
		app->identity = s->event.h;
		rx->io_retained_identity = s->event.h;
		rx->io_retained_security_ref = link->security_ref;
		/* A1 access slots do not install an LMAC owner. Keep the admitted
		 * profile while draining, even if STOP clears the context. */
		if (link->security_ref.id)
			rx->io_retained_state->peer_rx_owner = 3;
		else if (le32_to_cpu(link->context.rx_lid) == 0xffffff)
			rx->io_retained_state->peer_rx_owner = 0;
		else
			rx->io_retained_state->peer_rx_owner = rx->io_tx_lmac ? 2 : rx->io_rx_lmac;
		slio_retained_header(
		        &rx->io_retained_identity, SLIO_RESULT, sizeof(struct slio_result));
		rx->io_retained_fetched = rx->io_retained_acked = 0;
		rx->io_retained_frame_live = rx->io_retained_frame_seen = 0;
		/* Establish the ledger before publishing the EVENT SQ entry.
		 * IDs retire even on rejection.
		 * Only reserved RX obligations (mask 3) enter the settler. */
		for (i = 0; i < slots; i++) {
			ret = slio_retained_result_track(
			        l, SLIO_RETAINED_EVENT_SLOT + i, &s->event.h, &s->event.context_ref,
			        rx->io_retained_next + i, token);
			if (ret) {
				while (i) {
					i--;
					slio_retained_result_admission(
					        l, rx->io_retained_next + i, token, false);
				}
				slio_retained_app_reject(&rx->io_retained_state->app);
				return ret;
			}
		}
		for (i = 0; i < 3; i++) {
			rx->io_retained_ids[i] = rx->io_retained_next++;
			app->ids[i] = i < slots ? rx->io_retained_ids[i] : 0;
		}
		for (i = 0; i < 2; i++) {
			rx->io_retained_frames[i] = (struct slio_ref){
			        .id = cpu_to_le64((1ULL << 63) | rx->io_retained_frame_next++),
			        .generation = cpu_to_le32(1),
			        .kind = cpu_to_le16(SLIO_FRAME)};
			app->frames[i] = rx->io_retained_frames[i];
		}
	}
	rx->io_event_high = id;
	ret = slio_transport_event_submit(rx, s);
	if (!ret && rx->io_mode == SLIO_IO_MODE_RETAINED) {
		struct slio_retained_state *m = rx->io_retained_state;
		/* A definitive rejection retires the bundle; an error stays open
		 * (ambiguous) and settles UNKNOWN from the ledger. */
		for (i = 0; i < 3; i++) {
			struct slio_retained_result_entry *entry =
			        slio_retained_result_find(&m->ledger, rx->io_retained_ids[i]);

			if (entry && !entry->accepted)
				slio_retained_result_admission(
				        &m->ledger, entry->id, entry->token, !s->ack);
		}
		if (s->ack)
			slio_retained_app_reject(&m->app);
		m->event_end = le64_to_cpu(s->event.event_end_sample);
		m->event_accepted_ns = ktime_get_ns();
	}
	if (!ret && !s->ack) {
		if (le16_to_cpu(s->event.radio_mode) == SLIO_FASTLOCK_MODE)
			slio_fastlock_at(rx, 0)->claimed = true;
		if (rx->io_phy_instant.state == SLIO_PHY_INSTANT_APPLIED)
			rx->io_phy_first_event = false;
		rx->io_event_schedule = le64_to_cpu(s->event.schedule_gen);
		rx->io_event_id = id;
		rx->io_event_command = le64_to_cpu(s->event.h.command_id);
		rx->io_event_action = le16_to_cpu(s->event.action);
		rx->io_event_pending = true;
	}
	return ret;
}
static int slio_identity(struct pl_io_rx *rx, u64 session, u64 epoch, u64 id, u32 gen, u32 profile)
{
	return !rx->io_bound || rx->io_mode != SLIO_IO_MODE_RETAINED || !rx->io_event_pending ||
	                       session != rx->io_session || epoch != rx->io_epoch ||
	                       id != rx->io_event_id || gen != 1 || profile != rx->io_profile_gen
	               ? -ESTALE
		       : 0;
}
static int slio_event_wait_valid(struct pl_io_rx *rx, const struct slio_event_wait *w)
{
	if (w->size != sizeof(*w) || w->timeout_ms > 100 ||
	    memchr_inv(&w->status, 0, sizeof(*w) - offsetof(struct slio_event_wait, status)))
		return -EINVAL;
	if (w->command_id != rx->io_event_command)
		return -ESTALE;
	return slio_identity(
	        rx, w->session_id, w->epoch, w->event_id, w->event_gen, w->profile_gen);
}
static int slio_event_wait_active(struct pl_io_rx *rx, struct slio_event_wait *w)
{
	int ret = slio_event_wait_valid(rx, w);
	if (ret)
		return ret;
	return slio_transport_wait(rx, w);
}
/* Retained terminal snapshot belongs to the event identity, not to whichever
 * event currently occupies the hardware mailbox. */
static int slio_event_wait(struct pl_io_rx *rx, struct slio_event_wait *w)
{
	unsigned int i;
	if (w->size != sizeof(*w) || w->timeout_ms > 100 ||
	    memchr_inv(&w->status, 0, sizeof(*w) - offsetof(struct slio_event_wait, status)))
		return -EINVAL;
	if (rx->io_mode == SLIO_IO_MODE_RETAINED) {
		for (i = 0; i < SLIO_RETAINED_APP_BUNDLES; i++) {
			const struct slio_retained_app_bundle *b =
			        &rx->io_retained_state->app.bundles[i];
			const struct slio_header *h = &b->identity;
			if (!b->live || !b->received ||
			    w->session_id != le64_to_cpu(h->session_id) ||
			    w->epoch != le64_to_cpu(h->epoch) ||
			    w->event_id != le64_to_cpu(h->object_id) ||
			    w->command_id != le64_to_cpu(h->command_id) ||
			    w->event_gen != le32_to_cpu(h->object_gen) ||
			    w->profile_gen != le32_to_cpu(h->profile_gen))
				continue;
			{
				u32 timeout = w->timeout_ms;
				*w = b->wait;
				w->timeout_ms = timeout;
			}
			return 0;
		}
	}
	return slio_event_wait_active(rx, w);
}

static int slio_event_cancel_valid(struct pl_io_rx *rx, const struct slio_event_cancel *c)
{
	if (c->size != sizeof(*c) || c->flags || c->ack ||
	    memchr_inv(c->reserved, 0, sizeof(c->reserved)) ||
	    memchr_inv(&c->reject, 0, sizeof(c->reject)))
		return -EINVAL;
	if (!c->command_id || c->command_id <= rx->io_command)
		return -ESTALE;
	return slio_identity(
	        rx, c->session_id, c->epoch, c->event_id, c->event_gen, c->profile_gen);
}
static int slio_event_cancel(struct pl_io_rx *rx, struct slio_event_cancel *c)
{
	struct slio_control object = {
	        .h = {.kind = cpu_to_le16(SLIO_CONTROL),
		      .schema = cpu_to_le16(SLIO_SCHEMA),
		      .bytes = cpu_to_le32(sizeof(object)),
		      .session_id = cpu_to_le64(c->session_id),
		      .epoch = cpu_to_le64(c->epoch),
		      .command_id = cpu_to_le64(c->command_id),
		      .object_id = cpu_to_le64(c->event_id),
		      .object_gen = cpu_to_le32(c->event_gen),
		      .profile_gen = cpu_to_le32(c->profile_gen),
		      .domain_id = cpu_to_le32(SLIO_DOMAIN_PREPACK)},
	        .opcode = cpu_to_le32(SLIO_CANCEL_EVENT),
	        .target = {
	                .id = cpu_to_le64(c->event_id),
	                .generation = cpu_to_le32(c->event_gen),
	                .kind = cpu_to_le16(SLIO_EVENT)}};
	int ret = slio_event_cancel_valid(rx, c);
	if (!ret)
		ret = slio_command_ready(rx);
	return ret ? ret : slio_transport_cancel(rx, &object.h, &c->ack, &c->reject);
}
/* Caller holds mutex; copyout failure retains the terminal for another WAIT. */
static long slio_event_ioctl(struct pl_io_rx *rx, unsigned int cmd, void __user *user)
{
	union {
		struct slio_mode mode;
		struct slio_event_submit submit;
		struct slio_event_wait wait;
		struct slio_event_cancel cancel;
	} u;
	size_t bytes = _IOC_SIZE(cmd);
	int ret;
	if ((cmd == SLE_IO_EVENT_SUBMIT || cmd == SLE_IO_EVENT_CANCEL) &&
	    slio_schedule_inflight(rx))
		return -EBUSY;
	if (copy_from_user(&u, user, bytes))
		return -EFAULT;
	if (cmd == SLE_IO_MODE) {
		u32 transport = readl(rx->io + SLIO_K_TRANSPORT_REVISION);
		bool retained = u.mode.mode == SLIO_IO_MODE_RETAINED ||
		                u.mode.mode == SLIO_IO_MODE_LMAC_RX ||
		                u.mode.mode == SLIO_IO_MODE_LMAC_BIDIRECTIONAL;
		if (u.mode.size != sizeof(u.mode) ||
		    memchr_inv(u.mode.reserved, 0, sizeof(u.mode.reserved)))
			return -EINVAL;
		if (!slio_transport_mode_valid(transport, u.mode.mode))
			return -EOPNOTSUPP;
		if (retained && readl(rx->io + SLIO_REG_ABI) !=
		                        (SLIO_ABI_MAJOR << 16 | SLIO_ABI_MINOR_RETAINED))
			return -EOPNOTSUPP;
		if (rx->io_bound || slio_retained_stop_bind_ok(&rx->io_retained_state->stop))
			return -EBUSY; /* an unconsumed STOP result keeps RETAINED selected */
		writel(u.mode.mode, rx->io + SLIO_K_MODE);
		if (readl(rx->io + SLIO_K_MODE) != u.mode.mode)
			return -EBUSY;
		rx->io_tx_lmac = u.mode.mode == SLIO_IO_MODE_LMAC_BIDIRECTIONAL;
		rx->io_ccm = !!(readl(rx->io + SLIO_REG_IMPLEMENTED) & (1U << SLIO_CAP_CCM_AC2));
		rx->io_rx_lmac = u.mode.mode == SLIO_IO_MODE_LMAC_RX || rx->io_tx_lmac;
		rx->io_mode = retained ? SLIO_IO_MODE_RETAINED : u.mode.mode;
		return 0;
	}
	/* An accepted EVENT or CANCEL opens identities: the caller's
	 * slio_retained_service arms the collector before the mutex is released. */
	ret = cmd == SLE_IO_EVENT_SUBMIT ? slio_event_submit(rx, &u.submit)
	      : cmd == SLE_IO_EVENT_WAIT ? slio_event_wait(rx, &u.wait)
	                                 : slio_event_cancel(rx, &u.cancel);
	if (ret && !(cmd == SLE_IO_EVENT_WAIT && u.wait.status == SLIO_UNKNOWN))
		return ret;
	if (copy_to_user(user, &u, bytes))
		return -EFAULT;
	return ret;
}

static int slio_schedule_ioctl(struct pl_io_rx *rx, void __user *user)
{
	struct slio_schedule req;
	u32 status;
	if (rx->detached || !rx->io)
		return -ENODEV;
	if (copy_from_user(&req, user, sizeof(req)))
		return -EFAULT;
	if (req.size != sizeof(req) || req.operation > SLIO_SCHEDULE_SELECT || req.slot >= 8 ||
	    (req.operation == SLIO_SCHEDULE_QUERY && req.slot) || req.status || req.reserved)
		return -EINVAL;
	status = readl(rx->io + SLIO_K_SCHEDULE_STATUS);
	if (!(status & SLIO_SCHEDULE_SUPPORTED))
		return -EOPNOTSUPP;
	if (!rx->io_bound || rx->io_mode != SLIO_IO_MODE_RETAINED ||
	    req.session_id != rx->io_session || req.epoch != rx->io_epoch ||
	    req.profile_gen != rx->io_profile_gen)
		return -ESTALE;
	if (req.operation == SLIO_SCHEDULE_SELECT) {
		if (slio_retained_quarantined(rx) || slio_retained_recovering(rx) ||
		    rx->io_retained_state->stop.inhibited)
			return -ESHUTDOWN;
		if ((status & SLIO_SCHEDULE_PENDING) ||
		    slio_retained_stop_bind_ok(&rx->io_retained_state->stop))
			return -EBUSY;
		if ((status & SLIO_SCHEDULE_BOUND) && SLIO_SCHEDULE_ACTIVE_SLOT(status) == req.slot)
			return -EALREADY;
		writel(req.slot, rx->io + SLIO_K_SCHEDULE_REQUEST);
		status = readl(rx->io + SLIO_K_SCHEDULE_STATUS);
		if (status & SLIO_SCHEDULE_REJECTED)
			return -EBUSY;
		if (SLIO_SCHEDULE_TARGET(status) != req.slot ||
		    (!(status & SLIO_SCHEDULE_PENDING) &&
		     (!(status & SLIO_SCHEDULE_BOUND) ||
		      SLIO_SCHEDULE_ACTIVE_SLOT(status) != req.slot)))
			return slio_retained_fail(rx, -EPROTO, SLIO_REASON_UNKNOWN_OWNERSHIP);
	}
	slio_schedule_observe(rx, status);
	req.status = status;
	return copy_to_user(user, &req, sizeof(req)) ? -EFAULT : 0;
}
#include "pl_io_security.h"
static long slio_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct pl_io_rx *rx = file->private_data;
	struct slio_xfer x;
	void __user *user = (void __user *)arg;
	int ret;
	if (cmd == SLE_IO_PHY_INSTANT) {
		mutex_lock(&rx->mutex);
		ret = slio_phy_instant_ioctl(rx, user);
		slio_retained_service(rx);
		mutex_unlock(&rx->mutex);
		return ret;
	}
	if (cmd == SLE_IO_SEC_CAPS || cmd == SLE_IO_SEC_OP) {
		mutex_lock(&rx->mutex);
		ret = slio_sec_ioctl(rx, cmd, user);
		slio_retained_service(rx);
		mutex_unlock(&rx->mutex);
		return ret;
	}
	if (cmd == SLE_IO_RADIO || cmd == SLE_IO_RADIO_BATCH || cmd == SLE_IO_RADIO_SLOT) {
		mutex_lock(&rx->mutex);
		ret = slio_fastlock_ioctl(rx, cmd, user);
		slio_retained_service(rx);
		mutex_unlock(&rx->mutex);
		return ret;
	}
	if (cmd == SLE_IO_DIAGNOSTIC || cmd == SLE_IO_PREPARE)
		return -EOPNOTSUPP;
	if (cmd == SLE_IO_SCHEDULE) {
		mutex_lock(&rx->mutex);
		ret = slio_schedule_ioctl(rx, user);
		slio_retained_service(rx);
		mutex_unlock(&rx->mutex);
		return ret;
	}
	if (cmd == SLE_IO_MODE || cmd == SLE_IO_EVENT_SUBMIT || cmd == SLE_IO_EVENT_WAIT ||
	    cmd == SLE_IO_EVENT_CANCEL) {
		mutex_lock(&rx->mutex);
		ret = rx->detached || !rx->io || rx->info.owner == PL_IO_QUARANTINED ? -ESHUTDOWN
		      : slio_retained_recovering(rx) ? slio_retained_recovery_admit(cmd, 0, 0)
		                                     : slio_event_ioctl(rx, cmd, user);
		slio_retained_service(rx);
		mutex_unlock(&rx->mutex);
		return ret;
	}
	if (cmd != SLE_IO_INFO && cmd != SLE_IO_EXEC && cmd != SLE_IO_FETCH && cmd != SLE_IO_STOP)
		return -ENOTTY;
	if (copy_from_user(&x, user, sizeof(x)))
		return -EFAULT;
	ret = slio_xfer_valid(&x);
	if (ret)
		return ret;
	if (!access_ok(u64_to_user_ptr(x.user_address), x.buffer_bytes))
		return -EFAULT;
	mutex_lock(&rx->mutex);
	if (x.abi_minor == SLIO_ABI_MINOR_RETAINED && rx->io_mode != SLIO_IO_MODE_RETAINED) {
		mutex_unlock(&rx->mutex);
		return -EPROTONOSUPPORT;
	}
	/* A quarantined RETAINED owner keeps retrieval, disposal, STOP and INFO. */
	ret = rx->detached || !rx->io ||
	                      (rx->info.owner == PL_IO_QUARANTINED &&
	                       !(rx->io_mode == SLIO_IO_MODE_RETAINED &&
	                         (cmd == SLE_IO_FETCH || cmd == SLE_IO_EXEC || cmd == SLE_IO_STOP ||
	                          cmd == SLE_IO_INFO)))
	              ? -ESHUTDOWN
	      : cmd == SLE_IO_INFO ? slio_info(rx, &x)
	      : cmd == SLE_IO_EXEC ? slio_exec(rx, &x)
	      : cmd == SLE_IO_FETCH && rx->io_mode == SLIO_IO_MODE_RETAINED
	              ? slio_retained_fetch(rx, &x)
	      : cmd == SLE_IO_STOP && rx->io_mode == SLIO_IO_MODE_RETAINED
	              ? slio_retained_stop(rx, &x)
	              : -EOPNOTSUPP;
	if ((!ret || ret == -EMSGSIZE) && copy_to_user(user, &x, sizeof(x)))
		ret = -EFAULT;
	slio_retained_service(rx);
	mutex_unlock(&rx->mutex);
	return ret;
}
/* RETAINED: level-triggered completion poll from the ledger, STOP and frame state
 * (slio_retained_poll_mask); never the legacy PHY_POLL mailbox and no MMIO. Read
 * without the mutex; every RETAINED mutex section ends with a wake. Outside RETAINED the
 * former default mask is unchanged. */
static __poll_t slio_poll(struct file *file, poll_table *wait)
{
	struct pl_io_rx *rx = file->private_data;
	struct slio_retained_state *m = rx->io_retained_state;
	u32 mask;
	if (READ_ONCE(rx->io_mode) != SLIO_IO_MODE_RETAINED || !m)
		return DEFAULT_POLLMASK;
	poll_wait(file, &rx->io_wait, wait);
	mask = slio_retained_poll_mask(
	        m, READ_ONCE(rx->info.owner) == PL_IO_QUARANTINED, READ_ONCE(rx->detached),
	        READ_ONCE(rx->io_retained_frame_live));
	return (mask & SLIO_RETAINED_POLL_IN ? EPOLLIN | EPOLLRDNORM : 0) |
	       (mask & SLIO_RETAINED_POLL_ERR ? EPOLLERR : 0) |
	       (mask & SLIO_RETAINED_POLL_HUP ? EPOLLHUP : 0);
}
/* Device lifetime: before any open, and before the first quarantine fence. */
static void slio_init(struct pl_io_rx *rx)
{
	init_waitqueue_head(&rx->io_wait);
	init_waitqueue_head(&rx->io_cmd_wait);
	init_waitqueue_head(&rx->io_stop_wait);
	init_waitqueue_head(&rx->io_sec_wait);
	init_waitqueue_head(&rx->io_instant_wait);
	init_waitqueue_head(&rx->io_fastlock_wait);
	init_waitqueue_head(&rx->ctrl_wait);
	spin_lock_init(&rx->io_irq_lock);
#if !defined(LINUX_VERSION_CODE) || LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
	hrtimer_setup(
	        &rx->io_collect_timer, slio_retained_collect_timer, CLOCK_MONOTONIC,
	        HRTIMER_MODE_REL);
#else
	hrtimer_init(&rx->io_collect_timer, CLOCK_MONOTONIC, HRTIMER_MODE_REL);
	rx->io_collect_timer.function = slio_retained_collect_timer;
#endif
	INIT_WORK(&rx->io_collect_work, slio_retained_collect_work);
	INIT_DELAYED_WORK(&rx->io_collect_watchdog, slio_retained_watchdog);
}

/* Called after detaching under mutex or before publishing the device nodes. */
static void slio_remove(struct pl_io_rx *rx)
{
	if (rx->io_irq_enabled)
		slio_irq_update_mask(rx, U32_MAX, 0);
	if (rx->ctrl_irq_enabled)
		pl_io_control_irq_mask(rx, 0);
	if (rx->io_irq_enabled) {
		WRITE_ONCE(io_irq, 0);
		free_irq(rx->io_irq, rx);
		rx->io_irq_enabled = false;
	}
	if (rx->ctrl_irq_enabled) {
		WRITE_ONCE(ctrl_irq, 0);
		free_irq(rx->ctrl_irq, rx);
		rx->ctrl_irq_enabled = false;
	}
	hrtimer_cancel(&rx->io_collect_timer);
	cancel_delayed_work_sync(&rx->io_collect_watchdog);
	cancel_work_sync(&rx->io_collect_work);
}
static const struct file_operations slio_fops = {
        .owner = THIS_MODULE,
        .open = slio_open,
        .release = slio_release,
        .unlocked_ioctl = slio_ioctl,
        .compat_ioctl = slio_ioctl,
        .poll = slio_poll,
};
static void slio_unmap(struct pl_io_rx *rx)
{
#ifdef __KERNEL__
	slio_dma_free(rx);
#endif
	if (rx->io_retained_state) {
		kfree(rx->io_retained_state->transport);
		kfree(rx->io_retained_state);
		rx->io_retained_state = NULL;
	}
	if (rx->io) {
		iounmap(rx->io);
		release_mem_region(rx->io_res->start, resource_size(rx->io_res));
		rx->io = NULL;
	}
}
#include "pl_io_transport.h"
static int slio_probe(struct platform_device *pdev, struct pl_io_rx *rx)
{
	u32 magic, abi, aperture, transport;
	rx->io_res = platform_get_resource_byname(pdev, IORESOURCE_MEM, "io");
	if (!rx->io_res)
		return -ENODEV;
	if (resource_size(rx->io_res) != SLIO_APERTURE) {
		dev_warn(rx->dev, "sle-io disabled: DT aperture must be 0x4000\n");
		return -ENODEV;
	}
	if (!request_mem_region(rx->io_res->start, SLIO_APERTURE, "sle-io")) {
		dev_warn(rx->dev, "sle-io disabled: resource busy\n");
		return -EBUSY;
	}
	rx->io = ioremap(rx->io_res->start, SLIO_APERTURE);
	if (!rx->io) {
		release_mem_region(rx->io_res->start, SLIO_APERTURE);
		dev_warn(rx->dev, "sle-io disabled: mapping failed\n");
		return -ENODEV;
	}
	magic = readl(rx->io + SLIO_REG_MAGIC);
	abi = readl(rx->io + SLIO_REG_ABI);
	aperture = readl(rx->io + SLIO_REG_APERTURE);
	if (magic != SLIO_MAGIC || (abi >> 16) != SLIO_ABI_MAJOR || aperture != SLIO_APERTURE) {
		dev_warn(
		        rx->dev, "sle-io disabled: magic=%08x ABI=%08x aperture=%08x\n", magic, abi,
		        aperture);
		return -ENODEV;
	}
	transport = readl(rx->io + SLIO_K_TRANSPORT_REVISION);
	rx->io_retained_transport = slio_retained_transport_valid(transport);
	if (!slio_transport_topology_valid(rx, transport)) {
		dev_warn(
		        rx->dev, "sle-io disabled: unsupported private transport %#x\n", transport);
		return -ENODEV;
	}
	if (!(readl(rx->io + SLIO_REG_IMPLEMENTED) & BIT(SLIO_CAP_DMA_OBJECTS)) ||
	    readl(rx->io + SLIO_REG_DMA_ABI) != SLIO_DMA_ABI)
		return -EPROTONOSUPPORT;
	rx->io_retained_state = kzalloc(sizeof(*rx->io_retained_state), GFP_KERNEL);
	if (!rx->io_retained_state) {
		dev_warn(rx->dev, "sle-io disabled: no RETAINED state\n");
		return -ENOMEM;
	}
	rx->io_transport_revision = transport;
	rx->io_retained_state->transport = kzalloc(sizeof(struct slio_transport_state), GFP_KERNEL);
	if (!rx->io_retained_state->transport)
		return -ENOMEM;
	rx->io_resident_capable =
	        !!(readl(rx->io + SLIO_K_SCHEDULE_STATUS) & SLIO_SCHEDULE_RESIDENT_SECURITY);
	rx->io_transport = rx->production_tx = true;
	rx->io_retained_state->collect_interval_us = SLIO_RETAINED_COLLECT_US;
	rx->io_sec_declared =
	        !!(readl(rx->io + SLIO_REG_IMPLEMENTED) & BIT(SLIO_CAP_SEC_SUBSYSTEM));
	return 0;
}
static void slio_register(struct pl_io_rx *rx)
{
	int ret;
	rx->io_misc = (struct miscdevice){
	        .minor = MISC_DYNAMIC_MINOR,
	        .name = "sle-io",
	        .mode = 0600,
	        .fops = &slio_fops,
	        .parent = rx->dev};
	ret = misc_register(&rx->io_misc);
	if (ret) {
		dev_warn(rx->dev, "sle-io misc_register=%d\n", ret);
		if (!rx->io_transport)
			slio_unmap(rx);
	} else
		rx->io_registered = true;
}
