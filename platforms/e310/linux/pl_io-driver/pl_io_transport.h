/* SPDX-License-Identifier: GPL-2.0-only */
/* Compact PL transport. Public objects and the retained ledger keep their full identities. */
#define SLIO_WIRE_CONTEXT 0x32434c53U
#define SLIO_WIRE_FRAME 0x32464c53U
#define SLIO_WIRE_EVENT 0x32454c53U
#define SLIO_WIRE_CONTROL 0x324b4c53U
#define SLIO_WIRE_TIME 0x32544c53U
#define SLIO_WIRE_RX_FRAME 0x32584c53U

enum slio_transport_op {
	SLIO_WIRE_RELEASE_CONTEXT = 1,
	SLIO_WIRE_RELEASE_FRAME,
	SLIO_WIRE_CANCEL_EVENT,
};
struct slio_transport_event {
	struct slio_event event;
	struct slio_ref security_ref;
	struct slio_retained_app_bundle *bundle;
	u16 tag, offer, lookahead;
	u8 frame_link;
	u64 base, now;
	bool taken;
	u64 peer_header, peer_body;
	u32 peer_info;
};
struct slio_transport_ring_identity {
	u16 seq;
	u64 id;
};
struct slio_transport_frames {
	u64 frame_id64[2];
	u32 frame_gen[2];
	u16 frame_tag16[2];
	u8 frame_bank_next;
};
struct slio_transport_state {
	u64 ctx_id64[8], conn_id64[8];
	u32 ctx_gen[8];
	u16 ctx_tag16[8], conn_tag16[8];
	struct slio_transport_frames frames[8];
	u16 next_frame, next_event;
	struct slio_transport_event events[64];
	struct slio_transport_ring_identity results[64];
	u64 last_time64, last_base64, last_epoch64;
	u64 last_command;
	u16 last_command_seq;
	/* The radio fence can drop the mutex while STOP is in flight. */
	u64 stop_time, stop_command;
	u16 stop_command_seq;
	bool transport_failed;
};

#ifdef __KERNEL__
#include "pl_io_dma.h"
#endif

static bool slio_transport_topology_valid(const struct pl_io_rx *rx, u32 revision)
{
	return revision == SLIO_TRANSPORT_ID && rx->production_rx && rx->io_requires_transport;
}

static u64 slio_transport_reconstruct64(u64 ref64, u32 t32)
{
	return ref64 + (s64)(s32)(t32 - (u32)ref64);
}
static u64 slio_transport_absolute(const struct slio_transport_event *event, u32 sample)
{
	return event->base +
	       slio_transport_reconstruct64(
	               event->now >= event->base ? event->now - event->base : 0, sample);
}
static void slio_transport_reply_status(struct pl_io_rx *rx, struct pl_io_phy_reply_status *out)
{
	u32 tail = readl(rx->io + SLIO_K_SELF_MASK_TAIL);
	*out = (struct pl_io_phy_reply_status){
	        .version = PL_IO_PHY_REPLY_VERSION,
	        .flags = PL_IO_PHY_REPLY_MASK_ABSOLUTE |
		         (tail == U32_MAX ? PL_IO_PHY_REPLY_TAIL_UNKNOWN : 0),
	        .reserved = tail};
}
static int
slio_transport_time_decode(struct slio_transport_state *v, const __le32 *w, struct slio_time *time)
{
	if (le32_to_cpu(w[0]) != SLIO_WIRE_TIME)
		return -EPROTO;
	v->last_time64 = slio_retained_words64(w + 1);
	v->last_base64 = slio_retained_words64(w + 3);
	v->last_epoch64 = slio_retained_words64(w + 5);
	*time = (struct slio_time){
	        .h = {.epoch = cpu_to_le64(v->last_epoch64),
		      .domain_id = cpu_to_le32(SLIO_DOMAIN_PREPACK)},
	        .now_sample = cpu_to_le64(v->last_time64),
	        .epoch_base = cpu_to_le64(v->last_base64),
	        .valid_flags =
	                cpu_to_le32((le32_to_cpu(w[7]) & 1) | ((le32_to_cpu(w[7]) & 4) >> 1)),
	        .observation_id = cpu_to_le32(SLIO_OBSERVATION_PREPACK)};
	return 0;
}
static int slio_transport_time(struct pl_io_rx *rx, struct slio_time *time, u32 *drops)
{
	__le32 w[10];
	u32 token;
	if (rx->dma_active) {
		int ret = slio_dma_submit(rx, SLIO_DMA_OP_TIME, NULL, 0, NULL, 0, 10000);
		if (ret)
			return ret;
		memcpy(w, rx->dma_time_words, sizeof(w));
		goto decode;
	}
	if (rx->io_bound)
		return -ESHUTDOWN;
	token = max(readl(rx->io + SLIO_REG_TIME_ACK), rx->io_token);
	if (token == U32_MAX)
		return -EOVERFLOW;
	if (readl(rx->io + SLIO_REG_STATUS) & 2)
		return -EBUSY;
	rx->io_token = ++token;
	slio_irq_issue(rx, SLIO_IRQ_TIME_DONE, SLIO_REG_TIME_REQUEST, token);
	if (slio_wait_short(rx, SLIO_IRQ_TIME_DONE, SLIO_REG_TIME_ACK, token, 10000))
		return slio_dma_fail(rx, -ETIMEDOUT);
	slio_read_words(rx, SLIO_K_TIME_WORDS, w, sizeof(w));
decode:
	if (drops)
		*drops = le32_to_cpu(w[8]);
	if (slio_transport_time_decode(rx->io_retained_state->transport, w, time))
		return slio_unknown(rx, -EPROTO);
	time->h.profile_gen = cpu_to_le32(rx->io_bound ? rx->io_profile_gen : 0);
	return 0;
}
static int slio_transport_bind(struct pl_io_rx *rx, const struct slio_control *c, u64 *epoch)
{
	struct slio_transport_state *v = rx->io_retained_state->transport;
	struct slio_time t;
	unsigned int i;
	int ret;
	if (rx->io_mode != SLIO_IO_MODE_RETAINED)
		return -EOPNOTSUPP;
	if ((readl(rx->io + SLIO_REG_STATUS) & 31) || (readl(rx->io + SLIO_K_EVENT_STATE) & 11))
		return -EBUSY;
	memset(v, 0, sizeof(*v));
	for (i = 0; i < 8; i++)
		v->ctx_tag16[i] = v->conn_tag16[i] = i + 1;
	ret = slio_transport_time(rx, &t, NULL);
	if (ret)
		return ret;
	*epoch = v->last_epoch64;
	if (!*epoch || (le32_to_cpu(t.valid_flags) & 3) != 3)
		return -EPIPE;
	return le64_to_cpu(c->h.epoch) == *epoch ? 0 : -ESTALE;
}

