/* SPDX-License-Identifier: GPL-2.0-only */
/* Coherent SQ/CQ rings and payload pools. All software ownership is serialized
 * by rx->mutex. Hardirq only wakes the consumer. */
#define SLIO_DMA_BYTES 73728U
#define SLIO_DMA_SQ_OFFSET 0x0000U
#define SLIO_DMA_CQ_OFFSET 0x1000U
#define SLIO_DMA_TX_OFFSET 0x2000U
#define SLIO_DMA_RX_OFFSET 0xa000U
#define SLIO_DMA_RING_MASK 0x7fU
#define SLIO_DMA_RING_DEPTH 64U
#define SLIO_DMA_POOL_DEPTH 16U
#define SLIO_DMA_RX_MASK (2U * SLIO_DMA_POOL_DEPTH - 1)
#define SLIO_DMA_DESC_BYTES 64U
#define SLIO_DMA_PAYLOAD_BYTES 2048U
#define SLIO_DMA_CQ_MAGIC 0x32435100U
#define SLIO_DMA_CQ_RX_VALID BIT(31)
#define SLIO_DMA_CQ_RX_SLOT GENMASK(27, 24)
#define SLIO_DMA_CQ_RX_HEADER GENMASK(13, 0)
#define SLIO_DMA_OP_CMD 1U
#define SLIO_DMA_OP_TIME 2U
#define SLIO_DMA_CQ_CMD_ACK 1U
#define SLIO_DMA_CQ_EVENT_RESULT 2U
#define SLIO_DMA_CQ_RX_RESULT 3U
#define SLIO_DMA_CQ_FAULT 4U
#define SLIO_DMA_CQ_TIME_RESULT 5U

static int slio_transport_fetch(struct pl_io_rx *rx, const __le32 *cq);

static int slio_dma_fail(struct pl_io_rx *rx, int error)
{
	rx->io_retained_state->transport->transport_failed = true;
	return slio_unknown(rx, error);
}

static int slio_dma_quiet(struct pl_io_rx *rx, bool disabled)
{
	u32 status;
	int ret;

	ret = readl_poll_timeout(
	        rx->io + SLIO_REG_DMA_STATUS, status,
	        (status & SLIO_DMA_AXI_ERROR) ||
	                ((status & SLIO_DMA_QUIET) && (!disabled || !(status & SLIO_DMA_ENABLED))),
	        10, SLIO_WAIT_US);
	if (ret || (status & SLIO_DMA_AXI_ERROR))
		/* No session or coherent allocation exists during probe. */
		return rx->dma_cpu ? slio_dma_fail(rx, ret ?: -EIO) : (ret ?: -EIO);
	return 0;
}

static int slio_dma_start(struct pl_io_rx *rx)
{
	u32 count = clamp_t(unsigned int, READ_ONCE(irq_coal_count), 1, 32);
	/* A single in-flight command must interrupt even below the count threshold. */
	u32 us = clamp_t(unsigned int, READ_ONCE(irq_coal_us), count > 1 ? 1 : 0, 1000);
	int ret;

	if (!rx->dma_cpu)
		return -ENODEV;
	if (rx->dma_ever_enabled && !rx->dma_stop_proven)
		return slio_dma_fail(rx, -EIO);
	ret = slio_dma_quiet(rx, true);
	if (ret)
		return ret;
	writel(SLIO_DMA_RESET, rx->io + SLIO_REG_DMA_CTRL);
	memset(rx->dma_cpu, 0, SLIO_DMA_BYTES);
	rx->dma_sq_tail = rx->dma_cq_tail = rx->dma_cq_phase = 0;
	rx->dma_rx_tail = 0;
	rx->dma_tx_slot_bitmap = 0;
	rx->dma_waiting = false;
	rx->dma_wait_slot = -1;
	writel(lower_32_bits(rx->dma_phys), rx->io + SLIO_REG_DMA_BASE);
	writel((us << 8) | count, rx->io + SLIO_REG_DMA_COAL);
	writel(rx->dma_rx_tail, rx->io + SLIO_REG_DMA_RX_TAIL);
	dma_wmb();
	rx->dma_stop_proven = false;
	rx->dma_ever_enabled = rx->dma_active = true;
	writel(SLIO_DMA_ENABLE, rx->io + SLIO_REG_DMA_CTRL);
	if ((readl(rx->io + SLIO_REG_DMA_STATUS) & (SLIO_DMA_ENABLED | SLIO_DMA_AXI_ERROR)) !=
	    SLIO_DMA_ENABLED)
		return slio_dma_fail(rx, -EIO);
	return 0;
}

