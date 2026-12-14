/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PL_IO_FASTLOCK_H
#define PL_IO_FASTLOCK_H

#include "pl_io_radio_plan.h"

enum {
	SLIO_FL_ABI = 0x340,
	SLIO_FL_STATE = 0x344,
	SLIO_FL_CMD = 0x348,
	SLIO_FL_SLOT = 0x34c,
	SLIO_FL_AT = 0x350,
	SLIO_FL_READY_AT = 0x358,
	SLIO_FL_TOKEN = 0x360,
	SLIO_FL_FIRST = 0x364,
	SLIO_FL_LAST = 0x36c,
	SLIO_FL_QUEUE = 0x374,
};
enum {
	SLIO_FL_IDLE,
	SLIO_FL_PENDING,
	SLIO_FL_READY,
	SLIO_FL_LATE,
	SLIO_FL_CANCELED,
	SLIO_FL_FAULT,
	SLIO_FL_REJECTED,
};
#define SLIO_FL_STARTED BIT(3)
#define SLIO_FL_OWNED BIT(4)
#define SLIO_FL_QUEUE_READY BIT(5)
#define SLIO_FL_COMMITTED BIT(7)
#define SLIO_FL_ARM 1U
#define SLIO_FL_CANCEL 2U
#define SLIO_FL_ACK 3U
#define SLIO_FL_STAGE 4U
#define SLIO_FL_COMMIT 5U
#define SLIO_FL_DISCARD 6U

static bool slio_fastlock_capable(struct pl_io_rx *rx)
{
	return rx->io_retained_transport &&
	       of_property_read_bool(rx->dev->of_node, "sle,timed-fastlock") &&
	       (readl(rx->io + SLIO_REG_IMPLEMENTED) & BIT(SLIO_CAP_RADIO_TIMED)) &&
	       readl(rx->io + SLIO_FL_ABI) == 0x00020000;
}

static struct slio_radio_reservation *slio_fastlock_at(struct pl_io_rx *rx, unsigned offset)
{
	return &rx->io_radio[(rx->io_radio_head + offset) % SLIO_RADIO_DEPTH];
}

static void slio_fastlock_cancel(struct pl_io_rx *rx)
{
	if (rx->io_radio_count)
		writel(SLIO_FL_CANCEL, rx->io + SLIO_FL_CMD);
}

static u64 slio_fastlock_time(struct pl_io_rx *rx, u32 reg)
{
	u32 low = readl(rx->io + reg);

	return low | (u64)readl(rx->io + reg + 4) << 32;
}

static bool slio_fastlock_bound(struct pl_io_rx *rx, u64 session, u64 epoch, u32 profile)
{
	return rx->io_bound && rx->io_mode == SLIO_IO_MODE_RETAINED && rx->phy_started &&
	       !slio_retained_recovering(rx) && session == rx->io_session &&
	       epoch == rx->io_epoch && profile == rx->io_profile_gen;
}

static bool slio_ft2_active(const struct pl_io_rx *rx);

static int slio_fastlock_admit(struct pl_io_rx *rx, u64 *now)
{
	struct slio_time time;
	int ret;

	if ((rx->phy_link & (PL_IO_PHY_ACTIVE | PL_IO_PHY_RX_MODE_MASK)) != PL_IO_PHY_FT1_1M_16M &&
	    !(slio_ft2_active(rx) &&
	      (rx->phy_link & PL_IO_PHY_FT2_RATE_MASK) == PL_IO_PHY_FT2_RATE_4M))
		return -EOPNOTSUPP;
	if (rx->io_radio_fault || rx->io_retained_command_pending || slio_schedule_inflight(rx) ||
	    rx->io_phy_first_event ||
	    slio_retained_stop_admit(&rx->io_retained_state->stop, SLIO_EVENT))
		return -EBUSY;
	ret = slio_transport_time(rx, &time, NULL);
	if (ret)
		return ret;
	if (!(le32_to_cpu(time.valid_flags) & SLIO_TIME_SAMPLE) ||
	    le64_to_cpu(time.h.epoch) != rx->io_epoch)
		return -EPIPE;
	*now = le64_to_cpu(time.now_sample);
	return 0;
}

