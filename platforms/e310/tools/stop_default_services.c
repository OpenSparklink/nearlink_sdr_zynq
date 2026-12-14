// SPDX-License-Identifier: AGPL-3.0-only
// Stop only the expected E310 services. The caller holds the lock on FD 9
// and checks boot identity, authorization and PL_IO ownership.
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

// Linux arch/arm/tools/syscall.tbl uses base 0 for ARM EABI.
// This cross libc predates pidfd headers. Unsupported kernels still fail closed.
#if defined(__arm__) && defined(__ARM_EABI__)
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif
#ifndef SYS_pidfd_send_signal
#define SYS_pidfd_send_signal 424
#endif
#endif

static const char *names[] = {"gpsd", "input-event-daemon", "iiod"};
static const char *exes[] = {"/usr/sbin/gpsd", "/usr/bin/input-event-daemon", "/usr/sbin/iiod"};
static const char gpsargs[] = "/usr/sbin/gpsd\0-P\0/var/run/gpsd.pid\0/dev/ttyPS1";
static const char inputargs[] = "input-event-daemon";
static const char iioargs[] = "/usr/sbin/iiod\0-D\0-n\0"
                              "3\0-F\0/dev/iio_ffs";
static const char *args[] = {gpsargs, inputargs, iioargs};
static const size_t arglen[] = {sizeof gpsargs, sizeof inputargs, sizeof iioargs};
static const char *procroot = "/proc";
static uid_t required_uid = 0;
static int wait_ms = 2000;
struct target {
    pid_t pid;
    unsigned long long start;
    int fd;
};