static int slio_dma_probe(struct pl_io_rx *rx)
{
	int ret;

	if (!of_property_read_bool(rx->dev->of_node, "sle,dma-hp1"))
		return -ENODEV;
	writel(0, rx->io + SLIO_REG_DMA_CTRL);
	ret = slio_dma_quiet(rx, true);
	if (ret)
		return ret;
	ret = dma_set_mask_and_coherent(rx->dev, DMA_BIT_MASK(32));
	if (ret)
		return ret;
	rx->dma_cpu = dma_alloc_coherent(rx->dev, SLIO_DMA_BYTES, &rx->dma_phys, GFP_KERNEL);
	if (!rx->dma_cpu)
		return -ENOMEM;
	if (!IS_ALIGNED(rx->dma_phys, 4096) || !rx->dma_phys || upper_32_bits(rx->dma_phys)) {
		dma_free_coherent(rx->dev, SLIO_DMA_BYTES, rx->dma_cpu, rx->dma_phys);
		rx->dma_cpu = NULL;
		return -EIO;
	}
	dev_info(rx->dev, "coherent object DMA ready for binding, base=%pad\n", &rx->dma_phys);
	return 0;
}

static void slio_dma_free(struct pl_io_rx *rx)
{
	if (!rx->dma_cpu)
		return;
	if (slio_retained_quarantined(rx) ||
	    (rx->dma_ever_enabled &&
	     (!rx->dma_stop_proven ||
	      (readl(rx->io + SLIO_REG_DMA_STATUS) &
	       (SLIO_DMA_QUIET | SLIO_DMA_ENABLED | SLIO_DMA_AXI_ERROR)) != SLIO_DMA_QUIET))) {
		dev_err(rx->dev,
		        "DMA ownership unknown: retaining coherent allocation until reboot\n");
		return;
	}
	dma_free_coherent(rx->dev, SLIO_DMA_BYTES, rx->dma_cpu, rx->dma_phys);
	rx->dma_cpu = NULL;
}

static bool slio_dma_pending(struct pl_io_rx *rx)
{
	return (readl(rx->io + SLIO_REG_DMA_CQ_HEAD) & SLIO_DMA_RING_MASK) != rx->dma_cq_tail ||
	       (readl(rx->io + SLIO_REG_DMA_STATUS) & SLIO_DMA_AXI_ERROR);
}

/* The only CQ consumer, including the synchronous command path. The CQ
 * doorbell owns the descriptor and any referenced pool slot until the batch
 * of kernel copies has completed. */