/* Positive returns are definitive PL rejection codes. Negative returns are
 * local errors or ambiguous transport completion, never a rejection voucher. */
static int slio_transport_command(
        struct pl_io_rx *rx, const u32 *header, unsigned int words, const __le32 *payload,
        u32 payload_bytes)
{
	int ret = slio_dma_submit(
	        rx, SLIO_DMA_OP_CMD, header, words, payload, payload_bytes, SLIO_WAIT_US);
	return ret ?: (int)rx->dma_ack_code;
}
static int slio_transport_control(struct pl_io_rx *rx, u32 op, u32 tag)
{
	u32 w[] = {SLIO_WIRE_CONTROL, op, tag, 0};
	return slio_transport_command(rx, w, ARRAY_SIZE(w), NULL, 0);
}
static int slio_transport_errno(int code)
{
	static const int errors[] = {0,          -EINVAL,    -ESTALE, -EBUSY, -EOPNOTSUPP,
	                             -EOVERFLOW, -ESHUTDOWN, -EAGAIN, -EPROTO};
	return code < 0 ? code : errors[code];
}
static void slio_transport_forget_link(struct pl_io_rx *rx, u32 slot)
{
	struct slio_transport_state *v = rx->io_retained_state->transport;

	/* Keep the fixed per-slot wire tags and session-wide allocation watermarks. */
	v->ctx_id64[slot] = 0;
	v->ctx_gen[slot] = 0;
	v->conn_id64[slot] = 0;
	memset(&v->frames[slot], 0, sizeof(v->frames[slot]));
}

