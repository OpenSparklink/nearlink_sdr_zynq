/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PL_IO_RADIO_PLAN_H
#define PL_IO_RADIO_PLAN_H
/* Requires the actual UAPI and string/errno definitions from its caller. */
static inline int pl_io_radio_request_valid(const struct slio_radio *r)
{
	struct slio_radio expected = {.size = sizeof(*r), .operation = r->operation};
	if (r->size != sizeof(*r) || r->operation > SLIO_RADIO_ACK)
		return -EINVAL;
	if (r->operation == SLIO_RADIO_SUBMIT) {
		if (r->rx_slot > 7 || r->tx_slot > 7 || !r->command_id || !r->timeout_ms ||
		    r->timeout_ms > 1000 || r->deadline_sample <= r->hop_start_sample)
			return -EINVAL;
		expected = *r;
		memset(&expected.state, 0, sizeof(expected) - offsetof(struct slio_radio, state));
	} else if (r->operation != SLIO_RADIO_QUERY) {
		expected.session_id = r->session_id;
		expected.epoch = r->epoch;
		expected.command_id = r->command_id;
		expected.profile_gen = r->profile_gen;
	}
	return memcmp(r, &expected, sizeof(*r)) ? -EINVAL : 0;
}
#endif