static int slio_dma_drain_cq(struct pl_io_rx *rx)
{
	struct slio_retained_state *m = rx->io_retained_state;
	u32 head, initial_tail = rx->dma_cq_tail, initial_rx = rx->dma_rx_tail;
	int ret = 0;

	if (readl(rx->io + SLIO_REG_DMA_STATUS) & SLIO_DMA_AXI_ERROR)
		return slio_dma_fail(rx, -EIO);
	head = readl(rx->io + SLIO_REG_DMA_CQ_HEAD) & SLIO_DMA_RING_MASK;
	dma_rmb();
	if (((head - rx->dma_cq_tail) & SLIO_DMA_RING_MASK) > SLIO_DMA_RING_DEPTH)
		return slio_dma_fail(rx, -EPROTO);
	while (rx->dma_cq_tail != head) {
		const __le32 *cq =
		        rx->dma_cpu + SLIO_DMA_CQ_OFFSET +
		        (rx->dma_cq_tail & (SLIO_DMA_RING_DEPTH - 1)) * SLIO_DMA_DESC_BYTES;
		u32 kind, seq, meta;
		unsigned int i;

		if (le32_to_cpu(cq[15]) != (SLIO_DMA_CQ_MAGIC | rx->dma_cq_phase)) {
			ret = -EPROTO;
			break;
		}
		kind = le32_to_cpu(cq[0]);
		seq = le32_to_cpu(cq[1]);
		meta = le32_to_cpu(cq[2]);
		switch (kind) {
		case SLIO_DMA_CQ_CMD_ACK:
		case SLIO_DMA_CQ_TIME_RESULT:
			if (!rx->dma_waiting || rx->dma_wait_done || seq != rx->dma_wait_seq ||
			    rx->dma_wait_time != (kind == SLIO_DMA_CQ_TIME_RESULT)) {
				ret = -EPROTO;
				break;
			}
			if (kind == SLIO_DMA_CQ_TIME_RESULT) {
				memcpy(rx->dma_time_words, cq + 4, sizeof(rx->dma_time_words));
			} else {
				if (meta > 8) {
					ret = -EPROTO;
					break;
				}
				rx->dma_ack_code = meta;
				rx->dma_ack_reason = le32_to_cpu(cq[3]);
				if (rx->dma_wait_slot >= 0) {
					rx->dma_tx_slot_bitmap &= ~BIT(rx->dma_wait_slot);
					rx->dma_wait_slot = -1;
				}
				/* The next CQ may already be this EVENT's result.
				 * Commit admission under the same mutex before it. */
				if (rx->dma_wait_event && !meta) {
					for (i = 0; i < 3; i++) {
						struct slio_retained_result_entry *e =
						        slio_retained_result_find(
						                &m->ledger, rx->io_retained_ids[i]);
						if (e && slio_retained_result_admission(
						                 &m->ledger, e->id, seq, true)) {
							ret = -EPROTO;
							break;
						}
					}
				}
			}
			rx->dma_wait_done = !ret;
			break;
		case SLIO_DMA_CQ_EVENT_RESULT:
		case SLIO_DMA_CQ_RX_RESULT:
		case SLIO_DMA_CQ_FAULT:
			ret = slio_transport_fetch(rx, cq);
			if (!ret && kind == SLIO_DMA_CQ_RX_RESULT && (meta & SLIO_DMA_CQ_RX_VALID))
				rx->dma_rx_tail = (rx->dma_rx_tail + 1) & SLIO_DMA_RX_MASK;
			break;
		default:
			ret = -EPROTO;
		}
		if (ret)
			break;
		rx->dma_cq_tail = (rx->dma_cq_tail + 1) & SLIO_DMA_RING_MASK;
		if (!(rx->dma_cq_tail & (SLIO_DMA_RING_DEPTH - 1)))
			rx->dma_cq_phase ^= 1;
	}
	if (readl(rx->io + SLIO_REG_DMA_STATUS) & SLIO_DMA_AXI_ERROR)
		return slio_dma_fail(rx, -EIO);
	if (initial_tail != rx->dma_cq_tail) {
		/* ARM supplies mb() for the load-to-MMIO ordering here. */
		mb();
		writel(rx->dma_cq_tail, rx->io + SLIO_REG_DMA_CQ_TAIL);
		if (initial_rx != rx->dma_rx_tail)
			writel(rx->dma_rx_tail, rx->io + SLIO_REG_DMA_RX_TAIL);
	}
	if (ret)
		return slio_dma_fail(rx, ret);
	return slio_retained_quarantined(rx) ? -ESHUTDOWN : 0;
}

/*
 * STOP has already inhibited admission and published its ACK. An ordinary
 * END_SESSION cuts DMA admission itself, then drains the final CQ snapshot.
 */
static int slio_dma_stop(struct pl_io_rx *rx, bool stop_acked)
{
	int ret = 0, quiet;

	if (!rx->dma_active)
		return 0;
	if (stop_acked) {
		ret = slio_dma_quiet(rx, false);
		if (ret)
			return ret;
		ret = slio_dma_drain_cq(rx);
	}
	writel(0, rx->io + SLIO_REG_DMA_CTRL);
	quiet = slio_dma_quiet(rx, true);
	if (quiet)
		return quiet;
	rx->dma_active = false;
	if (!stop_acked)
		return slio_dma_drain_cq(rx);
	if (!ret)
		rx->dma_stop_proven = true;
	return ret;
}

/* Level IRQ is masked by hardirq until CQ makes progress. A synchronous
 * waiter owns mutex, so it must rearm the level itself, before sleeping. */
static void slio_dma_rearm(struct pl_io_rx *rx)
{
	unsigned long flags;

	if (!rx->io_irq_enabled)
		return;
	spin_lock_irqsave(&rx->io_irq_lock, flags);
	rx->io_irq_blocked &= ~(SLIO_IRQ_RESULT | SLIO_IRQ_FAULT);
	slio_irq_set_mask(rx, rx->io_irq_mask | SLIO_IRQ_RESULT | SLIO_IRQ_FAULT);
	spin_unlock_irqrestore(&rx->io_irq_lock, flags);
}