static void
slio_fastlock_write_plan(struct pl_io_rx *rx, const struct slio_radio *q, u32 token, u32 command)
{
	writel(q->rx_slot, rx->io + SLIO_FL_SLOT);
	slio_write64(rx, SLIO_FL_AT, q->hop_start_sample);
	slio_write64(rx, SLIO_FL_READY_AT, q->hop_start_sample + SLIO_FASTLOCK_SETTLE_SAMPLES);
	writel(token, rx->io + SLIO_FL_TOKEN);
	writel(command, rx->io + SLIO_FL_CMD);
}

static int slio_fastlock_submit(struct pl_io_rx *rx, const struct slio_radio *q)
{
	struct slio_radio_reservation *job = slio_fastlock_at(rx, 0);
	u64 now;
	int ret;

	if (q->rx_slot > 1 || q->tx_slot != q->rx_slot ||
	    memchr_inv(q->rx_profile, 0, sizeof(q->rx_profile)) ||
	    memchr_inv(q->tx_profile, 0, sizeof(q->tx_profile)) ||
	    q->deadline_sample - q->hop_start_sample < SLIO_FASTLOCK_SETTLE_SAMPLES)
		return -EINVAL;
	if (q->command_id <= rx->io_radio_high)
		return -ESTALE;
	if (rx->io_radio_count || rx->io_event_pending)
		return -EBUSY;
	if (rx->io_radio_token == U32_MAX)
		return -EOVERFLOW;
	ret = slio_fastlock_admit(rx, &now);
	if (ret)
		return ret;
	if (q->hop_start_sample <= now || q->hop_start_sample - now <= 64)
		return -ETIME;
	if (q->deadline_sample - now > (u64)q->timeout_ms * SLIO_FASTLOCK_SETTLE_SAMPLES)
		return -ERANGE;

	slio_fastlock_write_plan(rx, q, rx->io_radio_token + 1, SLIO_FL_ARM);
	if (!(readl(rx->io + SLIO_FL_QUEUE) & SLIO_FL_COMMITTED))
		return -EBUSY;
	*job = (struct slio_radio_reservation){
	        .request = *q,
	        .frequency_hz = q->rx_slot ? SLIO_FASTLOCK_SLOT1_HZ : SLIO_FASTLOCK_SLOT0_HZ,
	};
	rx->io_radio_token++;
	rx->io_radio_high = q->command_id;
	rx->io_radio_count = 1;
	return 0;
}

