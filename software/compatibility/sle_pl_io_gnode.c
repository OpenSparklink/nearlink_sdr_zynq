/* SPDX-License-Identifier: AGPL-3.0-only */
/* Necessary C va_list/varargs and entry ABI for the Rust PL G program. */
#define _GNU_SOURCE
#include "pl_gateway_bridge.h"

static void vrecord(pl_g_app *a, const char *kind, const char *fmt, va_list ap) {
    if (a->quiet)
        return;
    fprintf(a->log, "{\"mono_ns\":%" PRId64 ",\"kind\":\"%s\"", sle_iio_now_ns(), kind);
    vfprintf(a->log, fmt, ap);
    fputs("}\n", a->log);
}
void pl_g_record(pl_g_app *a, const char *kind, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vrecord(a, kind, fmt, ap);
    va_end(ap);
}

void pl_g_ssap_log(void *ctx, const char *kind, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vrecord(ctx, kind, fmt, ap);
    va_end(ap);
}
static void upper_trace(void *ctx, const char *kind, const char *fmt, va_list ap) {
    pl_g_before_trace(ctx, kind);
    vrecord(ctx, kind, fmt, ap);
}
void pl_g_install_services(pl_g_app *a) {
    const sle_ll_upper_ops upper = {.trace = upper_trace};
    pl_g_bind_services(a, &upper);
}

int main(int argc, char **argv) {
    sle_ll_g_calls calls = sle_ll_g_call_table();
    return sle_pl_gateway_main(argc, argv, 1, &calls);
}
