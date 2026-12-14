/* SPDX-License-Identifier: GPL-2.0-only */
/* Private Transport security transport. All register transactions hold rx->mutex. */
enum {
	SEC_ABI = 0x0400,
	SEC_CAPS = 0x0404,
	SEC_CMD = 0x0408,
	SEC_STATUS = 0x040c,
	SEC_SLOT = 0x0410,
	SEC_HANDLE = 0x0414,
	SEC_OP = 0x041c,
	SEC_TAG = 0x0420,
	SEC_ACK = 0x0424,
	SEC_RESULT_HANDLE = 0x0428,
	SEC_LENGTH = 0x0430,
	SEC_RESULT_LENGTH = 0x0434,
	SEC_PUBLIC_IN = 0x0440,
	SEC_PUBLIC_OUT = 0x04c0,
	SEC_CONFIRM_NONCE_IN = 0x0520,
	SEC_CONFIRM_EXPECTED_IN = 0x0530,
};

#define SEC_BUSY BIT(0)
#define SEC_DONE BIT(1)
#define SEC_QUIET BIT(2)
#define SEC_SCRUBBING BIT(3)

static_assert(sizeof(struct slio_sec_caps) == 16);
static_assert(sizeof(struct slio_sec_request) == 192);
static_assert(offsetof(struct slio_sec_request, input) == 32);
static_assert(sizeof(struct slio_sec_result) == 80);
static_assert(offsetof(struct slio_sec_op, result) == 192);
static_assert(SLE_IO_SEC_CAPS == 0x8010534cUL);
static_assert(SLE_IO_SEC_OP == 0xc110534dUL);

static u32 slio_sec_caps(struct pl_io_rx *rx)
{
	if (!rx->io_sec_declared || readl(rx->io + SEC_ABI) != SLIO_SEC_ABI)
		return 0;
	return readl(rx->io + SEC_CAPS) &
	       (SLIO_SEC_CAP_SYMMETRIC | SLIO_SEC_CAP_P256 | SLIO_SEC_CAP_G2 |
	        SLIO_SEC_CAP_START_HANDOFF | SLIO_SEC_CAP_PLAIN_RESUME);
}

static int slio_sec_validate(const struct slio_sec_request *q, u32 caps, u32 *output)
{
	u32 required = SLIO_SEC_CAP_SYMMETRIC, length;
	bool allocate = q->command == SLIO_SEC_LOAD_DHKEY || q->command == SLIO_SEC_KEYGEN;
	bool scrub = q->command == SLIO_SEC_SCRUB_ALL;

	if (q->abi != SLIO_SEC_ABI || q->reserved || q->slot >= SLIO_SEC_SLOTS ||
	    (scrub && q->slot) || (!!q->handle == (allocate || scrub)))
		return -EINVAL;
	if (q->command != SLIO_SEC_CONFIRM && q->command != SLIO_SEC_CHECK && q->operation)
		return -EINVAL;

	switch (q->command) {
	case SLIO_SEC_LOAD_DHKEY:
		required = 0;
		length = 32;
		break;
	case SLIO_SEC_KEYGEN:
		required = SLIO_SEC_CAP_P256;
		length = 0;
		*output = 64;
		break;
	case SLIO_SEC_ECDH:
		required = SLIO_SEC_CAP_P256;
		length = 64;
		break;
	case SLIO_SEC_CONFIRM:
	case SLIO_SEC_CHECK: {
		u32 result_length = 16;
		switch (q->operation) {
		case SLIO_SEC_OP_NONCE:
			length = 144;
			break;
		case SLIO_SEC_OP_AUTH:
			length = 53;
			break;
		case SLIO_SEC_OP_NUMERIC:
			required |= SLIO_SEC_CAP_G2;
			length = 96;
			result_length = 4;
			break;
		default:
			return -EINVAL;
		}
		if (q->command == SLIO_SEC_CHECK)
			length += result_length;
		else
			*output = result_length;
		break;
	}
	case SLIO_SEC_DERIVE_LTK:
		length = 44;
		break;
	case SLIO_SEC_DERIVE_SK:
		length = 28;
		break;
	case SLIO_SEC_REVOKE:
	case SLIO_SEC_SCRUB_ALL:
		required = 0;
		length = 0;
		break;
	default:
		return -EINVAL;
	}
	if (q->length != length)
		return -EINVAL;
	return q->command != SLIO_SEC_LOAD_DHKEY && (caps & required) == required ? 0 : -EOPNOTSUPP;
}

