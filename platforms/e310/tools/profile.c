// SPDX-License-Identifier: AGPL-3.0-only
/* Static first-board helper; retained ADC debugfs API, no physical MMIO. */
#define _POSIX_C_SOURCE 200809L
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#define PATH_MAX_LOCAL 1024
struct backend {
    int (*get_fir)(void *, unsigned *);
    int (*set_fir)(void *, unsigned);
    int (*get_reg)(void *, unsigned, uint32_t *);
    int (*set_reg)(void *, unsigned, uint32_t);
    int (*get_frequency)(void *, unsigned *);
    void *data;
};
struct profile_result {
    unsigned fir_before, sampling_frequency_hz;
    uint32_t before[4], after[4];
};
static int configure(struct backend *b, struct profile_result *result) {
    if (b->get_fir(b->data, &result->fir_before) || result->fir_before > 1)
        return -1;
    /* Read every required register before the first mutating write. */
    for (unsigned i = 0; i < 4; i++)
        if (b->get_reg(b->data, i, &result->before[i]))
            return -1;
    if (b->set_fir(b->data, 0))
        return -1;
    unsigned fir;
    if (b->get_fir(b->data, &fir) || fir)
        return -1;
    /* A PHY FIR write can change clock chain/tuning. Read ADC state again. */
    for (unsigned i = 0; i < 4; i++)
        if (b->get_reg(b->data, i, &result->before[i]))
            return -1;
    for (unsigned i = 0; i < 4; i++) {
        uint32_t wanted = i < 2 ? (result->before[i] | 1) : (result->before[i] & ~1U);
        if (b->set_reg(b->data, i, wanted))
            return -1;
    }
    for (unsigned i = 0; i < 4; i++) {
        uint32_t wanted = i < 2 ? (result->before[i] | 1) : (result->before[i] & ~1U);
        if (b->get_reg(b->data, i, &result->after[i]) || result->after[i] != wanted)
            return -1;
    }
    if (b->get_frequency(b->data, &result->sampling_frequency_hz) || !result->sampling_frequency_hz)
        return -1;
    return 0;
}
static int read_text(const char *path, char *buf, size_t size) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;
    ssize_t n = read(fd, buf, size - 1);
    int saved = errno;
    close(fd);
    errno = saved;
    if (n <= 0 || n == (ssize_t)size - 1)
        return -1;
    buf[n] = 0;
    size_t len = strlen(buf);
    while (len && (buf[len - 1] == '\n' || buf[len - 1] == '\r'))
        buf[--len] = 0;
    return 0;
}
static int write_text(const char *path, const char *text) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;
    size_t n = strlen(text);
    ssize_t wrote = write(fd, text, n);
    int saved = errno;
    close(fd);
    errno = saved;
    return wrote == (ssize_t)n ? 0 : -1;
}
static int number(const char *text, uint32_t *out) {
    char *end;
    errno = 0;
    unsigned long v = strtoul(text, &end, 0);
    while (*end == ' ' || *end == '\n')
        end++;
    if (errno || end == text || *end || v > UINT32_MAX)
        return -1;
    *out = (uint32_t)v;
    return 0;
}
static int join(char *dst, const char *parent, const char *name) {
    int n = snprintf(dst, PATH_MAX_LOCAL, "%s/%s", parent, name);
    return n < 0 || n >= PATH_MAX_LOCAL ? -1 : 0;
}
struct paths {
    char fir[PATH_MAX_LOCAL], dra[PATH_MAX_LOCAL], frequency[PATH_MAX_LOCAL];
};
static int get_fir(void *data, unsigned *out) {
    struct paths *p = data;
    char buf[64];
    uint32_t v;
    if (read_text(p->fir, buf, sizeof(buf)) || number(buf, &v))
        return -1;
    *out = v;
    return 0;
}
static int get_frequency(void *data, unsigned *out) {
    struct paths *p = data;
    char buf[64];
    uint32_t v;
    if (read_text(p->frequency, buf, sizeof(buf)) || number(buf, &v) || !v)
        return -1;
    *out = v;
    return 0;
}
static int set_fir(void *data, unsigned value) {
    struct paths *p = data;
    (void)value;
    return write_text(p->fir, "0\n");
}
static int get_reg(void *data, unsigned channel, uint32_t *out) {
    struct paths *p = data;
    char selector[32], buf[64];
    snprintf(selector, sizeof(selector), "0x%08x\n", 0x80000400U + channel * 64);
    if (write_text(p->dra, selector) || read_text(p->dra, buf, sizeof(buf)))
        return -1;
    return number(buf, out);
}
static int set_reg(void *data, unsigned channel, uint32_t value) {
    struct paths *p = data;
    char text[64];
    snprintf(text, sizeof(text), "0x%08x 0x%08x\n", 0x80000400U + channel * 64, value);
    return write_text(p->dra, text);
}
static int exists(const char *path) {
    struct stat st;
    if (!stat(path, &st))
        return 1;
    return errno == ENOENT ? 0 : -1;
}
static int find_device(const char *sysfs, const char *expected, char *out) {
    DIR *d = opendir(sysfs);
    if (!d)
        return -1;
    struct dirent *entry;
    unsigned found = 0;
    int ret = -1;
    while ((entry = readdir(d))) {
        if (strncmp(entry->d_name, "iio:device", 10))
            continue;
        char device[PATH_MAX_LOCAL], namepath[PATH_MAX_LOCAL], name[128];
        if (join(device, sysfs, entry->d_name) || join(namepath, device, "name")
            || read_text(namepath, name, sizeof(name)))
            goto done;
        if (!strcmp(name, expected)) {
            if (++found != 1)
                goto done;
            if (join(out, sysfs, entry->d_name))
                goto done;
        }
    }
    if (found == 1)
        ret = 0;
done:
    closedir(d);
    return ret;
}
static int owner_unbound(const char *modules, const char *drivers) {
    char path[PATH_MAX_LOCAL];
    if (join(path, modules, "sle_pl_io_rx") || exists(path) != 0)
        return -1;
    if (join(path, drivers, "sle-pl_io-rx-record"))
        return -1;
    DIR *d = opendir(path);
    if (!d)
        return errno == ENOENT ? 0 : -1;
    struct dirent *entry;
    int ret = 0;
    while ((entry = readdir(d))) {
        if (!strcmp(entry->d_name, "module") || entry->d_name[0] == '.')
            continue;
        char file[PATH_MAX_LOCAL];
        struct stat st;
        if (join(file, path, entry->d_name) || lstat(file, &st)) {
            ret = -1;
            break;
        }
        if (S_ISLNK(st.st_mode)) {
            ret = -1;
            break;
        }
    }
    closedir(d);
    return ret;
}
static int preflight(const char *sysfs,
                     const char *debug,
                     const char *modules,
                     const char *drivers,
                     struct paths *p) {
    char adc[PATH_MAX_LOCAL], phy[PATH_MAX_LOCAL], path[PATH_MAX_LOCAL];
    if (owner_unbound(modules, drivers))
        return -1;
    if (find_device(sysfs, "cf-ad9361-lpc", adc) || find_device(sysfs, "ad9361-phy", phy))
        return -1;
    if (join(path, adc, "buffer") || exists(path) != 0)
        return -1;
    if (join(path, adc, "in_voltage_sampling_frequency_available") || exists(path) != 0)
        return -1;
    if (join(p->fir, phy, "in_voltage_filter_fir_en")
        || join(p->frequency, phy, "in_voltage_sampling_frequency"))
        return -1;
    const char *name = strrchr(adc, '/');
    return !name || join(path, debug, name + 1) || join(p->dra, path, "direct_reg_access") ? -1 : 0;
}
/* The PL_IO scanner requires manual RX1 gain. Leave FIR, ADC registers and
 * sample rate unchanged. Readback accepts "N", "N dB" or "N.000000 dB". */