static int slio_transport_end(struct pl_io_rx *rx)
{
	u32 token = max(rx->io_command_token, readl(rx->io + SLIO_REG_ACK)), code;
	int ret;

	if (token == U32_MAX)
		return -EOVERFLOW;
	if ((readl(rx->io + SLIO_REG_STATUS) & (BIT(1) | BIT(4))) || slio_schedule_inflight(rx))
		return -EBUSY;
	ret = slio_dma_stop(rx, false);
	if (ret)
		return ret;
	/* A matching END token and completed scrub are both required before
	 * releasing the coherent allocation or accepting another binding. */
	rx->io_command_token = ++token;
	slio_irq_issue(rx, SLIO_IRQ_CMD_DONE, SLIO_K_END_SESSION, token);
	if (slio_wait_short(rx, SLIO_IRQ_CMD_DONE, SLIO_REG_ACK, token, SLIO_WAIT_US))
		return slio_dma_fail(rx, -ETIMEDOUT);
	code = readl(rx->io + SLIO_REG_CODE);
	if (code > 8)
		return slio_dma_fail(rx, -EPROTO);
	if (code)
		return slio_dma_fail(rx, slio_transport_errno(code));
	if (readl(rx->io + SLIO_K_BOUND) || readl(rx->io + SLIO_K_CLEAR_DONE) != 1)
		return slio_dma_fail(rx, -EIO);
	rx->dma_stop_proven = true;
	return 0;
}
static u32
slio_transport_reject(int code, const struct slio_header *h, u32 reason, struct slio_reject *r)
{
	static const u8 reasons[] = {
	        0,
	        SLIO_REASON_BAD_ENCODING,
	        SLIO_REASON_STALE_ID,
	        SLIO_REASON_NOT_READY,
	        SLIO_REASON_UNSUPPORTED,
	        SLIO_REASON_NO_CREDIT,
	        SLIO_REASON_STOPPED,
	        SLIO_REASON_NO_CREDIT,
	        SLIO_REASON_BAD_ENCODING};
	static const u8 acks[] = {
	        0,
	        SLIO_ACK_BAD_ENCODING,
	        SLIO_ACK_BAD_IDENTITY,
	        SLIO_ACK_BUSY,
	        SLIO_ACK_UNSUPPORTED,
	        SLIO_ACK_BUSY,
	        SLIO_ACK_QUARANTINED,
	        SLIO_ACK_BUSY,
	        SLIO_ACK_BAD_ENCODING};
	*r = (struct slio_reject){
	        .session_id = h->session_id,
	        .command_id = h->command_id,
	        .parsed_mask = cpu_to_le32(3),
	        .reason = cpu_to_le32(reason ?: reasons[code])};
	return reason == SLIO_REASON_SUBMIT_LATE ? SLIO_ACK_LATE : acks[code];
}
static void slio_transport_context_encode(
        u32 w[8], const struct slio_context *c, u32 slot, const struct slio_transport_state *v)
{
	w[0] = SLIO_WIRE_CONTEXT;
	w[1] = slot | ((c->rx_crc == SLIO_CRC32) << 3) | ((c->tx_crc == SLIO_CRC32) << 4) |
	       (c->initial_sn << 5) | (c->initial_nesn << 6) |
	       ((le32_to_cpu(c->context_flags) == SLIO_PRESERVE_LINK_STATE) << 7) |
	       (!!c->security_ref.id << 8) | (!!v->conn_id64[slot] << 9);
	w[2] = v->conn_tag16[slot] | ((u32)le16_to_cpu(c->max_rx_wire) << 16);
	w[3] = le32_to_cpu(c->rx_lid);
	w[4] = le32_to_cpu(c->rx_crc_init);
	w[5] = le32_to_cpu(c->slot_samples) | (le32_to_cpu(c->ifs_samples) << 16);
	w[6] = (u32)le16_to_cpu(c->max_tx_wire) << 16;
	w[7] = v->ctx_tag16[slot] | (1U << 16);
}
static void
slio_transport_frame_encode(u32 w[4], const struct slio_frame *f, u32 bank, u16 tag, bool crc32)
{
	u32 n = le32_to_cpu(f->data_bytes), packet = le16_to_cpu(f->packet_class),
	    a1 = le32_to_cpu(f->a1_type);
	bool empty = packet == SLIO_EMPTY_A2;
	w[0] = SLIO_WIRE_FRAME;
	w[1] = bank | (crc32 << 2) | (packet << 4);
	w[2] = tag | (n << 16);
	if (packet == SLIO_A1) {
		/* Access TX uses the A1 header with the connect flag clear. */
		w[3] = (n << 12) | (((a1 >> 8) & 7) << 3) | (a1 & 7);
	} else {
		w[1] |= BIT(1) | (empty << 3);
		w[3] = empty ? 4 : (n << 9) | (packet == SLIO_LL_DATA ? 3 : 0);
	}
}
static void slio_transport_accepted(struct pl_io_rx *rx, const struct slio_header *h)
{
	struct slio_transport_state *v = rx->io_retained_state->transport;
	v->last_command = le64_to_cpu(h->command_id);
	v->last_command_seq = (u16)rx->io_command_token;
}
static int slio_transport_ordinary_complete(
        struct pl_io_rx *rx, const struct slio_header *h, u32 token, int code)
{
	struct slio_retained_ledger *l = &rx->io_retained_state->ledger;
	struct slio_result r = {
	        .h = *h,
	        .result_id = cpu_to_le64(rx->io_retained_command_id),
	        .context_ref = rx->io_retained_command_context,
	        .result_kind = cpu_to_le16(SLIO_RESULT_COMMAND)};
	int ret = slio_retained_result_admission(l, rx->io_retained_command_id, token, !code);
	if (ret)
		return slio_unknown(rx, ret);
	if (code) {
		rx->io_retained_command_pending = false;
		return 0;
	}
	slio_retained_header(&r.h, SLIO_RESULT, sizeof(r));
	ret = slio_retained_result_settle(l, &r, token);
	return ret == 1 ? 0 : slio_unknown(rx, -EPROTO);
}
static u16 slio_transport_next_tag(u16 last)
{
	return last == 0xffff ? 1 : last + 1;
}
static int
slio_transport_exec(struct pl_io_rx *rx, const struct slio_header *h, struct slio_xfer *x)
{
	struct slio_transport_state *v = rx->io_retained_state->transport;
	const struct slio_context *c = (const void *)h;
	const struct slio_frame *f = (const void *)h;
	const struct slio_control *ctl = (const void *)h;
	u16 kind = le16_to_cpu(h->kind), tag = 0;
	u64 id = le64_to_cpu(h->object_id);
	unsigned int slot = rx->io_resident_capable && rx->io_tx_lmac
	                            ? rx->io_active_link
	                            : SLIO_SCHEDULE_ACTIVE_SLOT(
	                                      readl(rx->io + SLIO_K_SCHEDULE_STATUS)),
	             bank;
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	struct slio_transport_frames *frames = &v->frames[rx->io_active_link];
	u32 token, w[10];
	struct slio_time time;
	int code, ret;
	bool mismatch = false;
	if (kind == SLIO_SECURITY)
		return -EOPNOTSUPP;
	ret = slio_transport_time(rx, &time, NULL);
	if (ret)
		return ret;
	if (v->last_epoch64 != rx->io_epoch)
		return slio_unknown(rx, -ESTALE);
	token = max(rx->io_command_token, readl(rx->io + SLIO_REG_ACK)) + 1;
	if (!token)
		return -EOVERFLOW;
	if (kind != SLIO_CONTROL) {
		ret = slio_retained_ordinary_reserve(rx, h, token);
		if (ret)
			return ret;
	}
	if (kind == SLIO_CONTEXT) {
		mismatch =
		        v->conn_id64[slot] && v->conn_id64[slot] != le64_to_cpu(c->connection_id);
		slio_transport_context_encode(w, c, slot, v);
		if (mismatch || link->slots[0].sealed)
			code = mismatch ? 1 : 3;
		else if (c->rx_lid != c->tx_lid || c->rx_crc_init != c->tx_crc_init)
			code = 4;
		else if (le32_to_cpu(h->bytes) == sizeof(struct slio_context_resume)) {
			const struct slio_context_resume *resume = (const void *)h;
			u64 rx_seed = le64_to_cpu(resume->rx_counter);
			u64 tx_seed = le64_to_cpu(resume->tx_counter);

			w[6] |= ((rx_seed >> 32) << 7) | (tx_seed >> 32);
			w[8] = lower_32_bits(rx_seed);
			w[9] = lower_32_bits(tx_seed);
			code = slio_transport_command(rx, w, 10, NULL, 0);
		} else
			code = slio_transport_command(rx, w, 8, NULL, 0);
		if (!code) {
			v->ctx_id64[slot] = id;
			v->ctx_gen[slot] = le32_to_cpu(h->object_gen);
			v->conn_id64[slot] = le64_to_cpu(c->connection_id);
		}
	} else if (kind == SLIO_FRAME) {
		bank = frames->frame_bank_next;
		if (frames->frame_id64[bank])
			bank ^= 1;
		if (frames->frame_id64[bank])
			code = 3;
		else {
			tag = slio_transport_next_tag(v->next_frame);
			if (tag == frames->frame_tag16[bank ^ 1])
				tag = slio_transport_next_tag(tag);
			slio_transport_frame_encode(
			        w, f, bank, tag, link->context.tx_crc == SLIO_CRC32);
			if (rx->io_resident_session) {
				w[1] |= slot << 8;
				w[4] = le32_to_cpu(h->object_gen);
			}
			code = slio_transport_command(
			        rx, w, rx->io_resident_session ? 5 : 4, (const __le32 *)(f + 1),
			        ALIGN(le32_to_cpu(f->data_bytes), 4));
			if (!code) {
				frames->frame_id64[bank] = id;
				frames->frame_gen[bank] = le32_to_cpu(h->object_gen);
				v->next_frame = frames->frame_tag16[bank] = tag;
				frames->frame_bank_next = bank ^ 1;
			}
		}
	} else if (le16_to_cpu(ctl->target.kind) == SLIO_CONTEXT) {
		if (v->ctx_id64[slot] != id || v->ctx_gen[slot] != le32_to_cpu(h->object_gen))
			return -ESTALE;
		code = slio_transport_control(
		        rx, SLIO_WIRE_RELEASE_CONTEXT | (slot << 8), v->ctx_tag16[slot]);
		if (!code) {
			v->ctx_id64[slot] = 0;
			/* A staged SECURITY owns the identity until the replacement CONTEXT. */
			if (!link->security_ref.id)
				v->conn_id64[slot] = 0;
			if (link->context.security_ref.id &&
			    link->context.h.object_id == h->object_id &&
			    link->context.h.object_gen == h->object_gen) {
				if (rx->io_resident_session) {
					memset(frames, 0, sizeof(*frames));
					link->slots[1].sealed = link->slots[2].sealed = false;
					v->conn_id64[slot] = 0;
				}
				link->security_ref = (struct slio_ref){};
				link->security_connection = 0;
				memset(&link->context.security_ref, 0,
				       sizeof(link->context.security_ref));
			}
		}
	} else {
		bank = frames->frame_id64[0] == id ? 0 : 1;
		if (frames->frame_id64[bank] != id ||
		    frames->frame_gen[bank] != le32_to_cpu(h->object_gen))
			return -ESTALE;
		code = slio_transport_control(
		        rx, SLIO_WIRE_RELEASE_FRAME | (slot << 8) | (bank << 11),
		        frames->frame_tag16[bank]);
		if (!code)
			frames->frame_id64[bank] = frames->frame_tag16[bank] = 0;
	}
	if (code < 0)
		return code;
	if (kind != SLIO_CONTROL) {
		ret = slio_transport_ordinary_complete(rx, h, token, code);
		if (ret)
			return ret;
	}
	if (code) {
		slio_transport_reject(code, h, 0, &rx->io_reject);
		if (mismatch)
			rx->io_reject.error_offset =
			        cpu_to_le32(offsetof(struct slio_context, connection_id));
		x->returned_bytes = sizeof(rx->io_reject);
		return copy_to_user(
		               u64_to_user_ptr(x->user_address), &rx->io_reject,
		               sizeof(rx->io_reject))
		               ? -EFAULT
			       : 0;
	}
	slio_transport_accepted(rx, h);
	return 0;
}