static int slio_fastlock_batch(struct pl_io_rx *rx, void __user *user)
{
	struct slio_radio_batch b;
	u64 now, previous_end = 0, last_id = rx->io_radio_high;
	u64 session, epoch, schedule_gen, batch_id;
	u32 profile, count;
	unsigned i;
	int ret;

	if (copy_from_user(&b, user, sizeof(b)))
		return -EFAULT;
	count = le16_to_cpu(b.count);
	if (le16_to_cpu(b.version) != SLIO_RADIO_BATCH_VERSION ||
	    le16_to_cpu(b.header_bytes) != offsetof(struct slio_radio_batch, entries) ||
	    le16_to_cpu(b.entry_bytes) != sizeof(b.entries[0]) || !count ||
	    count > SLIO_RADIO_DEPTH || b.reserved ||
	    memchr_inv(&b.entries[count], 0, (SLIO_RADIO_DEPTH - count) * sizeof(b.entries[0])))
		return -EINVAL;
	session = le64_to_cpu(b.session_id);
	epoch = le64_to_cpu(b.epoch);
	batch_id = le64_to_cpu(b.batch_id);
	schedule_gen = le64_to_cpu(b.schedule_gen);
	profile = le32_to_cpu(b.profile_gen);
	if (!slio_fastlock_bound(rx, session, epoch, profile) || batch_id <= rx->io_radio_batch)
		return -ESTALE;
	if (!schedule_gen || count > SLIO_RADIO_DEPTH - rx->io_radio_count)
		return -EBUSY;
	if (count > U32_MAX - rx->io_radio_token)
		return -EOVERFLOW;
	ret = slio_fastlock_admit(rx, &now);
	if (ret)
		return ret;
	if (rx->io_radio_count) {
		const struct slio_radio_reservation *last =
		        slio_fastlock_at(rx, rx->io_radio_count - 1);
		if (last->schedule_gen != schedule_gen)
			return -ESTALE;
		previous_end = last->event_end;
	}

	for (i = 0; i < count; i++) {
		const struct slio_radio_batch_entry *e = &b.entries[i];
		const struct slio_radio_resident *slot;
		u64 id = le64_to_cpu(e->event_id), at = le64_to_cpu(e->recall_at);
		u64 ready = le64_to_cpu(e->ready_by), end = le64_to_cpu(e->event_end);

		if (e->slot >= ARRAY_SIZE(rx->io_radio_slots) || e->reserved || at < previous_end ||
		    ready <= at || ready - at != SLIO_FASTLOCK_SETTLE_SAMPLES || end <= ready)
			return -EINVAL;
		if (at <= now || at - now <= 64)
			return -ETIME;
		slot = &rx->io_radio_slots[e->slot];
		if (id <= last_id || !slot->valid || slot->loading ||
		    le32_to_cpu(e->slot_gen) != slot->generation ||
		    e->rf_channel != slot->rf_channel)
			return -ESTALE;
		last_id = id;
		previous_end = end;
	}

	writel(SLIO_FL_DISCARD, rx->io + SLIO_FL_CMD);
	for (i = 0; i < count; i++) {
		const struct slio_radio_batch_entry *e = &b.entries[i];
		struct slio_radio_reservation *job = slio_fastlock_at(rx, rx->io_radio_count + i);

		*job = (struct slio_radio_reservation){
		        .request =
		                {
		                        .session_id = session,
		                        .epoch = epoch,
		                        .command_id = le64_to_cpu(e->event_id),
		                        .hop_start_sample = le64_to_cpu(e->recall_at),
		                        .deadline_sample = le64_to_cpu(e->ready_by),
		                        .profile_gen = profile,
		                        .rx_slot = e->slot,
		                        .tx_slot = e->slot,
		                },
		        .frequency_hz = 2402000000ULL + 1000000ULL * e->rf_channel,
		        .schedule_gen = schedule_gen,
		        .event_end = le64_to_cpu(e->event_end),
		};
		slio_fastlock_write_plan(
		        rx, &job->request, rx->io_radio_token + i + 1, SLIO_FL_STAGE);
	}
	writel(SLIO_FL_COMMIT, rx->io + SLIO_FL_CMD);
	if (!(readl(rx->io + SLIO_FL_QUEUE) & SLIO_FL_COMMITTED)) {
		writel(SLIO_FL_DISCARD, rx->io + SLIO_FL_CMD);
		return -EBUSY;
	}
	rx->io_radio_token += count;
	rx->io_radio_count += count;
	rx->io_radio_batch = batch_id;
	rx->io_radio_high = last_id;
	return 0;
}