static int gain_readback(const char *text, unsigned db) {
    char *end;
    errno = 0;
    if (text[0] < '0' || text[0] > '9')
        return -1;
    unsigned long v = strtoul(text, &end, 10);
    if (errno || v != db)
        return -1;
    if (*end == '.') {
        end++;
        if (*end < '0' || *end > '9')
            return -1;
        while (*end == '0')
            end++;
    }
    return *end && strcmp(end, " dB") ? -1 : 0;
}
static int owner_unbound(const char *modules, const char *drivers);
/* Gain is a separate pre-bind step, like the full profile: never change the
 * input of a running PL_IO owner. */
static int set_gain(const char *sysfs, const char *modules, const char *drivers, unsigned db) {
    char phy[PATH_MAX_LOCAL], mode[PATH_MAX_LOCAL], gain[PATH_MAX_LOCAL], text[64];
    if (db > 73 || owner_unbound(modules, drivers) || find_device(sysfs, "ad9361-phy", phy)
        || join(mode, phy, "in_voltage0_gain_control_mode")
        || join(gain, phy, "in_voltage0_hardwaregain"))
        return -1;
    if (write_text(mode, "manual\n") || read_text(mode, text, sizeof(text))
        || strcmp(text, "manual"))
        return -1;
    snprintf(text, sizeof(text), "%u\n", db);
    if (write_text(gain, text) || read_text(gain, text, sizeof(text)))
        return -1;
    return gain_readback(text, db);
}
static int take_lock(const char *path) {
    int fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0)
        return -1;
    if (flock(fd, LOCK_EX | LOCK_NB)) {
        close(fd);
        return -1;
    }
    return fd;
}
struct fake {
    unsigned fir, reads, writes, fir_writes;
    uint32_t regs[4];
    int fail_read;
    bool bad_readback, frequency_fail;
};
static int fget_fir(void *p, unsigned *v) {
    struct fake *f = p;
    *v = f->fir;
    return 0;
}
static int fset_fir(void *p, unsigned v) {
    struct fake *f = p;
    f->fir = v;
    f->fir_writes++;
    return 0;
}
static int fget_reg(void *p, unsigned i, uint32_t *v) {
    struct fake *f = p;
    if ((int)++f->reads == f->fail_read)
        return -1;
    *v = f->regs[i];
    if (f->bad_readback && f->writes)
        *v ^= 1;
    return 0;
}
static int fget_frequency(void *p, unsigned *v) {
    struct fake *f = p;
    if (f->frequency_fail)
        return -1;
    *v = 6000000;
    return 0;
}
static int fset_reg(void *p, unsigned i, uint32_t v) {
    struct fake *f = p;
    f->writes++;
    f->regs[i] = v;
    return 0;
}
static int selftest(void) {
    unsigned tests = 0, failures = 0;
    struct fake f;
    struct profile_result result;
    struct backend b = {fget_fir, fset_fir, fget_reg, fset_reg, fget_frequency, &f};
#define CHECK(c)                                                                                   \
    do {                                                                                           \
        tests++;                                                                                   \
        if (!(c))                                                                                  \
            failures++;                                                                            \
    } while (0)
    memset(&f, 0, sizeof(f));
    f.fir = 1;
    for (unsigned i = 0; i < 4; i++)
        f.regs[i] = 0x50 | (i & 1);
    CHECK(configure(&b, &result) == 0 && f.writes == 4 && f.regs[0] == 0x51 && f.regs[1] == 0x51
          && f.regs[2] == 0x50 && f.regs[3] == 0x50 && result.sampling_frequency_hz == 6000000);
    for (int fail = 1; fail <= 4; fail++) {
        memset(&f, 0, sizeof(f));
        f.fir = 1;
        f.fail_read = fail;
        CHECK(configure(&b, &result) < 0 && !f.writes && !f.fir_writes);
    }
    memset(&f, 0, sizeof(f));
    f.fir = 2;
    CHECK(configure(&b, &result) < 0 && !f.writes && !f.fir_writes);
    memset(&f, 0, sizeof(f));
    f.fir = 1;
    f.fail_read = 7;
    CHECK(configure(&b, &result) < 0 && !f.writes);
    memset(&f, 0, sizeof(f));
    f.fir = 1;
    f.bad_readback = true;
    CHECK(configure(&b, &result) < 0);
    memset(&f, 0, sizeof(f));
    f.fir = 1;
    f.frequency_fail = true;
    CHECK(configure(&b, &result) < 0);
    uint32_t v;
    CHECK(number("invalid", &v) < 0);
    CHECK(number("0x51 trailing", &v) < 0);
    CHECK(number("0x51", &v) == 0 && v == 0x51);
    char dir[] = "/tmp/sle-pl_io-profile-fs-XXXXXX";
    if (!mkdtemp(dir))
        return 1;
    char sysfs[PATH_MAX_LOCAL], debug[PATH_MAX_LOCAL], modules[PATH_MAX_LOCAL],
        drivers[PATH_MAX_LOCAL], adc[PATH_MAX_LOCAL], phy[PATH_MAX_LOCAL], pathbuf[PATH_MAX_LOCAL];
    join(sysfs, dir, "sysfs");
    join(debug, dir, "debug");
    join(modules, dir, "modules");
    join(drivers, dir, "drivers");
    mkdir(sysfs, 0700);
    mkdir(debug, 0700);
    mkdir(modules, 0700);
    mkdir(drivers, 0700);
    join(adc, sysfs, "iio:device1");
    join(phy, sysfs, "iio:device0");
    mkdir(adc, 0700);
    mkdir(phy, 0700);
    join(pathbuf, adc, "name");
    int nfd = open(pathbuf, O_CREAT | O_WRONLY, 0600);
    if (nfd < 0)
        return 1;
    if (write(nfd, "cf-ad9361-lpc\n", 14) != 14)
        failures++;
    close(nfd);
    join(pathbuf, phy, "name");
    nfd = open(pathbuf, O_CREAT | O_WRONLY, 0600);
    if (nfd < 0)
        return 1;
    if (write(nfd, "ad9361-phy\n", 11) != 11)
        failures++;
    close(nfd);
    struct paths paths;
    CHECK(preflight(sysfs, debug, modules, drivers, &paths) == 0);
    join(pathbuf, adc, "buffer");
    mkdir(pathbuf, 0700);
    CHECK(preflight(sysfs, debug, modules, drivers, &paths) < 0);
    rmdir(pathbuf);
    join(pathbuf, modules, "sle_pl_io_rx");
    mkdir(pathbuf, 0700);
    CHECK(preflight(sysfs, debug, modules, drivers, &paths) < 0);
    rmdir(pathbuf);
    join(pathbuf, adc, "in_voltage_sampling_frequency_available");
    nfd = open(pathbuf, O_CREAT | O_WRONLY, 0600);
    if (nfd < 0)
        return 1;
    close(nfd);
    CHECK(preflight(sysfs, debug, modules, drivers, &paths) < 0);
    unlink(pathbuf);
    join(pathbuf, adc, "name");
    unlink(pathbuf);
    CHECK(preflight(sysfs, debug, modules, drivers, &paths) < 0);
    join(pathbuf, phy, "name");
    unlink(pathbuf);
    rmdir(adc);
    rmdir(phy);
    rmdir(sysfs);
    rmdir(debug);
    rmdir(modules);
    rmdir(drivers);
    rmdir(dir);
    CHECK(!gain_readback("20.000000 dB", 20) && !gain_readback("20", 20)
          && !gain_readback("20 dB", 20));
    CHECK(gain_readback("21.000000 dB", 20) < 0 && gain_readback("20.500000 dB", 20) < 0
          && gain_readback("20.000000 dBm", 20) < 0 && gain_readback("-20 dB", 20) < 0
          && gain_readback("20.", 20) < 0);
    char gdir[] = "/tmp/sle-pl_io-profile-gain-XXXXXX";
    if (!mkdtemp(gdir))
        return 1;
    char gphy[PATH_MAX_LOCAL], gfile[PATH_MAX_LOCAL], gtext[64];
    join(gphy, gdir, "iio:device0");
    mkdir(gphy, 0700);
    join(gfile, gphy, "name");
    nfd = open(gfile, O_CREAT | O_WRONLY, 0600);
    if (nfd < 0)
        return 1;
    if (write(nfd, "ad9361-phy\n", 11) != 11)
        failures++;
    close(nfd);
    char gmode[PATH_MAX_LOCAL], ggain[PATH_MAX_LOCAL];
    join(gmode, gphy, "in_voltage0_gain_control_mode");
    join(ggain, gphy, "in_voltage0_hardwaregain");
    nfd = open(gmode, O_CREAT | O_WRONLY, 0600);
    if (nfd < 0)
        return 1;
    close(nfd);
    nfd = open(ggain, O_CREAT | O_WRONLY, 0600);
    if (nfd < 0)
        return 1;
    close(nfd);
    char gmods[PATH_MAX_LOCAL], gdrv[PATH_MAX_LOCAL];
    join(gmods, gdir, "modules");
    join(gdrv, gdir, "drivers");
    mkdir(gmods, 0700);
    mkdir(gdrv, 0700);
    CHECK(set_gain(gdir, gmods, gdrv, 20) == 0 && !read_text(gmode, gtext, sizeof(gtext))
          && !strcmp(gtext, "manual") && !read_text(ggain, gtext, sizeof(gtext))
          && !strcmp(gtext, "20"));
    CHECK(set_gain(gdir, gmods, gdrv, 74) < 0);
    char gowner[PATH_MAX_LOCAL];
    join(gowner, gmods, "sle_pl_io_rx");
    mkdir(gowner, 0700);
    nfd = open(gmode, O_WRONLY | O_TRUNC);
    if (nfd < 0)
        return 1;
    close(nfd);
    CHECK(set_gain(gdir, gmods, gdrv, 20) < 0 && read_text(gmode, gtext, sizeof(gtext)) < 0);
    rmdir(gowner); /* Loaded owner: no write at all. */
    unlink(gmode);
    unlink(ggain);
    unlink(gfile);
    rmdir(gphy);
    rmdir(gmods);
    rmdir(gdrv);
    rmdir(gdir);
    char path[] = "/tmp/sle-pl_io-profile-selftest-XXXXXX";
    int temp = mkstemp(path);
    if (temp < 0)
        return 1;
    close(temp);
    int a = take_lock(path), c = take_lock(path);
    CHECK(a >= 0 && c < 0);
    if (a >= 0)
        close(a);
    if (c >= 0)
        close(c);
    unlink(path);
    printf(
        "{\"profile_selftest_checks\":%u,\"failures\":%u,\"scope\":\"actual C configure function with fake register API; real flock and numeric parsing\"}\n",
        tests,
        failures);
    return failures ? 1 : 0;
}
int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--selftest"))
        return selftest();
    int gain = (argc == 3 || argc == 6) && !strcmp(argv[1], "--rx-gain-db");
    if (argc != 1 && argc != 6 && !gain) {
        fprintf(
            stderr,
            "usage: %s [SYSFS DEBUGFS MODULE_ROOT DRIVER_ROOT LOCKFILE] | --rx-gain-db DB [SYSFS MODULE_ROOT DRIVER_ROOT] | --selftest\n",
            argv[0]);
        return 2;
    }
    if (geteuid() != 0) {
        fprintf(stderr, "root required\n");
        return 2;
    }
    if (gain) {
        uint32_t db;
        if (number(argv[2], &db) || db > 73) {
            fprintf(stderr, "gain must be 0..73 dB\n");
            return 2;
        }
        int lock = take_lock("/run/sle-pl_io-profile.lock");
        if (lock < 0) {
            perror("profile lock");
            return 1;
        }
        int ret =
            argc == 6
                ? set_gain(argv[3], argv[4], argv[5], db)
                : set_gain("/sys/bus/iio/devices", "/sys/module", "/sys/bus/platform/drivers", db);
        close(lock);
        if (ret) {
            fprintf(stderr, "PL_IO owner loaded/bound, or manual RX1 gain write/readback failed\n");
            return 1;
        }
        printf(
            "{\"rx1_gain_control_mode\":\"manual\",\"rx1_hardwaregain_db\":%u,\"scope\":\"PHY sysfs readback only; no FIR/ADC/rate writes\"}\n",
            db);
        return 0;
    }
    const char *sysfs = argc == 6 ? argv[1] : "/sys/bus/iio/devices";
    const char *debug = argc == 6 ? argv[2] : "/sys/kernel/debug/iio";
    const char *modules = argc == 6 ? argv[3] : "/sys/module";
    const char *drivers = argc == 6 ? argv[4] : "/sys/bus/platform/drivers";
    const char *lockpath = argc == 6 ? argv[5] : "/run/sle-pl_io-profile.lock";
    struct paths p;
    int lock = take_lock(lockpath);
    if (lock < 0) {
        perror("profile lock");
        return 1;
    }
    int ret = 1;
    if (preflight(sysfs, debug, modules, drivers, &p)) {
        fprintf(
            stderr,
            "owner busy, wrong DT/IIO identity, old buffer/decimation attribute or unreadable input: do not write profile\n");
        goto done;
    }
    struct backend b = {get_fir, set_fir, get_reg, set_reg, get_frequency, &p};
    struct profile_result result;
    if (configure(&b, &result)) {
        fprintf(stderr, "profile register/FIR operation or readback failed; do not bind owner\n");
        goto done;
    }
    printf(
        "{\"buffer_absent\":true,\"actual_enable_mask_readback\":3,\"ad9361_phy_fir_before\":%u,\"ad9361_phy_fir_readback\":0,\"phy_sampling_frequency_hz\":%u,\"adc_before\":[%u,%u,%u,%u],\"adc_after\":[%u,%u,%u,%u],\"scope\":\"locked driver readbacks; FPGA FIR separately fixed bypass; no RF calibration\"}\n",
        result.fir_before,
        result.sampling_frequency_hz,
        result.before[0],
        result.before[1],
        result.before[2],
        result.before[3],
        result.after[0],
        result.after[1],
        result.after[2],
        result.after[3]);
    ret = 0;
done:
    close(lock);
    return ret;
}
