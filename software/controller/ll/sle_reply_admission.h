/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef SLE_REPLY_ADMISSION_H
#define SLE_REPLY_ADMISSION_H
#include "sle_access.h"
#include <stdint.h>

/* Finite backend limits, not standard limits or WCET/RF guarantees.
 * PL: first 255-byte profile; T node accepts IFS <=4096 samples at 4 MS/s.
 * Sources and open execution bounds: bounded reply admission, 2026-11-01 revision. */
#define SLE_REPLY_PL_PDU_MAX 255u
#define SLE_REPLY_PL_MAX_GAP_US 1024u

typedef enum {
    SLE_REPLY_BACKEND_PL = 1
} sle_reply_backend_t;
typedef struct {
    uint8_t order_mask; /* bit 0 receiver first, bit 1 receiver second */
    uint16_t pdu_max, min_gap_us, max_gap_us;
    uint16_t tail_ns; /* digital envelope after protocol frame, not RF tail */
} sle_reply_capability_t;
const sle_reply_capability_t *sle_reply_capabilities(sle_reply_backend_t backend);

enum sle_reply_admission_result {
    SLE_REPLY_ADMIT_OK = 0,
    SLE_REPLY_ADMIT_STATE, /* local link lifecycle/identity, not GT negotiation */
    SLE_REPLY_ADMIT_UNSUPPORTED_PHY,
    SLE_REPLY_ADMIT_UNSUPPORTED_SCHEDULE,
    SLE_REPLY_ADMIT_UNSUPPORTED_PDU,
    SLE_REPLY_ADMIT_BUDGET,
    SLE_REPLY_ADMIT_PIPELINE,
    SLE_REPLY_ADMIT_RANGE,
    SLE_REPLY_ADMIT_CONFLICT,
    SLE_REPLY_ADMIT_UNSUPPORTED_ORDER,
    SLE_REPLY_ADMIT_UNSUPPORTED_PILOT,
    SLE_REPLY_ADMIT_UNSUPPORTED_FEEDBACK,
    SLE_REPLY_ADMIT_UNSUPPORTED_GAP,
    /* Source compatibility for existing software callers. */
    SLE_REPLY_ADMIT_ROLE = SLE_REPLY_ADMIT_STATE,
    SLE_REPLY_ADMIT_PHY = SLE_REPLY_ADMIT_UNSUPPORTED_PHY,
    SLE_REPLY_ADMIT_SCHEDULE = SLE_REPLY_ADMIT_UNSUPPORTED_SCHEDULE,
    SLE_REPLY_ADMIT_PDU = SLE_REPLY_ADMIT_UNSUPPORTED_PDU
};
const char *sle_reply_admission_name(int result);
/* 0 agree, 2 local resources, 3 local policy refusal; -1 has no wire mapping.
 * Mapping is an engineering decision, not a standard-mandated classification.
 * In particular, unsupported order is never GT negotiation failure (code 1). */
int sle_reply_admission_reason(int result);

/* Standard fields and fixed-event consistency only. Event period 0 denotes
 * dynamic events (table 30), not zero available time. Both orders are legal.
 * OK is a bounded semantic check, not complete SLE conformance. */
int sle_reply_standard_check(const sle_tx_indication_t *profile);
/* Checks standard first; static backend support only. */
int sle_reply_capability_check(const sle_tx_indication_t *profile, sle_reply_backend_t backend);
/* standard -> capability -> maximum-frame execution budget. No state commit. */
int sle_reply_admit_backend(const sle_tx_indication_t *profile, sle_reply_backend_t backend);
/* Actual on-wire lengths (including MIC), in first/second sender order.
 * Offset/end are ns from the first sender's preamble; rejection zeros outputs.
 * Empty CRC retains the existing A2 model; PL supports header-only empty A2.
 * TODO(HIL): PL minimum executable IFS, RF tail and continuous rearm/service.
 * Static OK never bypasses the executor's live deadline/owner/tail guards. */
int sle_reply_frame_budget_backend(const sle_tx_indication_t *profile,
                                   sle_reply_backend_t backend,
                                   uint32_t first_len,
                                   int first_empty,
                                   uint32_t second_len,
                                   int second_empty,
                                   int64_t *reply_offset_ns,
                                   int64_t *reply_end_ns);
#endif