static int fail(const char *reason, pid_t pid) {
    printf("SERVICE_STOP refusal=%s pid=%ld errno=%d\n", reason, (long)pid, errno);
    return -1;
}
static int path(char *buf, size_t n, pid_t pid, const char *leaf) {
    int r = snprintf(buf, n, "%s/%ld/%s", procroot, (long)pid, leaf);
    return r > 0 && (size_t)r < n ? 0 : -1;
}
// Read one proc entry using an already opened process directory. A directory
// FD does not retarget a replacement process if the numeric PID is reused.
static ssize_t read_entry(int dir, const char *name, char *buf, size_t cap) {
    int fd = openat(dir, name, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;
    size_t n = 0;
    while (n < cap) {
        ssize_t r = read(fd, buf + n, cap - n);
        if (r < 0) {
            int e = errno;
            close(fd);
            errno = e;
            return -1;
        }
        if (!r)
            break;
        n += (size_t)r;
    }
    close(fd);
    return (ssize_t)n;
}
static const char *base(const char *p) {
    const char *q = strrchr(p, '/');
    return q ? q + 1 : p;
}
static int same_name(const char *text, const char *name) {
    size_t n = strlen(name);
    return !strcmp(text, name) || (!strncmp(text, name, n) && !strcmp(text + n, " (deleted)"));
}
static int comm_matches(const char *comm, const char *name) {
    char shortname[16];
    snprintf(shortname, sizeof shortname, "%s", name);
    return !strcmp(comm, shortname);
}
static int starttime(int dir, pid_t pid, unsigned long long *out) {
    char buf[4096];
    ssize_t n = read_entry(dir, "stat", buf, sizeof(buf) - 1);
    if (n <= 0 || n == (ssize_t)sizeof(buf) - 1)
        return fail("stat_read", pid);
    buf[n] = 0;
    char *end, *r = strrchr(buf, ')');
    long got = strtol(buf, &end, 10);
    if (got != (long)pid || *end != ' ' || !r || r[1] != ' ')
        return fail("stat_identity", pid);
    char *save = NULL, *tok = strtok_r(r + 2, " ", &save);
    for (int field = 3; field < 22 && tok; ++field)
        tok = strtok_r(NULL, " ", &save);
    if (!tok)
        return fail("stat_fields", pid);
    errno = 0;
    *out = strtoull(tok, &end, 10);
    if (errno || *end || !*out)
        return fail("stat_starttime", pid);
    return 0;
}
// Enumeration recognizes executable basename, argv[0] basename or truncated
// comm. Unknown variants with a recognized name are rejected, not ignored.
static int collect(struct target out[3], int expect_present, const struct target *retired) {
    int count[3] = {0};
    DIR *dp = opendir(procroot);
    if (!dp)
        return fail("proc_open", 0);
    struct dirent *de;
    int result = -1;
    errno = 0;
    while ((de = readdir(dp))) {
        if (!isdigit((unsigned char)de->d_name[0])) {
            errno = 0;
            continue;
        }
        char *end;
        long p = strtol(de->d_name, &end, 10);
        if (*end || p <= 0 || p > INT_MAX) {
            errno = 0;
            continue;
        }
        pid_t pid = (pid_t)p;
        char dirpath[PATH_MAX];
        if (path(dirpath, sizeof dirpath, pid, "") < 0) {
            fail("proc_path", pid);
            goto done;
        }
        int dir = open(dirpath, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (dir < 0) {
            if (errno == ENOENT || errno == ESRCH) {
                errno = 0;
                continue;
            }
            fail("proc_directory", pid);
            goto done;
        }
        char comm[256], exe[PATH_MAX], cmd[4096];
        ssize_t cn = read_entry(dir, "comm", comm, sizeof(comm) - 1);
        if (cn < 0) {
            close(dir);
            fail("comm_read", pid);
            goto done;
        }
        comm[cn] = 0;
        comm[strcspn(comm, "\n")] = 0;
        ssize_t en = readlinkat(dir, "exe", exe, sizeof(exe) - 1);
        if (en < 0 && errno != ENOENT && errno != ESRCH) {
            close(dir);
            fail("exe_read", pid);
            goto done;
        }
        if (en < 0)
            en = 0;
        exe[en] = 0;
        ssize_t an = read_entry(dir, "cmdline", cmd, sizeof(cmd) - 1);
        if (an < 0) {
            close(dir);
            fail("cmdline_read", pid);
            goto done;
        }
        cmd[an] = 0;
        if (strcasestr(comm, "adsb") || strcasestr(base(exe), "adsb")
            || strcasestr(base(cmd), "adsb")) {
            close(dir);
            fail("adsb_present", pid);
            goto done;
        }
        int match = -1;
        for (int i = 0; i < 3; ++i) {
            if (same_name(base(exe), names[i]) || same_name(base(cmd), names[i])
                || comm_matches(comm, names[i]) || !strcmp(exe, exes[i])) {
                if (match != -1) {
                    close(dir);
                    fail("ambiguous_service", pid);
                    goto done;
                }
                match = i;
            }
        }
        if (match >= 0) {
            // A terminated target can remain a zombie until its parent reaps.
            // Ignore only our already pidfd-confirmed exited identity, never
            // an arbitrary same-name process or a new executable instance.
            if (retired && en == 0 && an == 0 && pid == retired[match].pid) {
                unsigned long long st = 0;
                if (starttime(dir, pid, &st) == 0 && st == retired[match].start) {
                    char sb[4096];
                    ssize_t z = read_entry(dir, "stat", sb, sizeof(sb) - 1);
                    if (z > 0) {
                        sb[z] = 0;
                        char *rp = strrchr(sb, ')');
                        if (rp && rp[1] == ' ' && (rp[2] == 'Z' || rp[2] == 'X')) {
                            close(dir);
                            errno = 0;
                            continue;
                        }
                    }
                }
            }
            if (!expect_present || ++count[match] != 1) {
                close(dir);
                fail("unexpected_instance", pid);
                goto done;
            }
            if (strcmp(exe, exes[match]) || (size_t)an != arglen[match]
                || memcmp(cmd, args[match], arglen[match])) {
                close(dir);
                fail("exe_or_argv", pid);
                goto done;
            }
            out[match].pid = pid;
            if (starttime(dir, pid, &out[match].start) < 0) {
                close(dir);
                goto done;
            }
        }
        close(dir);
        errno = 0;
    }
    if (errno) {
        fail("proc_enumeration", 0);
        goto done;
    }
    for (int i = 0; i < 3; ++i)
        if (count[i] != expect_present) {
            fail("missing_service", 0);
            goto done;
        }
    result = 0;
done:
    closedir(dp);
    return result;
}
static int alive(struct target *t) {
    struct pollfd p = {.fd = t->fd, .events = POLLIN};
    int r = poll(&p, 1, 0);
    if (r != 0)
        return fail("pidfd_exited_or_poll_error", t->pid);
    return 0;
}
static int verify(struct target *t, int i) {
    if (alive(t) < 0)
        return -1;
    char p[PATH_MAX], exe[PATH_MAX], cmd[4096], status[4096];
    if (path(p, sizeof p, t->pid, "") < 0)
        return fail("verify_path", t->pid);
    int dir = open(p, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0)
        return fail("verify_proc", t->pid);
    unsigned long long start = 0;
    ssize_t en = readlinkat(dir, "exe", exe, sizeof(exe) - 1);
    ssize_t an = read_entry(dir, "cmdline", cmd, sizeof cmd);
    ssize_t sn = read_entry(dir, "status", status, sizeof(status) - 1);
    int rc = starttime(dir, t->pid, &start);
    close(dir);
    if (en < 0 || sn <= 0 || rc < 0)
        return fail("verify_read", t->pid);
    exe[en] = 0;
    status[sn] = 0;
    unsigned u[4];
    char *uid = strstr(status, "\nUid:\t");
    if (!uid || sscanf(uid + 1, "Uid: %u %u %u %u", &u[0], &u[1], &u[2], &u[3]) != 4)
        return fail("uid_parse", t->pid);
    for (int k = 0; k < 4; ++k)
        if (u[k] != required_uid)
            return fail("uid_mismatch", t->pid);
    if (start != t->start || strcmp(exe, exes[i]) || an != (ssize_t)arglen[i]
        || memcmp(cmd, args[i], arglen[i]))
        return fail("identity_drift", t->pid);
    return alive(t);
}
static int boot_matches(const char *expected) {
    if (strlen(expected) != 36)
        return fail("boot_argument", 0);
    for (int i = 0; i < 36; ++i) {
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (expected[i] != '-')
                return fail("boot_argument", 0);
        } else if (!isxdigit((unsigned char)expected[i]))
            return fail("boot_argument", 0);
    }
    char p[PATH_MAX], buf[64];
    int n = snprintf(p, sizeof p, "%s/sys/kernel/random/boot_id", procroot);
    if (n < 0 || (size_t)n >= sizeof p)
        return fail("boot_path", 0);
    int fd = open(p, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return fail("boot_open", 0);
    ssize_t r = read(fd, buf, sizeof buf);
    close(fd);
    if (r != 37 || buf[36] != '\n' || memcmp(buf, expected, 36))
        return fail("boot_mismatch", 0);
    return 0;
}
int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc != 4 || (strcmp(argv[1], "--inspect") && strcmp(argv[1], "--stop"))
        || strcmp(argv[2], "--boot")) {
        fprintf(stderr, "usage: %s --inspect|--stop --boot UUID\n", argv[0]);
        return 2;
    }
#ifdef SERVICE_STOP_TEST
    // Fixture-only binary: distinct output name, never a deployable artifact.
    procroot = getenv("SERVICE_STOP_TEST_PROC");
    if (!procroot || procroot[0] != '/')
        return 2;
    for (int i = 0; i < 3; ++i) {
        const char *keys[] = {"SERVICE_STOP_TEST_EXE0",
                              "SERVICE_STOP_TEST_EXE1",
                              "SERVICE_STOP_TEST_EXE2"};
        exes[i] = getenv(keys[i]);
        if (!exes[i] || exes[i][0] != '/')
            return 2;
    }
    required_uid = getuid();
    wait_ms = 100;
    puts("SERVICE_STOP scope=TEST_FIXTURE_ONLY");
#endif
    struct stat lock;
    if (geteuid() != required_uid || fstat(9, &lock) < 0 || !S_ISREG(lock.st_mode)
        || lock.st_uid != required_uid) {
        fail("uid_or_fd9", 0);
        return 1;
    }
    if (boot_matches(argv[3]) < 0)
        return 1;
    printf("SERVICE_STOP fd9=regular_owner_matched flock=CALLER_RESPONSIBILITY mode=%s boot=%s\n",
           argv[1],
           argv[3]);
    struct target t[3] = {{.fd = -1}, {.fd = -1}, {.fd = -1}}, again[3] = {{0}};
    int rc = 1, sent = 0, exited = 0;
    if (collect(t, 1, NULL) < 0)
        goto done;
    for (int i = 0; i < 3; ++i) {
        t[i].fd = (int)syscall(SYS_pidfd_open, t[i].pid, 0);
        if (t[i].fd < 0) {
            fail("pidfd_open", t[i].pid);
            goto done;
        }
    }
    for (int i = 0; i < 3; ++i) {
        if (verify(&t[i], i) < 0)
            goto done;
        printf("SERVICE_STOP verified service=%s pid=%ld starttime=%llu uid=%u exe=%s argv_hex=",
               names[i],
               (long)t[i].pid,
               t[i].start,
               (unsigned)required_uid,
               exes[i]);
        for (size_t k = 0; k < arglen[i]; ++k)
            printf("%02x", (unsigned char)args[i][k]);
        putchar('\n');
    }
    puts("SERVICE_STOP all_pidfds_verified");
#ifdef SERVICE_STOP_TEST
    if (getenv("SERVICE_STOP_TEST_BARRIER")) {
        char c;
        int fd = atoi(getenv("SERVICE_STOP_TEST_BARRIER"));
        if (fd < 0 || read(fd, &c, 1) != 1)
            goto done;
    }
#endif
    if (collect(again, 1, NULL) < 0 || boot_matches(argv[3]) < 0)
        goto done;
    for (int i = 0; i < 3; ++i) {
        if (again[i].pid != t[i].pid || again[i].start != t[i].start) {
            fail("inventory_drift", t[i].pid);
            goto done;
        }
        if (verify(&t[i], i) < 0)
            goto done;
    }
    if (!strcmp(argv[1], "--inspect")) {
        rc = 0;
        goto done;
    }
    for (int i = 0; i < 3; ++i) {
        // Recheck immediately before each signal. pidfd guarantees no signal is
        // redirected to a reused numeric PID; it does not prevent exec or a
        // new daemon starting concurrently. Caller must exclude restart sources.
        if (verify(&t[i], i) < 0)
            goto done;
        printf("SERVICE_STOP term_attempt service=%s pid=%ld starttime=%llu\n",
               names[i],
               (long)t[i].pid,
               t[i].start);
        int signal_result;
#ifdef SERVICE_STOP_TEST
        const char *inject = getenv("SERVICE_STOP_TEST_FAIL_SIGNAL");
        if (inject && atoi(inject) == i) {
            errno = EPERM;
            signal_result = -1;
        } else
#endif
            signal_result = (int)syscall(SYS_pidfd_send_signal, t[i].fd, SIGTERM, NULL, 0);
        if (signal_result < 0) {
            fail("pidfd_term", t[i].pid);
            goto done;
        }
        ++sent;
        struct pollfd p = {.fd = t[i].fd, .events = POLLIN};
        int r = poll(&p, 1, wait_ms);
        if (r != 1 || !(p.revents & POLLIN) || (p.revents & (POLLERR | POLLNVAL))) {
            fail("exit_wait_unknown", t[i].pid);
            goto done;
        }
        ++exited;
        printf("SERVICE_STOP exited service=%s pid=%ld\n", names[i], (long)t[i].pid);
    }
    if (collect(again, 0, t) < 0 || boot_matches(argv[3]) < 0)
        goto done;
    rc = 0;
done:
    for (int i = 0; i < 3; ++i)
        if (t[i].fd >= 0)
            close(t[i].fd);
    // FD9 is never closed/unlocked/reopened by this program. Process exit drops
    // only this inherited reference; caller retains the same locked description.
    printf("SERVICE_STOP result=%s mode=%s sent=%d exited=%d no_retry=1\n",
           rc ? "REFUSED_OR_PARTIAL_UNKNOWN" : "PASS",
           argv[1],
           sent,
           exited);
    return rc;
}