static int slio_fastlock_slot(struct pl_io_rx *rx, void __user *user)
{
	struct slio_radio_slot q;
	struct slio_radio_resident *slot;
	unsigned i;

	if (copy_from_user(&q, user, sizeof(q)))
		return -EFAULT;
	if (q.size != sizeof(q) || q.operation > SLIO_RADIO_SLOT_ABORT ||
	    q.slot >= ARRAY_SIZE(rx->io_radio_slots) || !q.slot_gen || q.rf_channel > 78)
		return -EINVAL;
	if (!slio_fastlock_bound(rx, q.session_id, q.epoch, q.profile_gen))
		return -ESTALE;
	slot = &rx->io_radio_slots[q.slot];
	if (q.operation == SLIO_RADIO_SLOT_ABORT) {
		if (!slot->loading || slot->generation != q.slot_gen)
			return -ESTALE;
		slot->loading = false;
		return 0;
	}
	if (rx->io_radio_fault ||
	    slio_retained_stop_admit(&rx->io_retained_state->stop, SLIO_EVENT))
		return -EBUSY;
	if (q.operation == SLIO_RADIO_SLOT_PUBLISH) {
		if (!slot->loading || q.slot_gen != slot->generation ||
		    q.rf_channel != slot->rf_channel)
			return -ESTALE;
		slot->loading = false;
		slot->valid = true;
		return 0;
	}
	if (slot->loading || q.slot_gen <= slot->generation)
		return -ESTALE;
	if ((readl(rx->io + SLIO_FL_STATE) & SLIO_FL_OWNED) &&
	    ((readl(rx->io + SLIO_FL_QUEUE) >> 8) & 7) == q.slot)
		return -EBUSY;
	for (i = 0; i < rx->io_radio_count; i++)
		if (slio_fastlock_at(rx, i)->request.rx_slot == q.slot)
			return -EBUSY;
	*slot = (struct slio_radio_resident){
	        .generation = q.slot_gen,
	        .rf_channel = q.rf_channel,
	        .loading = true,
	};
	return 0;
}

static void slio_fastlock_receipt(struct pl_io_rx *rx, struct slio_radio *receipt)
{
	u32 status = readl(rx->io + SLIO_FL_STATE);

	*receipt = (struct slio_radio){};
	if (!rx->io_radio_count)
		return;
	*receipt = slio_fastlock_at(rx, 0)->request;
	receipt->pl_code = status & 7;
	switch (receipt->pl_code) {
	case SLIO_FL_IDLE:
		receipt->state = SLIO_RADIO_JOB_IDLE;
		break;
	case SLIO_FL_PENDING:
		receipt->state = SLIO_RADIO_JOB_QUEUED;
		break;
	default:
		receipt->state = SLIO_RADIO_JOB_DONE;
		if (status & SLIO_FL_STARTED) {
			receipt->started = 1;
			receipt->first_sample = slio_fastlock_time(rx, SLIO_FL_FIRST);
		}
		if (receipt->pl_code == SLIO_FL_READY) {
			receipt->last_sample = slio_fastlock_time(rx, SLIO_FL_LAST);
		} else if (receipt->pl_code == SLIO_FL_CANCELED) {
			receipt->error = -ECANCELED;
		} else if (receipt->pl_code == SLIO_FL_LATE) {
			receipt->error = -ETIME;
		} else {
			receipt->error = receipt->pl_code == SLIO_FL_REJECTED ? -EBUSY : -EIO;
		}
	}
}

static int slio_fastlock_ioctl(struct pl_io_rx *rx, unsigned int cmd, void __user *user)
{
	struct slio_radio q;
	u32 operation, state;
	int ret;

	if (rx->detached || rx->info.owner == PL_IO_QUARANTINED)
		return -ESHUTDOWN;
	if (!slio_fastlock_capable(rx))
		return -EOPNOTSUPP;
	if (cmd == SLE_IO_RADIO_BATCH)
		return slio_fastlock_batch(rx, user);
	if (cmd == SLE_IO_RADIO_SLOT)
		return slio_fastlock_slot(rx, user);
	if (copy_from_user(&q, user, sizeof(q)))
		return -EFAULT;
	ret = pl_io_radio_request_valid(&q);
	if (ret)
		return ret;
	operation = q.operation;
	if (operation != SLIO_RADIO_QUERY) {
		if (!slio_fastlock_bound(rx, q.session_id, q.epoch, q.profile_gen))
			return -ESTALE;
		if (operation == SLIO_RADIO_SUBMIT) {
			ret = slio_fastlock_submit(rx, &q);
			if (ret)
				return ret;
		} else if (
		        !rx->io_radio_count ||
		        q.command_id != slio_fastlock_at(rx, 0)->request.command_id) {
			return -ESTALE;
		} else if (operation == SLIO_RADIO_CANCEL) {
			slio_fastlock_cancel(rx);
		} else {
			state = readl(rx->io + SLIO_FL_STATE);
			if (!(state & 7) || (state & 7) == SLIO_FL_PENDING || rx->io_event_pending)
				return -EBUSY;
			if ((state & SLIO_FL_STARTED) && (state & 7) != SLIO_FL_READY)
				rx->io_radio_fault = true;
			writel(SLIO_FL_ACK, rx->io + SLIO_FL_CMD);
			rx->io_radio_head = (rx->io_radio_head + 1) % SLIO_RADIO_DEPTH;
			rx->io_radio_count--;
		}
	}
	slio_fastlock_receipt(rx, &q);
	q.size = sizeof(q);
	q.operation = operation;
	return copy_to_user(user, &q, sizeof(q)) ? -EFAULT : 0;
}