static void slio_sec_write_bytes(struct pl_io_rx *rx, u32 reg, const u8 *data, u32 length)
{
	u32 i;

	for (i = 0; i < length; i += 4) {
		__le32 word = 0;

		memcpy(&word, data + i, min(4U, length - i));
		writel(le32_to_cpu(word), rx->io + reg + i);
	}
}

static void slio_sec_publish_key(struct pl_io_rx *rx, u32 slot, u64 token)
{
	struct slio_link *link = &rx->io_links[slot];

	link->security_ref = (struct slio_ref){
	        .id = cpu_to_le64(token),
	        .generation = cpu_to_le32(1),
	        .kind = cpu_to_le16(SLIO_SECURITY),
	};
	link->context.security_ref = link->security_ref;
	link->security_connection = le64_to_cpu(link->context.connection_id);
	if (slot == rx->io_active_link)
		rx->io_retained_security_ref = link->security_ref;
	if (rx->io_resident_capable)
		rx->io_resident_session = true;
}

static void slio_sec_clear_link(struct pl_io_rx *rx, u32 slot)
{
	struct slio_link *link = &rx->io_links[slot];

	link->security_ref = (struct slio_ref){};
	link->security_connection = 0;
	link->context.security_ref = link->security_ref;
	if (slot == rx->io_active_link)
		rx->io_retained_security_ref = link->security_ref;
}

static void slio_sec_forget_slot(struct pl_io_rx *rx, u32 slot)
{
	if (slot == rx->io_active_link ||
	    rx->io_retained_security_ref.id == rx->io_links[slot].security_ref.id)
		rx->io_retained_security_ref = (struct slio_ref){};
	memset(&rx->io_sec_slots[slot], 0, sizeof(rx->io_sec_slots[slot]));
	memset(&rx->io_links[slot], 0, sizeof(rx->io_links[slot]));
	slio_transport_forget_link(rx, slot);
}

static int slio_sec_execute(
        struct pl_io_rx *rx, struct slio_sec_request *q, struct slio_sec_result *out, u32 caps)
{
	u32 expected = 0, status, tag, ack;
	bool split = (q->command == SLIO_SEC_KEYGEN || q->command == SLIO_SEC_ECDH) &&
	             (q->operation == SLIO_SEC_OP_BEGIN || q->operation == SLIO_SEC_OP_COLLECT);
	bool collect = split && q->operation == SLIO_SEC_OP_COLLECT;
	typeof(rx->io_sec_job) *job = &rx->io_sec_job;
	int ret;
	bool scrub = q->command == SLIO_SEC_SCRUB_ALL;
	bool allocate = q->command == SLIO_SEC_KEYGEN;
	struct slio_link *link;
	const struct slio_context *context;
	typeof(rx->io_sec_slots[0]) *owner;
	u64 handle;
	bool owned;