static int slio_dma_enqueue(
        struct pl_io_rx *rx, u32 op, const u32 *desc, unsigned int words, const __le32 *payload,
        u32 payload_bytes)
{
	__le32 *sq;
	u32 token = max(rx->io_command_token, readl(rx->io + SLIO_REG_ACK));
	u32 next = (rx->dma_sq_tail + 1) & SLIO_DMA_RING_MASK;
	u32 flags = op;
	unsigned int i;
	int slot = -1;

	if (!rx->dma_active)
		return -ESHUTDOWN;

	if (token == U32_MAX)
		return -EOVERFLOW;
	if ((op == SLIO_DMA_OP_CMD ? (words < 4 || words > 12) : (words || payload_bytes)) ||
	    payload_bytes > SLIO_DMA_PAYLOAD_BYTES || (payload_bytes & 3))
		return -EINVAL;
	if (slio_retained_quarantined(rx))
		return -ESHUTDOWN;
	if (readl(rx->io + SLIO_REG_DMA_STATUS) & SLIO_DMA_AXI_ERROR)
		return slio_dma_fail(rx, -EIO);
	if (rx->dma_waiting)
		return slio_dma_fail(rx, -EPROTO);
	if ((readl(rx->io + SLIO_REG_DMA_SQ_HEAD) & SLIO_DMA_RING_MASK) ==
	    (rx->dma_sq_tail ^ SLIO_DMA_RING_DEPTH))
		return -EBUSY;
	if (payload_bytes) {
		if (rx->dma_tx_slot_bitmap == U16_MAX)
			return -EBUSY;
		slot = __ffs((unsigned long)(~rx->dma_tx_slot_bitmap & U16_MAX));
		rx->dma_tx_slot_bitmap |= BIT(slot);
		memcpy(rx->dma_cpu + SLIO_DMA_TX_OFFSET + slot * SLIO_DMA_PAYLOAD_BYTES, payload,
		       payload_bytes);
		flags |= (slot << 8) | BIT(12) | (payload_bytes << 16);
	}
	sq = rx->dma_cpu + SLIO_DMA_SQ_OFFSET +
	     (rx->dma_sq_tail & (SLIO_DMA_RING_DEPTH - 1)) * SLIO_DMA_DESC_BYTES;
	memset(sq, 0, SLIO_DMA_DESC_BYTES);
	sq[0] = cpu_to_le32(++token);
	sq[1] = cpu_to_le32(flags);
	sq[2] = cpu_to_le32(words * 4);
	for (i = 0; i < words; i++)
		sq[4 + i] = cpu_to_le32(desc[i]);
	rx->io_command_token = token;
	rx->dma_wait_seq = token;
	rx->dma_waiting = true;
	rx->dma_wait_time = op == SLIO_DMA_OP_TIME;
	rx->dma_wait_event = op == SLIO_DMA_OP_CMD && desc[0] == SLIO_WIRE_EVENT;
	rx->dma_wait_done = false;
	rx->dma_wait_slot = slot;
	rx->dma_ack_reason = 0;
	dma_wmb();
	rx->dma_sq_tail = next;
	return 0;
}

static int slio_dma_submit(
        struct pl_io_rx *rx, u32 op, const u32 *desc, unsigned int words, const __le32 *payload,
        u32 payload_bytes, u32 timeout_us)
{
	unsigned int spin_us;
	bool spin_mask;
	ktime_t start, deadline, spin_until, remaining;
	int ret = slio_dma_enqueue(rx, op, desc, words, payload, payload_bytes);
	if (ret)
		return ret;
	spin_us = rx->irq_hybrid ? min(READ_ONCE(fast_spin_us), PL_IO_MAX_FAST_SPIN_US) : 0;
	spin_mask = rx->io_irq_enabled && spin_us > 0;
	if (spin_mask) {
		unsigned long flags;

		spin_lock_irqsave(&rx->io_irq_lock, flags);
		slio_irq_set_mask(rx, rx->io_irq_mask & ~SLIO_IRQ_RESULT);
		spin_unlock_irqrestore(&rx->io_irq_lock, flags);
	}
	writel(rx->dma_sq_tail, rx->io + SLIO_REG_DMA_SQ_TAIL);
	start = ktime_get();
	deadline = ktime_add_us(start, timeout_us);
	spin_until = ktime_add_us(start, spin_us);
	while (ktime_before(ktime_get(), spin_until) && !slio_dma_pending(rx))
		cpu_relax();
	for (;;) {
		ret = slio_dma_drain_cq(rx);
		if (ret)
			return ret;
		if (rx->dma_wait_done) {
			rx->dma_waiting = false;
			if (spin_mask)
				slio_dma_rearm(rx);
			return 0;
		}
		slio_dma_rearm(rx);
		remaining = ktime_sub(deadline, ktime_get());
		if (remaining <= 0)
			return slio_dma_fail(rx, -ETIMEDOUT);
		if (rx->io_irq_enabled) {
			/* HZ=100: do not round the remaining budget to another tick.
			 * Always drain once more, including on a timer/IRQ race. */
			wait_event_hrtimeout(rx->io_cmd_wait, slio_dma_pending(rx), remaining);
		} else {
			/* Explicit poll mode shares the same ordered CQ consumer. */
			usleep_range(10, 20);
		}
	}
}
