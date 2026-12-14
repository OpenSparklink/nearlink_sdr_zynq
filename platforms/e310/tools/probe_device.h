// SPDX-License-Identifier: AGPL-3.0-only
#ifndef SLE_PROBE_DEVICE_H
#define SLE_PROBE_DEVICE_H

#include <stdbool.h>
#include <sys/stat.h>

static bool root_character_device(const struct stat *st, mode_t permission_mask) {
    return S_ISCHR(st->st_mode) && (st->st_mode & permission_mask) == 0600 && st->st_uid == 0;
}

static bool same_device(const struct stat *before, const struct stat *after) {
    return before->st_dev == after->st_dev && before->st_ino == after->st_ino;
}

#endif /* SLE_PROBE_DEVICE_H */