	if (split)
		q->operation = 0;
	ret = slio_sec_validate(q, caps, &expected);
	if (ret)
		return ret;
	link = &rx->io_links[q->slot];
	context = &link->context;
	owner = &rx->io_sec_slots[q->slot];
	if (!scrub) {
		if (slio_retained_recovering(rx))
			return -EPERM;
		ret = slio_retained_stop_admit(&rx->io_retained_state->stop, SLIO_SECURITY);
		if (ret)
			return ret;
		if (!rx->io_bound || !readl(rx->io + SLIO_K_BOUND) || !link->slots[0].sealed ||
		    !context->connection_id ||
		    context->h.session_id != cpu_to_le64(rx->io_session) ||
		    context->h.epoch != cpu_to_le64(rx->io_epoch) ||
		    context->h.profile_gen != cpu_to_le32(rx->io_profile_gen))
			return -ESTALE;
		owned = owner->token && owner->session == rx->io_session &&
		        owner->epoch == context->h.epoch &&
		        owner->profile == context->h.profile_gen &&
		        owner->connection == context->connection_id &&
		        owner->context == context->h.object_id &&
		        owner->generation == context->h.object_gen;
		if (!allocate && (!owned || owner->token != q->handle))
			return -ESTALE;
		if (q->command == SLIO_SEC_DERIVE_SK) {
			const struct slio_slot *a = &link->slots[1];
			const struct slio_slot *b = &link->slots[2];
			bool held_start = (caps & SLIO_SEC_CAP_START_HANDOFF) &&
			                  ((a->sealed && !b->sealed && a->plain_security_start) ||
			                   (b->sealed && !a->sealed && b->plain_security_start));

			if (link->security_ref.id || ((a->sealed || b->sealed) && !held_start))
				return -EBUSY;
		}
		if (allocate) {
			if (owned)
				return -EBUSY;
			/* Leave the next probe a disjoint range, even on a coarse clock. */
			if (rx->io_sec_next_token >= (BIT_ULL(63) | ktime_get_boottime_ns()))
				return -EOVERFLOW;
		}
	}
	if (collect) {
		if (!job->tag || job->command != q->command || job->slot != q->slot ||
		    job->session != rx->io_session || job->connection != context->connection_id ||
		    job->epoch != context->h.epoch || job->profile != context->h.profile_gen ||
		    job->context != context->h.object_id ||
		    job->generation != context->h.object_gen)
			return -ESTALE;
		status = readl(rx->io + SEC_STATUS);
		if ((status & (SEC_BUSY | SEC_DONE)) != SEC_DONE ||
		    readl(rx->io + SEC_ACK) != job->tag)
			return -EAGAIN;
		job->tag = 0;
		goto complete;
	}
	if (job->tag && !scrub)
		return -EBUSY;
	if ((readl(rx->io + SLIO_REG_STATUS) & BIT(4)))
		return -EBUSY;
	status = readl(rx->io + SEC_STATUS);
	if (status & (SEC_BUSY | SEC_SCRUBBING))
		return -EBUSY;
	ack = readl(rx->io + SEC_ACK);
	do {
		tag = ++rx->io_sec_tag;
	} while (!tag || tag == ack);

	writel(q->slot, rx->io + SEC_SLOT);
	slio_write64(rx, SEC_HANDLE, q->handle ? owner->pl_handle : 0);
	writel(q->operation, rx->io + SEC_OP);
	writel(tag, rx->io + SEC_TAG);
	writel(q->length, rx->io + SEC_LENGTH);
	if ((q->command == SLIO_SEC_CONFIRM || q->command == SLIO_SEC_CHECK) &&
	    q->operation == SLIO_SEC_OP_NONCE) {
		slio_sec_write_bytes(rx, SEC_PUBLIC_IN, q->input, 128);
		slio_sec_write_bytes(rx, SEC_CONFIRM_NONCE_IN, q->input + 128, 16);
		if (q->command == SLIO_SEC_CHECK)
			slio_sec_write_bytes(rx, SEC_CONFIRM_EXPECTED_IN, q->input + 144, 16);
	} else {
		slio_sec_write_bytes(rx, SEC_PUBLIC_IN, q->input, q->length);
	}
	slio_irq_issue(rx, SLIO_IRQ_SEC_DONE, SEC_CMD, q->command);
	memzero_explicit(q->input, sizeof(q->input));
	if (split) {
		*job = (typeof(*job)){
		        .tag = tag,
		        .command = q->command,
		        .slot = q->slot,
		        .session = rx->io_session,
		        .epoch = context->h.epoch,
		        .profile = context->h.profile_gen,
		        .connection = context->connection_id,
		        .context = context->h.object_id,
		        .generation = context->h.object_gen,
		};
		return -EINPROGRESS;
	}
	ret = slio_wait_mmio(
	        rx, io_sec_wait, SEC_STATUS, status,
	        (status & (SEC_BUSY | SEC_DONE)) == SEC_DONE && readl(rx->io + SEC_ACK) == tag,
	        SLIO_WAIT_US);
	if (ret)
		return slio_unknown(rx, ret);

complete:
	out->code = (status >> 8) & 0xff;
	if (out->code > SLIO_SEC_REVOKED)
		return slio_unknown(rx, -EPROTO);
	if (out->code) {
		if (!scrub &&
		    (out->code == SLIO_SEC_BAD_HANDLE || out->code >= SLIO_SEC_MISMATCH)) {
			memset(owner, 0, sizeof(*owner));
			slio_sec_clear_link(rx, q->slot);
		}
		return 0;
	}
	if (readl(rx->io + SEC_RESULT_LENGTH) != expected)
		return slio_unknown(rx, -EPROTO);

