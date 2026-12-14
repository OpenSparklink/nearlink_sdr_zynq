/* SPDX-License-Identifier: AGPL-3.0-only */
/* Actual transport/scanner functions; syscall fixtures are not a Linux/PL
 * concurrency model. Synthetic IQ proves integration, not WS63 over RF. */
#define _GNU_SOURCE
#include "sle_pl_io_scan.h"
#include "sle_radio_pl_io.h"
#include "sle_gfsk.h"
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/wait.h>
#include <unistd.h>
#include <zlib.h>
#include "../../../../software/compatibility/sle_pl_io_long.h"

static unsigned checks, failures;
#define CHECK(c)                                                                                   \
    do {                                                                                           \
        checks++;                                                                                  \
        if (!(c)) {                                                                                \
            failures++;                                                                            \
            fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #c);                            \
        }                                                                                          \
    } while (0)
#define DRA_FD 9001
#define PHY_FD 9002
static unsigned char wire[SLE_PL_IO_RECORD_BYTES];
static uint32_t registers[4][4], selector, phy_bist, phy_observe;
static int fail_dra, selector_writes;
static int schedule_failure, schedule_calls;
static cpu_set_t schedule_cpu;
static struct sched_param schedule_param;
int __wrap_sched_setaffinity(pid_t pid, size_t size, const cpu_set_t *cpus) {
    CHECK(!pid && size == sizeof(*cpus));
    schedule_calls++;
    if (schedule_failure == 1) {
        errno = EPERM;
        return -1;
    }
    schedule_cpu = *cpus;
    return 0;
}
int __wrap_sched_getaffinity(pid_t pid, size_t size, cpu_set_t *cpus) {
    CHECK(!pid && size == sizeof(*cpus));
    schedule_calls++;
    if (schedule_failure == 2) {
        errno = EIO;
        return -1;
    }
    *cpus = schedule_cpu;
    if (schedule_failure == 3)
        CPU_ZERO(cpus);
    return 0;
}
int __wrap_sched_setscheduler(pid_t pid, int policy, const struct sched_param *p) {
    CHECK(!pid && policy == SCHED_FIFO);
    schedule_calls++;
    if (schedule_failure == 4) {
        errno = EPERM;
        return -1;
    }
    schedule_param = *p;
    return 0;
}
int __wrap_sched_getscheduler(pid_t pid) {
    CHECK(!pid);
    schedule_calls++;
    if (schedule_failure == 5) {
        errno = EIO;
        return -1;
    }
    return schedule_failure == 6 ? SCHED_OTHER : SCHED_FIFO;
}
int __wrap_sched_getparam(pid_t pid, struct sched_param *p) {
    CHECK(!pid);
    schedule_calls++;
    if (schedule_failure == 7) {
        errno = EIO;
        return -1;
    }
    *p = schedule_param;
    if (schedule_failure == 8)
        p->sched_priority++;
    return 0;
}
int __real_open(const char *, int, ...);
int __real_close(int);
ssize_t __real_read(int, void *, size_t);
ssize_t __real_write(int, const void *, size_t);
int __wrap_open(const char *path, int flags, ...) {
    if (strstr(path, "/direct_reg_access"))
        return strstr(path, "/iio:device2/") ? PHY_FD : DRA_FD;
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return __real_open(path, flags, mode);
}
int __wrap_close(int fd) {
    return fd == DRA_FD || fd == PHY_FD ? 0 : __real_close(fd);
}
ssize_t __wrap_write(int fd, const void *buf, size_t n) {
    if (fd != DRA_FD && fd != PHY_FD)
        return __real_write(fd, buf, n);
    char text[64];
    CHECK(n < sizeof(text));
    if (n >= sizeof(text))
        return -1;
    memcpy(text, buf, n);
    text[n] = 0;
    char *end;
    unsigned long v = strtoul(text, &end, 0);
    CHECK(*end == '\n' && !end[1]
          && (fd == DRA_FD ? (v & 0x80000000u) != 0
                           : v == 0x3f4 || v == 0x3f5)); /* No register-value operand. */
    selector = (uint32_t)v & 0xffff;
    selector_writes++;
    return (ssize_t)n;
}
ssize_t __wrap_read(int fd, void *buf, size_t n) {
    if (fd == PHY_FD) {
        char text[40];
        int len =
            snprintf(text, sizeof(text), "0x%02x\n", selector == 0x3f4 ? phy_bist : phy_observe);
        memcpy(buf, text, (size_t)len);
        return len;
    }
    if (fd != DRA_FD)
        return __real_read(fd, buf, n);
    if (fail_dra) {
        errno = EIO;
        return -1;
    }
    unsigned channel = (selector - 0x400) / 64, reg = (selector - 0x400) % 64;
    CHECK(channel < 4 && (reg == 0 || reg == 0x10 || reg == 0x14 || reg == 0x18));
    if (channel >= 4)
        return -1;
    char text[40];
    int len = snprintf(text,
                       sizeof(text),
                       "0x%08x\n",
                       registers[channel][reg == 0      ? 0
                                          : reg == 0x10 ? 1
                                          : reg == 0x14 ? 2
                                                        : 3]);
    CHECK((size_t)len < n);
    memcpy(buf, text, (size_t)len);
    return len;
}
static void reset(void) {
    fail_dra = selector_writes = 0;
    phy_bist = phy_observe = 0;
    for (unsigned i = 0; i < 4; i++) {
        registers[i][0] = i < 2 ? 0x251 : 0x250;
        registers[i][1] = 0;
        registers[i][2] = i & 1 ? 0x4000 : 0x40000000;
        registers[i][3] = 0;
    }
}
static void put32(unsigned char *p, uint32_t x) {
    for (unsigned i = 0; i < 4; i++)
        p[i] = (unsigned char)(x >> (i * 8));
}
static void put64(unsigned char *p, uint64_t x) {
    put32(p, (uint32_t)x);
    put32(p + 4, (uint32_t)(x >> 32));
}
/* Independent table/bitwise oracles and Python fixture validation check the
 * production zlib validator; no production CRC helper is called here. */
