/* SPDX-License-Identifier: AGPL-3.0-only */
/* Gateway access discovery and request/response validation. */
#ifndef SLE_LL_INIT_H
#define SLE_LL_INIT_H
#include <stdint.h>
#include "sle_demod.h"
#include "sle_link.h"
#include "sle_sample.h"
#include "sle_result.h"

typedef struct {
    uint8_t local[6], server[6];
    sle_tx_indication_t txi;
    sle_access_req_info_t req;
} radio_peer;
int radio_peer_init(radio_peer *p,
                    const uint8_t local[6],
                    const uint8_t server[6],
                    uint32_t lid,
                    uint32_t crc,
                    uint32_t slot);
/* Includes both identities, channel/seed, CRC, capability and time checks.
 * A rejected response addressed to us is different from someone else's frame. */
int radio_response(const radio_peer *p, const sle_access_plan_t *plan, const sle_found_frame_t *f);

/* LINK_PROCEDURES standard access: primary only identifies the current auxiliary event.
 * No request timing is inferred before a valid auxiliary is received. */
int radio_primary_standard(const radio_peer *, const sle_found_frame_t *, sle_access_plan_t *);
const char *radio_auxiliary(const radio_peer *,
                            const sle_access_plan_t *,
                            const sle_found_frame_t *,
                            int64_t now,
                            int64_t lead,
                            sle_access_plan_t *);
int radio_response_standard(const radio_peer *,
                            const sle_access_plan_t *,
                            const sle_found_frame_t *);
#define SLE_ACCESS_REQ_US 5000
#define SLE_ACCESS_RSP_US 15000
#define SLE_ACCESS_START_US 20000
#define SLE_ACCESS_TOL_US 100
#define SLE_ACCESS_CONN_GUARD_US 10000
#define SLE_ACCESS_CONN_READY_US 9636
int radio_connection_ready(int64_t request_sample, int64_t response_sample, uint32_t start_us);
const char *
radio_request_validate(const uint8_t local[6], const sle_found_frame_t *, sle_bcast_pdu_t *);
int radio_request_on_time(int64_t aux_sample, int64_t request_sample);

#endif
