/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef SLE_APP_CORE_H
#define SLE_APP_CORE_H
#include <stdint.h>
/* Maintenance evidence uses two fully valid peer timestamps, never time since
 * an isolated first reply. Duration must exceed the supervision period. */
int radio_maintained(int64_t first_ns,
                     int64_t last_ns,
                     int64_t now_ns,
                     int64_t hold_ns,
                     int64_t supervision_ns,
                     int64_t fresh_ns);
#endif