static void checksum(unsigned char *p) {
    uint32_t table[256], crc = UINT32_MAX;
    for (unsigned i = 0; i < 256; i++) {
        uint32_t x = i;
        for (int b = 0; b < 8; b++)
            x = x & 1 ? (x >> 1) ^ 0xedb88320u : x >> 1;
        table[i] = x;
    }
    memset(p + 56, 0, 4);
    for (unsigned i = 0; i < SLE_PL_IO_RECORD_BYTES; i++)
        crc = (crc >> 8) ^ table[(crc ^ p[i]) & 255];
    put32(p + 56, ~crc);
    uint32_t bitwise = UINT32_MAX;
    for (unsigned i = 0; i < SLE_PL_IO_RECORD_BYTES; i++) {
        bitwise ^= i >= 56 && i < 60 ? 0 : p[i];
        for (unsigned bit = 0; bit < 8; bit++)
            bitwise = (bitwise >> 1) ^ ((bitwise & 1) ? 0xedb88320u : 0);
    }
    CHECK(~bitwise == ~crc); /* Independent bitwise and table fixture oracles. */
}
static void
record(unsigned char *p, uint64_t epoch, uint64_t seq, unsigned flags, const int16_t *iq) {
    memset(p, 0, SLE_PL_IO_RECORD_BYTES);
    put32(p, 0x30585248);
    put32(p + 4, 0x00408003);
    put32(p + 8, SLE_PL_IO_RECORD_BYTES);
    put32(p + 12, flags);
    put64(p + 16, epoch);
    put64(p + 24, seq);
    put64(p + 32, seq * 1024);
    put64(p + 40, seq * 1024 + 1023);
    put32(p + 48, 1024);
    for (unsigned i = 0; i < 2048; i++) {
        uint16_t v = iq ? (uint16_t)iq[i] : (uint16_t)(i * 37);
        p[64 + i * 2] = (unsigned char)v;
        p[65 + i * 2] = (unsigned char)(v >> 8);
    }
    checksum(p);
}
static void parser_tests(void) {
    sle_pl_io_record_state s;
    int16_t iq[2048], untouched[2048];
    memset(untouched, 0xa5, sizeof(untouched));
    unsigned char original[SLE_PL_IO_RECORD_BYTES];
    CHECK(!strcmp(zlibVersion(), "1.3.2"));
    record(wire, 9, 0, 5, NULL);
    memcpy(original, wire, sizeof(original));
    sle_pl_io_record_init(&s, 9);
    CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
    CHECK(s.records == 1 && s.next_sequence == 1 && iq[0] == 0 && iq[1000] == -28536);
    CHECK(
        !memcmp(original, wire, sizeof(original))); /* Stored CRC virtual zero, input untouched. */
    const unsigned boundaries[] = {55, 60, 4159};
    for (unsigned i = 0; i < sizeof(boundaries) / sizeof(*boundaries); i++) {
        record(wire, 9, 0, 5, NULL);
        wire[boundaries[i]] ^= 0x80;
        checksum(wire);
        memcpy(original, wire, sizeof(original));
        sle_pl_io_record_init(&s, 9);
        int n = sle_pl_io_record_decode(&s, wire, sizeof(wire), iq);
        /* Base bytes are now valid identity, protected by CRC. */
        CHECK(!n);
        CHECK(!memcmp(original, wire, sizeof(original)));
    }
    for (unsigned pos = 56; pos < 60; pos++) {
        record(wire, 9, 0, 5, NULL);
        wire[pos] ^= 0x80;
        memcpy(original, wire, sizeof(original));
        sle_pl_io_record_init(&s, 9);
        CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_CRC);
        CHECK(!memcmp(original, wire, sizeof(original)));
    }
    record(wire, 9, 0, 5, NULL);
    sle_pl_io_record_init(&s, 9);
    CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
    record(wire, 9, 1, 5, NULL);
    CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
    CHECK(s.records == 2);
    const unsigned offsets[] = {0, 4, 8, 12, 48};
    for (unsigned i = 0; i < sizeof(offsets) / sizeof(offsets[0]); i++) {
        record(wire, 9, 0, 5, NULL);
        wire[offsets[i]] ^= 1;
        checksum(wire);
        sle_pl_io_record_init(&s, 9);
        memcpy(iq, untouched, sizeof(iq));
        CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0
              && s.error == SLE_PL_IO_HEADER);
        CHECK(!memcmp(iq, untouched, sizeof(iq)));
    }
    record(wire, 9, 0, 5, NULL);
    put32(wire + 4, 0x00408002);
    checksum(wire);
    sle_pl_io_record_init(&s, 9);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_HEADER);
    record(wire, 9, 0, 5, NULL);
    sle_pl_io_record_init(&s, 9);
    CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
    record(wire, 9, 1, 5, NULL);
    put32(wire + 52, 1);
    checksum(wire);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_RANGE);
    record(wire, 9, 0, 5, NULL);
    put32(wire + 52, 0xfffffc00);
    put32(wire + 60, 0xffffffff);
    checksum(wire);
    sle_pl_io_record_init(&s, 9);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_RANGE);
    const unsigned corrupt[] = {16, 56, 64, 4159};
    for (unsigned i = 0; i < sizeof(corrupt) / sizeof(corrupt[0]); i++) {
        record(wire, 9, 0, 5, NULL);
        wire[corrupt[i]] ^= 1;
        sle_pl_io_record_init(&s, 9);
        memcpy(iq, untouched, sizeof(iq));
        CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_CRC);
        CHECK(!memcmp(iq, untouched, sizeof(iq)));
    }
    record(wire, 8, 0, 5, NULL);
    sle_pl_io_record_init(&s, 9);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_EPOCH);
    record(wire, 9, 0, 5, NULL);
    sle_pl_io_record_init(&s, 9);
    CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_SEQUENCE);
    for (unsigned initial = 0; initial < 2; initial++) {
        sle_pl_io_record_init(&s, 9);
        if (!initial) {
            record(wire, 9, 0, 5, NULL);
            CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
        }
        record(wire, 9, 3, 7, NULL);
        memcpy(iq, untouched, sizeof(iq));
        CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_GAP);
        CHECK(s.last.sequence == 3 && !memcmp(iq, untouched, sizeof(iq)));
        record(wire, 9, s.next_sequence, 5, NULL);
        CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq)
              < 0); /* Terminal, no implicit recovery. */
    }
    record(wire, 9, 1, 5, NULL);
    sle_pl_io_record_init(&s, 9);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_HEADER);
    record(wire, 9, 0, 7, NULL);
    sle_pl_io_record_init(&s, 9);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_HEADER);
    record(wire, 9, 0, 5, NULL);
    put64(wire + 32, 1);
    checksum(wire);
    sle_pl_io_record_init(&s, 9);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_RANGE);
    record(wire, 9, UINT64_MAX, 7, NULL);
    sle_pl_io_record_init(&s, 9);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_RANGE);
    record(wire, 9, 0, 5, NULL);
    sle_pl_io_record_init(&s, 9);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire) - 1, iq) < 0
          && s.error == SLE_PL_IO_HEADER);
    sle_pl_io_record_init(&s, 0);
    CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0);
}
static void initial_prefix_tests(void) {
    sle_pl_io_record_state s;
    int16_t iq[2048], keep[2048];
    memset(keep, 0xa5, sizeof(keep));
    for (unsigned first = 0; first < 4; first++) {
        sle_pl_io_record_init(&s, 9);
        s.allow_initial_prefix = 1;
        record(wire, 9, first, first ? 7 : 5, NULL);
        CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
        CHECK(s.initial_sequence == first && s.initial_first == first * 1024
              && s.next_sequence == first + 1);
        record(wire, 9, first + 1, 5, NULL);
        CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
        CHECK(s.records == 2 && s.last.first == (first + 1) * 1024);
        record(wire, 9, first + 3, 7, NULL);
        memcpy(iq, keep, sizeof(iq));
        CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0 && s.error == SLE_PL_IO_GAP
              && !memcmp(iq, keep, sizeof(iq)));
    }
    for (unsigned bad = 0; bad < 7; bad++) {
        sle_pl_io_record_init(&s, 9);
        s.allow_initial_prefix = 1;
        record(wire, 9, 3, 7, NULL);
        if (bad == 0)
            put32(wire + 12, 5);
        if (bad == 1)
            put64(wire + 16, 8);
        if (bad == 2)
            put64(wire + 32, 0);
        if (bad == 3) {
            put32(wire + 52, 0xffffffff);
            put32(wire + 60, 0xffffffff);
        }
        checksum(wire);
        if (bad == 4)
            wire[64] ^= 1;
        if (bad >= 5) {
            CHECK(!sle_pl_io_record_decode(&s, wire, sizeof(wire), iq));
            record(wire, 9, bad == 5 ? 3 : 4, bad == 5 ? 7 : 5, NULL);
            if (bad == 6) {
                put32(wire + 52, 1);
                checksum(wire);
            }
        }
        memcpy(iq, keep, sizeof(iq));
        CHECK(sle_pl_io_record_decode(&s, wire, sizeof(wire), iq) < 0
              && !memcmp(iq, keep, sizeof(iq)));
    }
}

