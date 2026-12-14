/* SPDX-License-Identifier: AGPL-3.0-only */
/* Lossless bounded long-run evidence storage. No disk I/O during connection
 * events: completed event/counter structs are deflated into a preallocated
 * arena. They are decoded only by the existing post-run checks/formatters.
 * Pointers in structs are process-local and never serialized to disk. Exhaustion
 * or codec error stops the run; no evidence is evicted. Compression latency
 * and the chosen arena size need TODO(HIL), not a hardware timing claim.
 * The opt-in gzip FILE preserves every JSON record and detects close errors. */
#ifndef SLE_PL_IO_LONG_H
#define SLE_PL_IO_LONG_H
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

typedef struct {
    z_stream deflate, inflate;
    unsigned char *arena;
    uint32_t *ends;
    size_t capacity, used, size;
    unsigned count, limit;
} sle_pl_io_store;

void sle_pl_io_store_close(sle_pl_io_store *s);
int sle_pl_io_store_open(sle_pl_io_store *s, unsigned count, size_t size);
int sle_pl_io_store_put(sle_pl_io_store *s, const void *record);
int sle_pl_io_store_get(sle_pl_io_store *s, unsigned k, void *record);
FILE *sle_pl_io_log_open(const char *path, unsigned events);
#endif