static u16
slio_transport_frame_tag(const struct slio_transport_frames *frames, const struct slio_ref *ref)
{
	unsigned int i;
	for (i = 0; ref->id && i < 2; i++)
		if (frames->frame_id64[i] == le64_to_cpu(ref->id) &&
		    frames->frame_gen[i] == le32_to_cpu(ref->generation))
			return frames->frame_tag16[i];
	return 0;
}
static void slio_transport_event_encode(
        u32 w[10], const struct slio_transport_event *ev, const struct slio_event_metadata *m,
        const struct slio_context *c, u32 slot)
{
	const struct slio_event *e = &ev->event;
	u32 action = le16_to_cpu(e->action);
	w[0] = SLIO_WIRE_EVENT;
	w[1] = slot | (action << 3) | ((!!(m->flags & SLIO_REPLY_E)) << 6) |
	       ((!!(m->flags & SLIO_REPLY_PEER_NESN)) << 7) | ((c->rx_crc == SLIO_CRC32) << 8) |
	       (!!ev->offer << 10) | (!!ev->lookahead << 11) | (!!c->slot_samples << 12) |
	       ((le16_to_cpu(e->radio_mode) == SLIO_FASTLOCK_MODE) << 13) | ((u32)ev->tag << 16);
	w[2] = le16_to_cpu(e->rx_seed) | ((u32)le16_to_cpu(e->tx_seed) << 16);
	w[3] = ev->offer | ((u32)ev->lookahead << 16);
	w[4] = le64_to_cpu(e->rx_open_sample);
	w[5] = le64_to_cpu(e->rx_close_sample);
	w[6] = action == SLIO_RX_THEN_REPLY ? (u32)m->comp : (u32)le64_to_cpu(e->tx_target_sample);
	w[7] = le64_to_cpu(e->submit_by_sample);
	w[8] = le64_to_cpu(e->event_end_sample);
	w[9] = le32_to_cpu(e->guard_samples) | (m->pre << 16);
}
static int slio_transport_event_window(struct pl_io_rx *rx, const struct slio_event *e)
{
	struct slio_time t;
	u64 end = le64_to_cpu(e->event_end_sample), submit = le64_to_cpu(e->submit_by_sample), now;
	int ret = slio_transport_time(rx, &t, NULL);
	if (ret)
		return ret;
	if (le64_to_cpu(t.h.epoch) != rx->io_epoch ||
	    (le32_to_cpu(t.valid_flags) & SLIO_TIME_SAMPLE) == 0)
		return -EPIPE;
	now = le64_to_cpu(t.now_sample);
	if (le32_to_cpu(e->guard_samples) > 0xffff || submit > end || end - submit > 0x7fffffff ||
	    (end > now && end - now > 0x7fffffff) || (now > submit && now - submit > 0x7fffffff))
		return -ERANGE;
	return 0;
}
static int slio_transport_event_submit(struct pl_io_rx *rx, struct slio_event_submit *s)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_transport_state *v = m->transport;
	u16 tag = slio_transport_next_tag(v->next_event);
	struct slio_transport_event *ev = &v->events[tag % ARRAY_SIZE(v->events)];
	struct slio_link *link = &rx->io_links[rx->io_active_link];
	u32 w[10],
	        slot = rx->io_resident_capable && rx->io_tx_lmac
		               ? rx->io_active_link
		               : SLIO_SCHEDULE_ACTIVE_SLOT(readl(rx->io + SLIO_K_SCHEDULE_STATUS));
	int code;
	*ev = (struct slio_transport_event){
	        .event = s->event,
	        .frame_link = rx->io_active_link,
	        .security_ref = link->context.security_ref,
	        .bundle = &m->app.bundles[m->app.active - 1],
	        .tag = tag,
	        .base = v->last_base64,
	        .now = v->last_time64,
	        .offer = slio_transport_frame_tag(
	                &v->frames[rx->io_active_link], &s->event.tx_offer_ref),
	        .lookahead = slio_transport_frame_tag(
	                &v->frames[rx->io_active_link], &s->event.lookahead_offer_ref)};
	rx->io_command = le64_to_cpu(s->event.h.command_id);
	slio_transport_event_encode(w, ev, &s->metadata, &link->context, slot);
	if (v->ctx_id64[slot] != le64_to_cpu(s->event.context_ref.id) ||
	    v->ctx_gen[slot] != le32_to_cpu(s->event.context_ref.generation) ||
	    (!!s->event.tx_offer_ref.id != !!ev->offer) ||
	    (!!s->event.lookahead_offer_ref.id != !!ev->lookahead)) {
		s->ack = slio_transport_reject(2, &s->event.h, 0, &s->reject);
		return 0;
	}
	code = slio_transport_command(rx, w, ARRAY_SIZE(w), NULL, 0);
	if (code < 0)
		return code;
	if (code)
		s->ack = slio_transport_reject(code, &s->event.h, rx->dma_ack_reason, &s->reject);
	else {
		v->next_event = tag;
		slio_transport_accepted(rx, &s->event.h);
	}
	return 0;
}
static int slio_transport_cancel(
        struct pl_io_rx *rx, const struct slio_header *h, u32 *ack, struct slio_reject *reject)
{
	struct slio_transport_state *v = rx->io_retained_state->transport;
	u32 token = max(rx->io_command_token, readl(rx->io + SLIO_REG_ACK)) + 1;
	int ret = slio_retained_ordinary_reserve(rx, h, token), code;
	if (ret)
		return ret;
	code = slio_transport_control(rx, SLIO_WIRE_CANCEL_EVENT, v->next_event);
	if (code < 0)
		return code;
	ret = slio_transport_ordinary_complete(rx, h, token, code);
	if (code)
		*ack = slio_transport_reject(code, h, rx->dma_ack_reason, reject);
	else
		slio_transport_accepted(rx, h);
	return ret;
}
static int
slio_transport_frame_ref(const struct slio_transport_frames *frames, u16 tag, struct slio_ref *out)
{
	unsigned int i;
	for (i = 0; tag && i < 2; i++)
		if (frames->frame_tag16[i] == tag && frames->frame_id64[i]) {
			*out = (struct slio_ref){
			        .id = cpu_to_le64(frames->frame_id64[i]),
			        .generation = cpu_to_le32(frames->frame_gen[i]),
			        .kind = cpu_to_le16(SLIO_FRAME)};
			return 0;
		}
	return -EPROTO;
}
static int slio_transport_result_decode(
        const struct slio_transport_state *v, const struct slio_transport_event *ev, const u32 w[8],
        const u32 counters[3], struct slio_result *out)
{
	u32 kind = (w[0] >> 26) & 3, flags = w[0] >> 28, slot = w[6] >> 31;
	struct slio_retained_facts f = {
	        .identity = ev->event.h,
	        .context_ref = ev->event.context_ref,
	        .result_id = ev->bundle->ids[kind == 1 ? 1 + slot : 0],
	        .status = (w[0] >> 16) & 15,
	        .reason = (w[0] >> 20) & 63};
	if (!kind) {
		f.result_kind = SLIO_RESULT_EVENT;
		f.valid_flags = SLIO_VALID_ACCEPTED | ((flags & 2) ? SLIO_VALID_PREPARED : 0) |
		                ((flags & 4) ? SLIO_VALID_SLACK : 0) |
		                ((flags & 8) ? SLIO_VALID_FIRST | SLIO_VALID_LAST : 0);
		f.accepted_sample = slio_transport_reconstruct64(ev->now, w[1]);
		f.prepared_sample = slio_transport_reconstruct64(ev->now, w[2]);
		f.first_sample = slio_transport_reconstruct64(ev->now, w[3]);
		f.last_sample = slio_transport_reconstruct64(ev->now, w[4]);
		f.prepare_slack_samples = (s32)w[6];
		if ((flags & 8) &&
		    (f.last_sample < f.first_sample ||
		     slio_transport_frame_ref(
		             &v->frames[ev->frame_link], (u16)w[5], &f.selected_tx_ref)))
			return -EPROTO;
	} else if (kind == 1) {
		f.result_kind = SLIO_RESULT_RX;
		f.rx_owner = (flags & 2) || f.reason == SLIO_REASON_DUPLICATE;
		f.tx_owner = flags & 4;
		f.crc_state = (u8)(w[7] >> 16);
		f.link_bits = (w[7] >> 24) & 15;
		f.mic_state = w[7] >> 28;
		if (!!(counters[2] & (1U << 31)) != !!(ev->security_ref.id && !slot && (flags & 2)))
			return -EPROTO;
		if (counters[2] & (1U << 31)) {
			f.valid_flags |= SLIO_VALID_COUNTERS;
			f.rx_counter = counters[0] | (u64)(counters[2] & 0xff) << 32;
			f.tx_counter = counters[1] | (u64)((counters[2] >> 8) & 0xff) << 32;
		}
		if (flags & 2) {
			f.valid_flags |= SLIO_VALID_LINK_STATE;
			f.link_state_seq = w[3] | ((u64)w[4] << 32);
		}
		if (f.tx_owner)
			f.valid_flags |= SLIO_VALID_HEADER_ANCHOR;
		if ((flags & 1) || ((flags & 2) && (f.link_bits & SLIO_LINK_DUPLICATE)))
			f.valid_flags |= SLIO_VALID_BODY_ANCHOR;
		f.header_anchor = slio_transport_absolute(ev, w[1]);
		f.body_anchor = slio_transport_absolute(ev, w[2]);
		if (flags & 1) {
			if (f.status != SLIO_OK)
				return -EPROTO;
			f.rx_frame_ref = ev->bundle->frames[slot];
			f.actual_length = (w[6] >> 20) & 0x7ff;
		}
		if (flags & 8) {
			if (!f.tx_owner ||
			    slio_transport_frame_ref(
			            &v->frames[ev->frame_link], w[5] >> 16, &f.acked_tx_ref))
				return -EPROTO;
			f.peer_ack = SLIO_PEER_ACK_CONFIRMED;
		}
	} else
		return -EPROTO;
	return slio_retained_result_encode(out, &f);
}
static int slio_transport_frame_decode(
        struct slio_frame *f, const struct slio_transport_event *ev, const u32 w[4], u32 bytes,
        u32 info_length_slot)
{
	u32 n = w[1] & 0x7ff, slot = (w[1] >> 13) & 1, storage = ALIGN(n, 8), info = w[3] & 0xfffff;
	bool connect = w[1] & (1U << 11);
	bool protected_peer = ev->security_ref.id && !slot;
	u32 wire_bytes = n + (protected_peer && n ? 4 : 0);
	if (protected_peer && (!connect || (info >> 9) != wire_bytes))
		return -EPROTO;
	if (w[0] != SLIO_WIRE_RX_FRAME || (w[1] >> 14) || bytes != 16 + ALIGN(n, 4) ||
	    slot != (info_length_slot >> 31) || n != ((info_length_slot >> 20) & 0x7ff) ||
	    info != (info_length_slot & 0xfffff))
		return -EPROTO;
	*f = (struct slio_frame){
	        .h = ev->event.h,
	        .context_ref = ev->event.context_ref,
	        .security_ref = !slot ? ev->security_ref : (struct slio_ref){},
	        .data_offset = cpu_to_le32(sizeof(*f)),
	        .data_bytes = cpu_to_le32(n),
	        .wire_bytes = cpu_to_le32(wire_bytes),
	        .storage_bytes = cpu_to_le32(storage),
	        .direction = cpu_to_le16(SLIO_RX),
	        .packet_class = cpu_to_le16(
	                !connect     ? SLIO_A1
			: !n         ? SLIO_EMPTY_A2
			: (info & 3) ? SLIO_LL_DATA
			             : SLIO_LL_CONTROL),
	        .representation = cpu_to_le32(
	                protected_peer && n ? SLIO_RX_AUTHENTICATED : SLIO_RX_UNENCRYPTED),
	        .raw_phy_info = cpu_to_le32(info),
	        .a1_type = cpu_to_le32(connect ? 0 : (((info >> 3) & 7) << 8) | (info & 7)),
	        .segment_id = cpu_to_le64(w[3] >> 20),
	        .observation_id = cpu_to_le32(SLIO_OBSERVATION_RX_FRAME),
	        .time_valid = cpu_to_le32(SLIO_FRAME_FIRST_VALID | SLIO_FRAME_SEGMENT_VALID),
	        .rx_first_sample = cpu_to_le64(slio_transport_absolute(ev, w[2]))};
	f->h.object_id = ev->bundle->frames[slot].id;
	f->h.object_gen = ev->bundle->frames[slot].generation;
	slio_retained_header(&f->h, SLIO_FRAME, sizeof(*f) + storage);
	return 0;
}
static int slio_transport_copy_frame(
        struct pl_io_rx *rx, struct slio_transport_event *ev, const u32 words[8], const __le32 *cq)
{
	struct slio_retained_app_bundle *b = ev->bundle;
	u32 slot = words[6] >> 31, w[4], n;
	struct slio_frame *f = (struct slio_frame *)b->payload[slot];
	u32 meta = le32_to_cpu(cq[2]);
	u32 pool_slot = (meta & SLIO_DMA_CQ_RX_SLOT) >> 24;

