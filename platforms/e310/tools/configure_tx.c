// SPDX-License-Identifier: AGPL-3.0-only
/* Select the DAC input before binding the PL_IO owner. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#define PHY "/sys/bus/iio/devices/iio:device0/"
#define DDS "/sys/bus/iio/devices/iio:device2/"
#define REG "/sys/kernel/debug/iio/iio:device2/direct_reg_access"
#define DT "/sys/firmware/devicetree/base/fpga-axi/"
static const unsigned select_reg[4] = {0x418, 0x458, 0x498, 0x4d8};

static int read_text(const char *path, char *out, size_t cap) {
    FILE *f = fopen(path, "re");
    if (!f)
        return -1;
    size_t n = fread(out, 1, cap - 1, f);
    int bad = ferror(f);
    if (fclose(f) || bad || !n || n == cap - 1)
        return -1;
    out[n] = 0;
    while (n && (out[n - 1] == '\n' || out[n - 1] == '\r' || out[n - 1] == '\0'))
        out[--n] = 0;
    return 0;
}
static int expect(const char *path, const char *wanted) {
    char value[128];
    if (read_text(path, value, sizeof(value)) || strcmp(value, wanted)) {
        fprintf(stderr, "unexpected readback: %s\n", path);
        return -1;
    }
    return 0;
}
static int absent(const char *path) {
    struct stat st;
    if (!lstat(path, &st)) {
        errno = EBUSY;
        return -1;
    }
    return errno == ENOENT ? 0 : -1;
}
static int marker(const char *path) {
    FILE *f = fopen(path, "re");
    if (!f)
        return -1;
    int bad = fgetc(f) != EOF || ferror(f);
    if (fclose(f))
        bad = 1;
    return bad ? -1 : 0;
}
static int owner_dt(void) {
    struct stat st;
    if (lstat(DT "sle-rx@43c10000", &st) || !S_ISDIR(st.st_mode)
        || absent(DT "dma-controller@7c400000") || absent(DT "dma-controller@7c420000")
        || expect(DT "sle-rx@43c10000/compatible", "sle,phy-frame")
        || marker(DT "sle-rx@43c10000/sle,production-rx")
        || marker(DT "sle-rx@43c10000/sle,production-tx"))
        return -1;
    return 1;
}
static int no_owner(void) {
    return absent("/sys/module/sle_pl_io_rx") || absent("/dev/sle-pl_io-rx-record")
                   || absent(DDS "buffer")
               ? -1
               : 0;
}
static int reg_write(unsigned addr, unsigned value) {
    if (no_owner())
        return -1;
    FILE *f = fopen(REG, "we");
    if (!f)
        return -1;
    int failed = fprintf(f, "0x%x 0x%x\n", addr, value) < 0;
    if (fclose(f))
        failed = 1;
    return failed ? -1 : 0;
}
static int reg_read(unsigned addr, unsigned *value) {
    FILE *f = fopen(REG, "we");
    if (!f)
        return -1;
    int failed = fprintf(f, "0x%x\n", addr) < 0;
    if (fclose(f))
        failed = 1;
    char text[128], *end;
    if (failed || read_text(REG, text, sizeof(text)))
        return -1;
    errno = 0;
    unsigned long v = strtoul(text, &end, 0);
    if (errno || *end || v > UINT32_MAX)
        return -1;
    *value = (unsigned)v;
    return 0;
}
static int zero_all(void) {
    int failed = 0;
    for (unsigned i = 0; i < 4; i++)
        if (reg_write(select_reg[i], 3))
            failed = 1;
    for (unsigned i = 0; i < 4; i++) {
        unsigned v;
        if (reg_read(select_reg[i], &v) || v != 3)
            failed = 1;
    }
    return failed ? -1 : 0;
}
int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "--select") && strcmp(argv[1], "--zero"))) {
        fprintf(stderr, "usage: %s --select|--zero\n", argv[0]);
        return 2;
    }
    if (geteuid() != 0) {
        fputs("root required\n", stderr);
        return 2;
    }
    int lock = open("/run/sle-pl_io-profile.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) {
        perror("profile lock");
        if (lock >= 0)
            close(lock);
        return 1;
    }
    int selected = !strcmp(argv[1], "--select"), ret = 1;
    int production = owner_dt();
    unsigned version;
    if (no_owner() || expect(PHY "name", "ad9361-phy")
        || expect(DDS "name", "cf-ad9361-dds-core-lpc") || production < 0 || reg_read(0, &version)
        || version != 0x00090162) {
        fputs("owner/DT/DAC identity guard failed; no data-selection writes\n", stderr);
        goto out;
    }
    if (selected) {
        if (expect(PHY "in_voltage_sampling_frequency", "4000000")
            || expect(PHY "out_voltage_sampling_frequency", "4000000")
            || expect(PHY "in_voltage_filter_fir_en", "0")
            || expect(PHY "out_voltage_filter_fir_en", "0"))
            goto out;
        for (unsigned i = 0; i < 4; i++) {
            unsigned mode;
            if (reg_read(select_reg[i] - 4, &mode) || (mode & 7)) {
                fputs("DAC PN/loopback/IQ correction profile unsupported\n", stderr);
                goto out;
            }
        }
    }
    // Break before make. Alternate DDS/pattern/ADC sources never serve TX1.
    if (zero_all())
        goto recover;
    if (selected && (reg_write(select_reg[0], 2) || reg_write(select_reg[1], 2)))
        goto recover;
    for (unsigned i = 0; i < 4; i++) {
        unsigned got, wanted = selected && i < 2 ? 2 : 3;
        if (reg_read(select_reg[i], &got) || got != wanted)
            goto recover;
    }
    printf(
        "{\"dac_sources\":[%u,%u,3,3],\"legacy_tx_dma_dt_%s\":true,"
        "\"scope\":\"pre-owner register selection; no DMA submission or RF completion claim\"}\n",
        selected ? 2 : 3,
        selected ? 2 : 3,
        production ? "absent" : "disabled");
    ret = 0;
    goto out;
recover:
    fprintf(stderr,
            "DAC selection failed; zero-source recovery=%s\n",
            zero_all() ? "FAILED" : "verified");
out:
    close(lock);
    return ret;
}
