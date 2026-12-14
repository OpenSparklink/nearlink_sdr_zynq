/* SPDX-License-Identifier: AGPL-3.0-only */
/* AD9361 sysfs controls. */
#ifndef SLE_IIO_H
#define SLE_IIO_H

#include <stddef.h>
#include <stdint.h>

/* Attributes: sle_iio_set() saves the first-seen value of each path, and
 * sle_iio_restore_all() writes them back in reverse order. */
int sle_iio_read(const char *path, char *buf, size_t n);
int sle_iio_write(const char *path, const char *val);
int sle_iio_set(const char *path, const char *val);
void sle_iio_restore_all(void);
/* Restore every saved attribute and verify its original value. */
int sle_iio_restore_all_checked(void);

/* Pin the calling thread to cpu (>= 0) and make it SCHED_FIFO prio (> 0),
 * with mlockall. Returns 0 or -1. */
int sle_iio_realtime(int cpu, int prio);

int64_t sle_iio_now_ns(void);

#endif /* SLE_IIO_H */