static bool slio_fastlock_idle(struct pl_io_rx *rx)
{
	u32 state = readl(rx->io + SLIO_FL_STATE);

	/* A completed head can hide a live tail. Unread receipts may only be
	 * retired by END_SESSION after a confirmed STOP has drained the ring. */
	return !(state & SLIO_FL_OWNED) && (state & 7) != SLIO_FL_PENDING &&
	       (!rx->io_radio_count || rx->io_retained_state->stop.consumed);
}

static void slio_fastlock_clear(struct pl_io_rx *rx)
{
	unsigned i;

	for (i = 0; i < rx->io_radio_count; i++)
		writel(SLIO_FL_ACK, rx->io + SLIO_FL_CMD);
	memset(rx->io_radio_slots, 0, sizeof(rx->io_radio_slots));
	rx->io_radio_head = 0;
	rx->io_radio_count = 0;
	rx->io_radio_fault = false;
	rx->io_radio_high = 0;
	rx->io_radio_batch = 0;
}

static int slio_fastlock_event(struct pl_io_rx *rx, const struct slio_event *e)
{
	const struct slio_radio_reservation *job = slio_fastlock_at(rx, 0);
	const struct slio_radio *q = &job->request;
	const struct slio_ref *ref = &e->hop_plan_ref;
	u64 by = le64_to_cpu(e->radio_ready_by_sample);
	u64 open = le64_to_cpu(e->rx_open_sample), target = le64_to_cpu(e->tx_target_sample);
	u32 action = le16_to_cpu(e->action);
	u64 first = action == SLIO_TX_ONLY       ? target
	            : action == SLIO_TX_FIRST_RX ? min(open, target)
	                                         : open;
	u32 status;

	if (le16_to_cpu(e->radio_mode) != SLIO_FASTLOCK_MODE)
		return 0;
	if (!slio_fastlock_capable(rx))
		return -EOPNOTSUPP;
	if (!rx->io_radio_count || job->claimed || le64_to_cpu(ref->id) != q->command_id ||
	    le32_to_cpu(ref->generation) != q->profile_gen ||
	    le16_to_cpu(ref->kind) != SLIO_HOP_PLAN || ref->reserved ||
	    le64_to_cpu(e->hop_start_sample) != q->hop_start_sample ||
	    le64_to_cpu(e->frequency_hz) != job->frequency_hz ||
	    (job->schedule_gen && (le64_to_cpu(e->schedule_gen) != job->schedule_gen ||
	                           le64_to_cpu(e->event_end_sample) > job->event_end)) ||
	    by != q->deadline_sample || by >= first)
		return -ESTALE;
	status = readl(rx->io + SLIO_FL_STATE);
	if ((status & 7) == SLIO_FL_PENDING)
		return -EAGAIN;
	if ((status & (SLIO_FL_OWNED | 7)) != (SLIO_FL_OWNED | SLIO_FL_READY) ||
	    !(readl(rx->io + SLIO_FL_QUEUE) & SLIO_FL_QUEUE_READY) ||
	    slio_fastlock_time(rx, SLIO_FL_FIRST) != q->hop_start_sample ||
	    slio_fastlock_time(rx, SLIO_FL_LAST) > by)
		return -ETIME;
	return 0;
}

#endif