	w[0] = SLIO_WIRE_RX_FRAME;
	w[1] = meta & SLIO_DMA_CQ_RX_HEADER;
	w[2] = le32_to_cpu(cq[6]);
	w[3] = le32_to_cpu(cq[3]);
	n = w[1] & 0x7ff;
	if (slio_transport_frame_decode(f, ev, w, sizeof(w) + ALIGN(n, 4), words[6]))
		return -EPROTO;
	memcpy(f + 1, rx->dma_cpu + SLIO_DMA_RX_OFFSET + pool_slot * SLIO_DMA_PAYLOAD_BYTES,
	       ALIGN(n, 4));
	memset((u8 *)(f + 1) + n, 0, ALIGN(n, 8) - n);
	b->frame_bytes[slot] = le32_to_cpu(f->h.bytes);
	b->frame_valid |= 1U << slot;
	return 0;
}
static int slio_transport_fetch(struct pl_io_rx *rx, const __le32 *cq)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_transport_state *v = m->transport;
	struct slio_retained_app_bundle *b = NULL;
	struct slio_transport_event *ev;
	struct slio_result r = {};
	const struct slio_result *shown;
	u32 w[8], counters[3], i, kind, index = 0;
	u16 seq, tag;
	struct slio_transport_ring_identity *mapping;
	u32 meta = le32_to_cpu(cq[2]);
	bool frame = meta & SLIO_DMA_CQ_RX_VALID;

	for (i = 0; i < ARRAY_SIZE(w); i++)
		w[i] = le32_to_cpu(cq[4 + i]);
	tag = (u16)w[0];
	seq = (u16)w[7];
	kind = (w[0] >> 26) & 3;
	if (!seq || le32_to_cpu(cq[1]) != seq || kind > 2 ||
	    le32_to_cpu(cq[0]) != kind + SLIO_DMA_CQ_EVENT_RESULT || (kind != 1 && meta) ||
	    (kind == 1 &&
	     (frame != !!(w[0] & BIT(28)) ||
	      (meta & ~(SLIO_DMA_CQ_RX_VALID | SLIO_DMA_CQ_RX_SLOT | SLIO_DMA_CQ_RX_HEADER)))) ||
	    (frame &&
	     ((meta & SLIO_DMA_CQ_RX_SLOT) >> 24) != (rx->dma_rx_tail & (SLIO_DMA_POOL_DEPTH - 1))))
		return -EPROTO;
	for (i = 0; i < ARRAY_SIZE(counters); i++)
		counters[i] = le32_to_cpu(cq[12 + i]);
	mapping = &v->results[seq % ARRAY_SIZE(v->results)];
	if (kind == 2) {
		r.h = m->ledger.results[SLIO_RETAINED_FAULT_SLOT].identity;
		r.result_id = cpu_to_le64(1);
		r.result_kind = cpu_to_le16(SLIO_RESULT_FAULT);
		r.status = cpu_to_le16((w[0] >> 16) & 15);
		r.reason = cpu_to_le32((w[0] >> 20) & 63);
		if ((w[0] >> 28) || !slio_retained_fault_valid(
		                            &r, rx->io_session, rx->io_epoch, rx->io_profile_gen))
			return -EPROTO;
	} else {
		ev = &v->events[tag % ARRAY_SIZE(v->events)];
		if (!tag || tag != ev->tag || !m->app.active ||
		    ev->bundle != &m->app.bundles[m->app.active - 1] ||
		    ev->event.h.object_id != ev->bundle->identity.object_id)
			return -EPROTO;
		b = ev->bundle;
		index = kind == 1 ? 1 + (w[6] >> 31) : 0;
		{
			struct slio_retained_result_entry *e =
			        slio_retained_result_find(&m->ledger, b->ids[index]);
			if (!e || !e->accepted)
				return -EPROTO;
		}
		if (!b->ids[index] || slio_transport_result_decode(v, ev, w, counters, &r) ||
		    slio_retained_pl_result(rx, &r, sizeof(r), b->ids[index]) < 0)
			return -EPROTO;
		if (mapping->seq == seq && mapping->id != b->ids[index])
			return -EPROTO;
		if ((b->published & (1U << index)) &&
		    b->results[index].producer != cpu_to_le32(SLIO_PRODUCER_DRIVER)) {
			if (mapping->seq != seq || (b->hw_acked & (1U << index)))
				return -EPROTO;
		}
		if (!kind) {
			ev->taken = !!(w[0] & (1U << 28));
		} else if (index == 1) {
			ev->peer_info = w[6] & 0xfffff;
			if (SLIO_CRC_HEADER(r.crc_state) == SLIO_CHECK_PASS)
				ev->peer_header = slio_transport_absolute(ev, w[1]);
			ev->peer_body = le64_to_cpu(r.body_anchor);
		}
		if (r.rx_frame_ref.id && !(b->published & (1U << index))) {
			int ret = slio_transport_copy_frame(rx, ev, w, cq);
			if (ret)
				return ret;
		}
	}
	if (slio_retained_publish(&m->ledger, &r, &shown) < 0)
		return -EPROTO;
	/* A known fault can precede its ACK when the compact mailbox is busy. */
	if (le16_to_cpu(r.status) == SLIO_UNKNOWN && !m->cause)
		slio_retained_fail(
		        rx, -EIO,
		        kind == 2 ? le32_to_cpu(r.reason) : SLIO_REASON_UNKNOWN_OWNERSHIP);
	*mapping =
	        (struct slio_transport_ring_identity){.seq = seq, .id = le64_to_cpu(r.result_id)};
	if (b) {
		b->results[index] = *shown;
		b->published |= 1U << index;
	}
	if (b) {
		b->hw_acked |= 1U << index;
		if (r.rx_frame_ref.id)
			b->hw_released |= b->frame_valid & (1U << (w[6] >> 31));
	}
	return 0;
}
static int slio_transport_retire(struct pl_io_rx *rx, struct slio_retained_app_bundle *b)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_transport_event *ev =
	        &m->transport->events[m->transport->next_event % ARRAY_SIZE(m->transport->events)];
	unsigned int i;
	if (!(b->published & 1) || b->hw_acked != b->published ||
	    b->hw_released != b->frame_valid || !(readl(rx->io + SLIO_K_RECEIVE_STATE) & 1) ||
	    readl(rx->io + SLIO_REG_COMMAND_RESULTS) || readl(rx->io + SLIO_REG_RX_RESULTS))
		return 0;
	/* The PL may retire a result before its CQ write has completed. */
	if (rx->dma_active &&
	    ((readl(rx->io + SLIO_REG_DMA_STATUS) & SLIO_DMA_BUSY) || slio_dma_pending(rx)))
		return 0;
	/* Compact terminals carry take and peer timing, but no legacy executor
     * snapshot (flip decision, per-lane verdicts and counters). */
	b->wait = (struct slio_event_wait){
	        .size = sizeof(b->wait),
	        .session_id = rx->io_session,
	        .epoch = rx->io_epoch,
	        .event_id = le64_to_cpu(b->identity.object_id),
	        .event_gen = le32_to_cpu(b->identity.object_gen),
	        .command_id = le64_to_cpu(b->identity.command_id),
	        .profile_gen = rx->io_profile_gen,
	        .flags = ev->taken ? SLIO_EVENT_RELEASED : 0,
	        .anchor_sample = ev->peer_header,
	        .body_sample = ev->peer_body,
	        .peer_info = ev->peer_info,
	        .reason = le32_to_cpu(b->results[0].reason),
	        .status = le16_to_cpu(b->results[0].status)};
	if (le32_to_cpu(b->results[0].valid_flags) & SLIO_VALID_FIRST) {
		b->wait.flags |= SLIO_EVENT_FIRST_VALID;
		b->wait.first_sample = le64_to_cpu(b->results[0].first_sample);
		b->wait.result_count =
		        le64_to_cpu(b->results[0].last_sample) - b->wait.first_sample + 1;
	}
	for (i = 0; i < 3; i++) {
		struct slio_retained_result_entry *e =
		        &m->ledger.results[SLIO_RETAINED_EVENT_SLOT + i];
		if (e->id && e->id == b->ids[i]) {
			e->state = SLIO_RETAINED_ACKED;
			e->producer_drained = true;
		}
	}
	b->received = b->drained = true;
	m->app.active = 0;
	rx->io_event_pending = false;
	slio_retained_app_gc(b);
	return 0;
}
static bool slio_transport_failed(struct pl_io_rx *rx)
{
	return rx->io_retained_state->transport->transport_failed;
}

