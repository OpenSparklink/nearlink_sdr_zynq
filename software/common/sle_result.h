/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef SLE_RESULT_H
#define SLE_RESULT_H

enum radio_result {
    RADIO_OK,
    RADIO_IGNORE,
    RADIO_BAD_FRAME,
    RADIO_IDENTITY,
    RADIO_REJECTED,
    RADIO_LATE,
    RADIO_RANGE,
    RADIO_NO_CAL,
    RADIO_OFFSET_JUMP,
    RADIO_TIMEOUT,
    RADIO_BUSY,
    RADIO_OVERLAP,
    RADIO_CANCELLED
};
const char *radio_result_name(int r);
#endif
