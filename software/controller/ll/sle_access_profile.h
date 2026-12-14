/* SPDX-License-Identifier: AGPL-3.0-only */
/* sle_access_profile.h - G transmission indication profiles.
 *
 * radio_peer_init() (layer_split relocation, kept token-equivalent to the frozen
 * reference) still builds the WS63-recorded indication: first_second 0,
 * max offsets raw 100 + 100 ((101 + 101) * 125 us > the 100-slot event
 * period), PDU max 2047, pilot 0 (4:1 pilots) and second feedback 0
 * (semi-reliable multicast). That is now an explicit vendor option.
 */
#ifndef SLE_ACCESS_PROFILE_H
#define SLE_ACCESS_PROFILE_H
#include "sle_ll_init.h"
#include "sle_reply_admission.h"

#define SLE_ACCESS_STD_GAP_US 125u /* default intra-event gap */

/* Overrides the indication of an initialised peer with a standard-conformant
 * one: first_second 1  and max time offsets derived from the PDU
 * maxima and gaps . RADIO_OK, or RADIO_RANGE if the event does not fit. */
int sle_access_standard_profile(radio_peer *p, uint16_t intra_gap_us);

/* Explicit opt-in request. indication supplies T order, identities, PHY,
 * IFS/inter-gap, periods, offset, map and timeout. Its first/second maxima
 * and raw F/S are derived, never trusted. backend stays local. */
typedef struct {
    sle_tx_indication_t indication;
    sle_reply_backend_t backend;
    uint16_t g_to_t_max, t_to_g_max;
    uint32_t response_delay_us;
} sle_access_profile_config;
/* Engineering reserve derived from limited measurement, NOT measured WCET.
 * before_response includes response receive/publication; remaining covers
 * recall exit, tune, context, LOAD, ARM/FIRE and guard; backend rechecks deadlines. */
uint32_t sle_access_first_budget_us(sle_reply_backend_t backend, int before_response);
int sle_access_first_ready(const sle_tx_indication_t *p,
                           sle_reply_backend_t backend,
                           int64_t elapsed_us,
                           int before_response);
/* Transactional: peer and exactly 84 output bytes change only on success. */
int sle_access_profile_build(radio_peer *peer,
                             const sle_access_profile_config *config,
                             uint8_t *request,
                             size_t capacity);

#endif