	if (allocate) {
		handle = readl(rx->io + SEC_RESULT_HANDLE);
		handle |= (u64)readl(rx->io + SEC_RESULT_HANDLE + 4) << 32;
		if (!handle)
			return slio_unknown(rx, -EPROTO);
		/* A PL reset can restart hardware handle allocation. */
		*owner = (typeof(*owner)){
		        .token = ++rx->io_sec_next_token,
		        .pl_handle = handle,
		        .session = rx->io_session,
		        .epoch = context->h.epoch,
		        .profile = context->h.profile_gen,
		        .connection = context->connection_id,
		        .context = context->h.object_id,
		        .generation = context->h.object_gen,
		};
		out->handle = owner->token;
	} else if (scrub) {
		u32 i;

		if (!(status & SEC_QUIET) || (status & (SEC_BUSY | SEC_SCRUBBING)))
			return slio_unknown(rx, -EPROTO);
		for (i = 0; i < SLIO_SEC_SLOTS; i++)
			slio_sec_forget_slot(rx, i);
		job->tag = 0;
		rx->io_resident_session = false;
		rx->io_active_link = 0;
	} else if (q->command == SLIO_SEC_REVOKE) {
		slio_sec_forget_slot(rx, q->slot);
	} else if (q->command == SLIO_SEC_DERIVE_SK) {
		slio_sec_publish_key(rx, q->slot, owner->token);
	}

	out->length = expected;
	slio_read_words(rx, SEC_PUBLIC_OUT, out->public_output, expected);
	return 0;
}

static int slio_sec_ioctl(struct pl_io_rx *rx, unsigned int cmd, void __user *user)
{
	struct slio_sec_op __user *op = user;
	struct slio_sec_result out = {};
	struct slio_sec_request request;
	u32 caps;
	int ret;

	if (rx->detached || !rx->io)
		return -ESHUTDOWN;
	caps = slio_sec_caps(rx);
	if (!caps)
		return -EOPNOTSUPP;
	if (cmd == SLE_IO_SEC_CAPS) {
		struct slio_sec_caps info = {
		        .abi = SLIO_SEC_ABI,
		        .capabilities =
		                caps | ((caps & SLIO_SEC_CAP_P256) ? SLIO_SEC_CAP_ASYNC_P256 : 0),
		        .slots = SLIO_SEC_SLOTS};
		return copy_to_user(user, &info, sizeof(info)) ? -EFAULT : 0;
	}
	if (slio_retained_quarantined(rx))
		return -ESHUTDOWN;
	if (copy_from_user(&request, &op->request, sizeof(request)))
		ret = -EFAULT;
	else
		ret = slio_sec_execute(rx, &request, &out, caps);
	memzero_explicit(&request, sizeof(request));
	if (!ret && copy_to_user(&op->result, &out, sizeof(out)))
		return out.code == SLIO_SEC_OK ? slio_unknown(rx, -EFAULT) : -EFAULT;
	return ret;
}