static void slio_transport_collect(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_retained_app_bundle *b =
	        m->app.active ? &m->app.bundles[m->app.active - 1] : NULL;
	int ret;
	m->collect_in_pass = true;
	if (m->stop.pending && readl(rx->io + SLIO_REG_STOP_ACK) == m->stop_token)
		slio_retained_stop_read(rx);
	if (!slio_retained_parked(m) && !m->transport->transport_failed) {
		if (rx->dma_active)
			slio_dma_drain_cq(rx);
		if (!slio_retained_quarantined(rx) && (readl(rx->io + SLIO_REG_STATUS) & 4))
			slio_unknown(rx, -ESHUTDOWN);
		if (b && !slio_retained_quarantined(rx)) {
			ret = slio_transport_retire(rx, b);
			if (ret && ret != -EBUSY && ret != -EAGAIN) {
				m->transport->transport_failed = true;
				slio_unknown(rx, ret);
			}
			if (ktime_get_ns() - m->bound_checked_ns >=
			    SLIO_RETAINED_TERMINAL_RECHECK_NS) {
				m->bound_checked_ns = ktime_get_ns();
				slio_retained_bound_check(rx);
			}
		}
	}
	if (slio_retained_quarantined(rx)) {
		unsigned int i;
		slio_retained_unknown_open(&m->ledger, m->cause ?: SLIO_REASON_UNKNOWN_OWNERSHIP);
		for (i = 0; b && i < 3; i++) {
			struct slio_retained_result_entry *e =
			        &m->ledger.results[SLIO_RETAINED_EVENT_SLOT + i];
			if (e->id && e->id == b->ids[i] && e->state == SLIO_RETAINED_HELD) {
				b->published |= 1U << i;
				b->results[i] = e->terminal;
			}
		}
	}
	m->collect_in_pass = false;
}
static int slio_transport_wait(struct pl_io_rx *rx, struct slio_event_wait *w)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_retained_app_bundle *b;
	u32 timeout = w->timeout_ms;
	ktime_t deadline = ktime_add_ms(ktime_get(), timeout);
	int ret = 0;

	if (!m->app.active)
		return -ESTALE;
	b = &m->app.bundles[m->app.active - 1];

	/* The ioctl holds a file reference. Pin the bundle across mutex drops
	 * so concurrent FETCH/ACK/RELEASE cannot recycle its event identity. */
	b->waiters++;
	if (!rx->io_irq_enabled || !timeout)
		slio_transport_collect(rx);
	slio_retained_kick(rx, false);
	for (;;) {
		u32 seq = rx->io_wait_seq;
		ktime_t remaining;

		if (rx->detached) {
			ret = -ESHUTDOWN;
			break;
		}
		if (b->received) {
			*w = b->wait;
			w->timeout_ms = timeout;
			ret = 0;
			break;
		}
		if (slio_retained_quarantined(rx)) {
			ret = -ESHUTDOWN;
			break;
		}
		if (ret < 0)
			break;
		remaining = ktime_sub(deadline, ktime_get());
		if (remaining <= 0) {
			ret = -EAGAIN;
			break;
		}
		mutex_unlock(&rx->mutex);
		ret = wait_event_interruptible_hrtimeout(
		        rx->io_wait, READ_ONCE(rx->io_wait_seq) != seq, remaining);
		if (ret == -ETIME)
			ret = -EAGAIN;
		mutex_lock(&rx->mutex);
	}
	b->waiters--;
	slio_retained_app_gc(b);
	return ret;
}
static int slio_transport_stop(struct pl_io_rx *rx, const struct slio_stop *request, u32 token)
{
	struct slio_retained_state *m = rx->io_retained_state;
	struct slio_transport_state *v = m->transport;
	struct slio_time time;
	u32 fault = m->cause;

	/* STOP has an independent mailbox. A time failure cannot inhibit the cut. */
	if (slio_transport_time(rx, &time, NULL) && !fault)
		fault = SLIO_REASON_IO_FAULT;
	v->stop_time = v->last_time64;
	v->stop_command = v->last_command;
	v->stop_command_seq = v->last_command_seq;
	writel(le32_to_cpu(request->mode) | (le32_to_cpu(request->cause) << 8) | (fault << 16),
	       rx->io + SLIO_K_STOP_SW_COMMIT);
	writel(token, rx->io + SLIO_REG_STOP_REQUEST);
	if (!(readl(rx->io + SLIO_REG_STATUS) & 16))
		return slio_retained_fail(rx, -EIO, SLIO_REASON_IO_FAULT);
	return 0;
}
static int slio_transport_stop_decode(
        const struct slio_transport_state *v, const struct slio_stop *request, u32 token,
        const u32 w[4], struct slio_stop *r)
{
	u32 mode = w[1] & 3, mask = (w[1] >> 16) & 255, reason = (w[1] >> 2) & 63;
	u16 event = (u16)w[3], cmd = w[3] >> 16;
	bool fault = w[1] & (1U << 8);
	if (w[0] != token || mode != le32_to_cpu(request->mode) || !!reason != fault ||
	    (!fault && mask != SLIO_PARTICIPANTS_ALL) || (mask & ~SLIO_PARTICIPANTS_ALL))
		return -EPROTO;
	*r = *request;
	r->fault = cpu_to_le32(reason);
	r->participants = cpu_to_le32(SLIO_PARTICIPANTS_ALL);
	r->freeze_ack = cpu_to_le32(mask);
	if (!fault) {
		r->drain_ack = r->freeze_ack;
		if (mode == SLIO_CLEAR_SESSION)
			r->clear_ack = r->freeze_ack;
		r->completion_flags = cpu_to_le32(
		        SLIO_COMPLETION_OWNERSHIP_DONE |
		        (mode == SLIO_CLEAR_SESSION ? SLIO_COMPLETION_CLEANUP_DONE : 0));
	}
	r->observed_sample = cpu_to_le64(slio_transport_reconstruct64(v->stop_time, w[2]));
	if (cmd || v->stop_command) {
		if (cmd != v->stop_command_seq)
			return -EPROTO;
		r->last_accepted_command = cpu_to_le64(v->stop_command);
	}
	if (event) {
		const struct slio_transport_event *ev = &v->events[event % ARRAY_SIZE(v->events)];
		if (ev->tag != event)
			return -EPROTO;
		r->last_event = (struct slio_ref){
		        .id = ev->event.h.object_id,
		        .generation = ev->event.h.object_gen,
		        .kind = cpu_to_le16(SLIO_EVENT)};
	}
	return 0;
}
static int slio_transport_stop_read(struct pl_io_rx *rx, struct slio_stop *r)
{
	struct slio_retained_state *m = rx->io_retained_state;
	u32 w[4];
	unsigned int i;
	for (i = 0; i < 4; i++)
		w[i] = readl(rx->io + SLIO_K_STOP_SW_FREEZE + 4 * i);
	return slio_transport_stop_decode(m->transport, &m->stop.request, m->stop_token, w, r);
}