static void write_file(const char *path, const char *value) {
    int fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0600);
    CHECK(fd >= 0);
    if (fd >= 0) {
        CHECK(write(fd, value, strlen(value)) == (ssize_t)strlen(value));
        close(fd);
    }
}
static void path(char *dst, const char *root, const char *part) {
    CHECK(snprintf(dst, 1024, "%s/%s", root, part) < 1024);
}
static void profile_fixture(const char *base, char *sys, char *debug, char *rate) {
    char p[1024];
    path(sys, base, "sys");
    CHECK(!mkdir(sys, 0700));
    path(debug, base, "debug");
    CHECK(!mkdir(debug, 0700));
    path(p, sys, "iio:device7");
    CHECK(!mkdir(p, 0700));
    path(p, sys, "iio:device2");
    CHECK(!mkdir(p, 0700));
    path(p, sys, "iio:device4");
    CHECK(!mkdir(p, 0700));
    path(p, sys, "iio:device4/name");
    write_file(p, "cf-ad9361-dds-core-lpc\n");
    path(p, sys, "iio:device4/buffer");
    CHECK(!mkdir(p, 0700));
    path(p, sys, "iio:device4/buffer/enable");
    write_file(p, "0\n");
    path(p, sys, "iio:device7/name");
    write_file(p, "cf-ad9361-lpc\n");
    path(p, sys, "iio:device2/name");
    write_file(p, "ad9361-phy\n");
    path(rate, sys, "iio:device2/in_voltage_sampling_frequency");
    write_file(rate, "4000000\n");
    path(p, sys, "iio:device2/in_voltage_filter_fir_en");
    write_file(p, "0\n");
    path(p, sys, "iio:device2/out_altvoltage0_RX_LO_frequency");
    write_file(p, "2424000000\n");
    path(p, sys, "iio:device2/in_voltage0_gain_control_mode");
    write_file(p, "manual\n");
    path(p, sys, "iio:device2/in_voltage0_hardwaregain");
    write_file(p, "20.000000 dB\n");
}
static void profile_tests(const char *sys, const char *debug, const char *rate) {
    sle_pl_io_profile p;
    reset();
    CHECK(!sle_pl_io_profile_read(sys, debug, 2424, &p));
    CHECK(selector_writes == 18 && p.sample_rate == 4000000);
    write_file(rate, "30720000\n");
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    write_file(rate, "4000000\n");
    CHECK(sle_pl_io_profile_read(sys, debug, 2426, &p) < 0);
    const uint32_t masks[] = {1, 0x10, 0x20, 0x40, 0x100};
    for (unsigned i = 0; i < sizeof(masks) / sizeof(masks[0]); i++) {
        reset();
        registers[0][0] ^= masks[i];
        CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    }
    reset();
    registers[2][0] |= 1;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    reset();
    registers[0][2] ^= 1;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    reset();
    registers[1][3] = 9;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    reset();
    registers[0][1] = 0x10000;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    reset();
    phy_bist = 9;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    reset();
    phy_bist = 256;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    reset();
    phy_observe = 1;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    reset();
    phy_observe = 0x80;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    /* Offset is applied even when the DC-filter-enable control bit is zero. */
    for (unsigned i = 0; i < 4; i++) {
        reset();
        registers[i][1] = 0xffff0000;
        CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    }
    reset();
    registers[0][1] = 0xffff;
    CHECK(!sle_pl_io_profile_read(sys, debug, 2424, &p));
    reset();
    fail_dra = 1;
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    char name[1024];
    path(name, sys, "iio:device7/buffer");
    CHECK(!mkdir(name, 0700));
    reset();
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0 && !selector_writes);
    CHECK(!rmdir(name));
    path(name, sys, "iio:device4/buffer/enable");
    write_file(name, "1\n");
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    write_file(name, "0\n");
    path(name, sys, "iio:device7/in_voltage_sampling_frequency_available");
    write_file(name, "1 8\n");
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    CHECK(!unlink(name));
    path(name, sys, "iio:device8");
    CHECK(!mkdir(name, 0700));
    path(name, sys, "iio:device8/name");
    write_file(name, "ad9361-phy\n");
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    CHECK(!unlink(name));
    path(name, sys, "iio:device8");
    CHECK(!rmdir(name));
    path(name, sys, "iio:device2/in_voltage_filter_fir_en");
    write_file(name, "1\n");
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    write_file(name, "0\n");
    reset();
    CHECK(!sle_pl_io_profile_read(sys, debug, 2424, &p) && p.gain_manual && p.gain_mdb == 20000);
    path(name, sys, "iio:device2/in_voltage0_gain_control_mode");
    write_file(name, "slow_attack\n");
    CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    write_file(name, "manual\n");
    path(name, sys, "iio:device2/in_voltage0_hardwaregain");
    const char *gains[] = {"-1.500000 dB\n", "7 dB\n"};
    const int32_t mdb[] = {-1500, 7000};
    for (unsigned i = 0; i < 2; i++) {
        write_file(name, gains[i]);
        CHECK(!sle_pl_io_profile_read(sys, debug, 2424, &p) && p.gain_mdb == mdb[i]);
    }
    const char *bad[] =
        {"20.000000\n", "dB\n", "20.0 dBm\n", "+20 dB\n", "20. dB\n", "-.5 dB\n", ""};
    for (unsigned i = 0; i < sizeof(bad) / sizeof(*bad); i++) {
        write_file(name, bad[i]);
        CHECK(sle_pl_io_profile_read(sys, debug, 2424, &p) < 0);
    }
    write_file(name, "20.000000 dB\n");
}
static void schedule_tests(void) {
    schedule_calls = 0;
    CHECK(!sle_pl_io_scan_schedule(-1, 0) && !schedule_calls);
    CHECK(sle_pl_io_scan_schedule(-2, 0) < 0 && !schedule_calls);
    CHECK(sle_pl_io_scan_schedule(CPU_SETSIZE, 80) < 0 && !schedule_calls);
    CHECK(sle_pl_io_scan_schedule(1, 100) < 0 && !schedule_calls);
    schedule_failure = 0;
    CHECK(!sle_pl_io_scan_schedule(1, 80) && schedule_calls == 5 && CPU_ISSET(1, &schedule_cpu)
          && schedule_param.sched_priority == 80);
    for (int i = 1; i <= 8; i++) {
        schedule_failure = i;
        schedule_calls = 0;
        CHECK(sle_pl_io_scan_schedule(1, 80) < 0 && schedule_calls > 0);
    }
    schedule_failure = 0;
}
struct hits {
    unsigned good;
    uint64_t first;
};
static void found(const sle_found_frame_t *f, void *user) {
    struct hits *h = user;
    if (!f->frame.crc12_ok || !f->frame.crc24_ok)
        return;
    CHECK(f->frame.payload_len == 32 && f->frame.payload[0] == 7
          && f->frame.payload[31] == (uint8_t)(7 + 31 * 31));
    h->good++;
    h->first = f->sample_index;
}
static void scanner_tests(const char *out) {
    uint8_t payload[32], bits[1024], preamble[1034];
    for (unsigned i = 0; i < 32; i++)
        payload[i] = (uint8_t)(7 + 31 * i);
    size_t n = sle_encode_broadcast(bits, payload, 32, 77, 1, 1, 0);
    CHECK(n > 0);
    n = sle_gfsk_with_preamble(bits, n, preamble, sizeof(preamble));
    CHECK(n > 0);
    int16_t source[4096 * 2] = {0};
    sle_gfsk_cfg_t cfg;
    sle_gfsk_default(&cfg, 4000000);
    cfg.amplitude = 1500;
    CHECK(sle_gfsk_mod(&cfg, preamble, n, 0, source + 512 * 2, 4096 - 512) > 0);
    sle_pl_io_scan *scan = calloc(1, sizeof(*scan));
    CHECK(scan != NULL);
    if (!scan)
        return;
    struct hits h = {0};
    CHECK(!sle_pl_io_scan_init(scan, 9, 2424, 77, found, &h));
    sle_pl_io_record_state state;
    sle_pl_io_record_init(&state, 9);
    int16_t iq[2048];
    char name[1024];
    path(name, out, "broadcast.records");
    int fd = open(name, O_CREAT | O_EXCL | O_WRONLY, 0600);
    CHECK(fd >= 0);
    for (unsigned seq = 0; seq < 4; seq++) {
        record(wire, 9, seq, 5, source + seq * 2048);
        if (fd >= 0)
            CHECK(write(fd, wire, sizeof(wire)) == (ssize_t)sizeof(wire));
        CHECK(!sle_pl_io_record_decode(&state, wire, sizeof(wire), iq));
        CHECK(!sle_pl_io_scan_iq(scan, iq, &state.last));
    }
    if (fd >= 0)
        close(fd);
    sle_demod_channel_finish(&scan->demod);
    CHECK(h.good == 1 && h.first > 512 && h.first < 1024);
    CHECK(scan->records == 4);
    CHECK(!sle_pl_io_scan_init(scan, 10, 2424, 77, found, &h));
    CHECK(scan->records == 0 && !scan->demod.have_sample_counter && scan->demod.npend == 0);
    CHECK(sle_pl_io_scan_iq(scan, iq, &state.last) < 0
          && scan->records == 0); /* No old epoch in new session. */
    CHECK(!sle_pl_io_scan_init(scan, 9, 2424, 77, found, &h));
    sle_pl_io_meta m = {9, 1, 1024, 2047, 7, 0};
    CHECK(sle_pl_io_scan_iq(scan, iq, &m) < 0 && scan->demod.stats.samples_processed == 0);
    m = (sle_pl_io_meta){9, 0, 0, 1023, 5, 0};
    CHECK(sle_pl_io_scan_iq(scan, iq, &m) < 0);
    h = (struct hits){0};
    CHECK(!sle_pl_io_scan_init(scan, 9, 2424, 77, found, &h));
    CHECK(!sle_pl_io_scan_set_initial_prefix(scan, 1));
    sle_pl_io_record_init(&state, 9);
    state.allow_initial_prefix = 1;
    for (unsigned seq = 0; seq < 4; seq++) {
        record(wire, 9, seq + 3, seq ? 5 : 7, source + seq * 2048);
        CHECK(!sle_pl_io_record_decode(&state, wire, sizeof(wire), iq));
        CHECK(!sle_pl_io_scan_iq(scan, iq, &state.last));
    }
    sle_demod_channel_finish(&scan->demod);
    CHECK(h.good == 1 && h.first > 3584 && h.first < 4096 && scan->records == 4
          && scan->next_sequence == 7);
    CHECK(sle_pl_io_scan_set_initial_prefix(scan, 0) < 0);
    m = (sle_pl_io_meta){9, 8, 8192, 9215, 7, 0};
    CHECK(sle_pl_io_scan_iq(scan, iq, &m) < 0);
    for (unsigned bad = 0; bad < 5; bad++) {
        CHECK(!sle_pl_io_scan_init(scan, 9, 2424, 77, found, &h));
        CHECK(!sle_pl_io_scan_set_initial_prefix(scan, 1));
        m = (sle_pl_io_meta){9, 1, 1024, 2047, 7, 0};
        if (bad == 0)
            m.flags = 5;
        if (bad == 1)
            m.base = UINT64_MAX;
        if (bad == 2)
            m.epoch = 8;
        if (bad == 3)
            m.first = 0;
        if (bad == 4) {
            CHECK(!sle_pl_io_scan_iq(scan, iq, &m));
            m = (sle_pl_io_meta){9, 2, 2048, 3071, 5, 1};
        }
        CHECK(sle_pl_io_scan_iq(scan, iq, &m) < 0);
    }
    CHECK(sle_pl_io_scan_init(scan, 9, 2424, 128, found, &h) < 0);
    free(scan);
}
/* Actual lossless storage and gzip, using ordinary bytes, no device fixture. */
static void long_storage_tests(const char *base) {
    sle_pl_io_store s = {0};
    unsigned char input[4096] = {0}, output[4096];
    CHECK(!sle_pl_io_store_open(&s, 288000, sizeof input));
    for (unsigned k = 0; k < 288000; k++) {
        memcpy(input, &k, sizeof k);
        if (sle_pl_io_store_put(&s, input)) {
            CHECK(0);
            break;
        }
    }
    CHECK(s.count == 288000 && s.used < s.capacity);
    for (unsigned k = 0; k < s.count; k += 997) {
        memcpy(input, &k, sizeof k);
        CHECK(!sle_pl_io_store_get(&s, k, output) && !memcmp(input, output, sizeof input));
    }
    CHECK(sle_pl_io_store_put(&s, input) == -1);
    CHECK(sle_pl_io_store_get(&s, s.count, output) == -1);
    s.arena[0] ^= 255;
    CHECK(sle_pl_io_store_get(&s, 0, output) == -1);
    sle_pl_io_store_close(&s);
    CHECK(!sle_pl_io_store_open(&s, 1, sizeof input));
    s.capacity = 1;
    CHECK(sle_pl_io_store_put(&s, input) == -1 && !s.count);
    sle_pl_io_store_close(&s);
    char path[2048];
    snprintf(path, sizeof path, "%s/long-log.gz", base);
    FILE *f = sle_pl_io_log_open(path, 1);
    CHECK(f != NULL);
    if (f) {
        CHECK(fwrite(input, 1, sizeof input, f) == sizeof input && !fclose(f));
        gzFile gz = gzopen(path, "rb");
        CHECK(gz != NULL);
        if (gz) {
            CHECK(gzread(gz, output, sizeof output) == sizeof output
                  && !memcmp(input, output, sizeof input) && gzclose(gz) == Z_OK);
        }
        unlink(path);
    }
}
/* Pure phase 9 boundaries; no ioctl fixture or simulated radio added. */
static void retained_contract_cases(void) {
    struct slio_caps caps = {.bound_valid = htole32(1)};
    CHECK(!sle_io_caps_bound(&caps)); /* A timing bound is not a binding. */
    caps.bound_valid = 0;
    caps.profile_id = htole32(SLIO_EXPERIMENTAL_PHY_1M);
    CHECK(sle_io_caps_bound(&caps)); /* Retention needs no timing guarantee. */
    radio_cal cal = {.valid = 1, .last_sample = 100};
    int64_t ttl = RADIO_FS / 4;
    CHECK(sle_pl_io_retained_cal_interval(&cal, 100, 100, 100 + ttl, ttl));
    CHECK(!sle_pl_io_retained_cal_interval(&cal, 100, 100, 101 + ttl, ttl));
    CHECK(!sle_pl_io_retained_cal_interval(&cal, 100, 99, 200, ttl));
    CHECK(!sle_pl_io_retained_cal_interval(&cal, 99, 100, 200, ttl));
    CHECK(!sle_pl_io_retained_cal_interval(&cal, 101 + ttl, 100, 200, ttl));
    CHECK(!sle_pl_io_retained_cal_interval(&cal, 100, 200, 199, ttl));
    cal.last_sample = INT64_MAX - ttl + 1;
    CHECK(!sle_pl_io_retained_cal_interval(&cal, cal.last_sample, cal.last_sample, INT64_MAX, ttl));
    cal = (radio_cal){.last_sample = 100};
    CHECK(!sle_pl_io_retained_cal_interval(&cal, 100, 100, 200, ttl));
    struct sle_io_backend b = {.session = 3,
                               .epoch = 7,
                               .profile_gen = 2,
                               .event_command = 50,
                               .event_id = 9,
                               .context = 8,
                               .command = 80};
    struct slio_result unknown = {
        .h = {.kind = htole16(SLIO_RESULT),
              .schema = htole16(SLIO_SCHEMA),
              .bytes = htole32(sizeof(unknown)),
              .session_id = htole64(3),
              .epoch = htole64(7),
              .profile_gen = htole32(2),
              .domain_id = htole32(SLIO_DOMAIN_PREPACK),
              .command_id = htole64(50),
              .object_id = htole64(9),
              .object_gen = htole32(1)},
        .context_ref = {.id = htole64(8), .generation = htole32(1), .kind = htole16(SLIO_CONTEXT)},
        .result_id = htole64(41),
        .result_kind = htole16(SLIO_RESULT_EVENT),
        .status = htole16(SLIO_UNKNOWN),
        .producer = htole32(SLIO_PRODUCER_DRIVER),
        .reason = htole32(SLIO_REASON_IO_FAULT)};
    CHECK(sle_io_retained_result_valid(&b, &unknown, sizeof(unknown)));
    unknown.first_sample = htole64(123);
    CHECK(!sle_io_retained_result_valid(&b, &unknown, sizeof(unknown)));
    unknown.first_sample = 0;
    unknown.valid_flags = htole32(SLIO_VALID_FIRST);
    CHECK(!sle_io_retained_result_valid(&b, &unknown, sizeof(unknown)));
    unknown.valid_flags = 0;
    unknown.h.session_id = htole64(4);
    CHECK(!sle_io_retained_result_valid(&b, &unknown, sizeof(unknown)));
    unknown.h.session_id = htole64(3);
    unknown.status = htole16(SLIO_OK);
    CHECK(!sle_io_retained_result_valid(&b, &unknown, sizeof(unknown)));
    struct slio_control query = sle_io_retained_control(
        &b,
        SLIO_FETCH_STOP,
        (struct slio_ref){.id = htole64(77), .generation = htole32(1), .kind = htole16(SLIO_STOP)});
    CHECK(!query.h.command_id && !query.h.object_id && b.command == 80
          && query.target.id == htole64(77));
}
int main(int argc, char **argv) {
    retained_contract_cases();
    if (argc != 2)
        return 2;
    char base[1024], sys[1024], debug[1024], rate[1024];
    CHECK(snprintf(base, sizeof(base), "%s/profile-XXXXXX", argv[1]) < (int)sizeof(base));
    CHECK(mkdtemp(base) != NULL);
    long_storage_tests(base);
    parser_tests();
    initial_prefix_tests();
    profile_fixture(base, sys, debug, rate);
    profile_tests(sys, debug, rate);
    schedule_tests();
    scanner_tests(argv[1]);
    printf(
        "{\"checks\":%u,\"failures\":%u,\"scope\":\"Offline PL record decoding, synthetic broadcast scanning and PHY profile checks\"}\n",
        checks,
        failures);
    return failures ? 1 : 0;
}
