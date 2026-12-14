// SPDX-License-Identifier: AGPL-3.0-only
/* Bounded STOP-only prepack observation client. No ALLOC/START or raw MMIO. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>
#include "../linux/uapi/pl_io_uapi.h"
#include "probe_device.h"
#define NODE "/dev/sle-pl_io-rx-record"
#define SYSDEV "/sys/class/misc/sle-pl_io-rx-record/dev"
#define DRIVER "/sys/bus/platform/drivers/sle-pl_io-rx-record"
#define DRIVER_LINK "/sys/class/misc/sle-pl_io-rx-record/device/driver"
_Static_assert(sizeof(struct pl_io_observation) == 40, "fixed observation ABI");
static volatile sig_atomic_t interrupted;
static void on_signal(int sig) {
    (void)sig;
    interrupted = 1;
}
static bool node_stat_ok(const struct stat *st, unsigned maj, unsigned min) {
    return root_character_device(st, 07777) && st->st_gid == 0 && major(st->st_rdev) == maj
           && minor(st->st_rdev) == min;
}
static int open_node(void) {
    struct stat before, after;
    unsigned maj, min;
    char extra, actual[PATH_MAX], expected[PATH_MAX];
    FILE *sys = fopen(SYSDEV, "re");
    if (!sys)
        return -1;
    int parsed = fscanf(sys, "%u:%u %c", &maj, &min, &extra);
    fclose(sys);
    if (parsed != 2 || !realpath(DRIVER_LINK, actual) || !realpath(DRIVER, expected)
        || strcmp(actual, expected) || lstat(NODE, &before) || !node_stat_ok(&before, maj, min)) {
        errno = ENODEV;
        return -1;
    }
    int fd = open(NODE, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0)
        return -1;
    if (fstat(fd, &after) || !node_stat_ok(&after, maj, min) || !same_device(&before, &after)) {
        close(fd);
        errno = ENODEV;
        return -1;
    }
    return fd;
}
static bool snapshot_ok(const struct pl_io_observation *o,
                        const struct pl_io_observation *previous) {
    /* STOP/FLUSH: capture, epoch and slots clear; cpack reset asserted.
  * Sticky observation faults are evidence and remain visible, not hidden. */
    if (o->version != PL_IO_OBSERVATION_VERSION || o->reserved || !o->control_sequence
        || o->control_sequence > 0xffffffU || (o->source_state & (1U | 2U | (15U << 16)))
        || !(o->source_state & 8U) || (o->observation_flags & ~63U))
        return false;
    if (previous
        && (o->control_sequence <= previous->control_sequence
            || o->prepack_pair_observations < previous->prepack_pair_observations
            || o->source_clock_observations < previous->source_clock_observations
            || (o->observation_flags & previous->observation_flags) != previous->observation_flags))
        return false;
    return true;
}
static unsigned number(const char *s, unsigned low, unsigned high) {
    char *end;
    errno = 0;
    if (!*s || *s < '0' || *s > '9')
        return 0;
    unsigned long n = strtoul(s, &end, 10);
    return errno || *end || n < low || n > high ? 0 : (unsigned)n;
}
int main(int argc, char **argv) {
    if (argc != 4 || strcmp(argv[1], NODE)) {
        fprintf(stderr, "usage: %s " NODE " COUNT(1..16) INTERVAL_MS(1..1000)\n", argv[0]);
        return 2;
    }
    unsigned count = number(argv[2], 1, 16), interval = number(argv[3], 1, 1000);
    if (!count || !interval || geteuid() != 0) {
        fprintf(stderr, "root and bounded decimal count/interval required\n");
        return 2;
    }
    int fd = open_node();
    if (fd < 0) {
        perror("verified PL_IO node");
        return 1;
    }
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGALRM, on_signal);
    alarm(40);
    int result = 1;
    unsigned completed = 0;
    struct pl_io_observation previous = {0};
    if (ioctl(fd, PL_IO_STOP)) {
        perror("initial STOP");
        goto finish;
    }
    for (unsigned i = 0; i < count && !interrupted; ++i) {
        struct pl_io_observation o = {0};
        struct timespec before, after;
        if (clock_gettime(CLOCK_MONOTONIC, &before)) {
            perror("clock");
            goto finish;
        }
        if (ioctl(fd, PL_IO_OBSERVE, &o)) {
            perror("OBSERVE (no stale output)");
            goto finish;
        }
        if (clock_gettime(CLOCK_MONOTONIC, &after)) {
            perror("clock");
            goto finish;
        }
        if (!snapshot_ok(&o, i ? &previous : NULL)) {
            fprintf(stderr, "invalid ABI, STOP state, counter or sticky-flag regression\n");
            goto finish;
        }
        printf(
            "{\"index\":%u,\"version\":%u,\"control_sequence\":%u,\"source_state\":%u,\"monitors\":%u,\"observation_flags\":%u,\"prepack_pair_observations\":%" PRIu64
            ",\"source_clock_observations\":%" PRIu64 ",\"host_before_ns\":%" PRIu64
            ",\"host_after_ns\":%" PRIu64 "}\n",
            i,
            o.version,
            o.control_sequence,
            o.source_state,
            o.monitors,
            o.observation_flags,
            (uint64_t)o.prepack_pair_observations,
            (uint64_t)o.source_clock_observations,
            (uint64_t)before.tv_sec * 1000000000 + before.tv_nsec,
            (uint64_t)after.tv_sec * 1000000000 + after.tv_nsec);
        if (fflush(stdout)) {
            perror("output");
            goto finish;
        }
        previous = o;
        ++completed;
        if (i + 1 < count) {
            struct timespec wait = {.tv_sec = interval / 1000,
                                    .tv_nsec = (long)(interval % 1000) * 1000000};
            while (nanosleep(&wait, &wait) && errno == EINTR && !interrupted) {
            }
        }
    }
    if (completed == count && !interrupted)
        result = 0;
finish:
    if (ioctl(fd, PL_IO_STOP)) {
        perror("final STOP; retain quarantined binding");
        result = 1;
    }
    if (close(fd)) {
        perror("close");
        result = 1;
    }
    alarm(0);
    fprintf(
        stderr,
        "{\"snapshots\":%u,\"requested\":%u,\"interrupted\":%d,\"result\":%d,\"scope\":\"bounded snapshot/cleanup calls; counter growth and release require separate checks\"}\n",
        completed,
        count,
        (int)interrupted,
        result);
    return result;
}
