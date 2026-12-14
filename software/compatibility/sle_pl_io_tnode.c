/* SPDX-License-Identifier: AGPL-3.0-only */
/* Necessary C varargs and executable entry ABI for the Rust PL T program. */
#define _GNU_SOURCE
#include "pl_terminal_bridge.h"

void pl_t_record(pl_t_app *a, const char *kind, const char *fmt, ...) {
    /* Avoid timestamping and formatting every event for a discarded trace. */
    if (a->quiet || pl_t_options_value.discard_log)
        return;
    fprintf(a->log, "{\"mono_ns\":%" PRId64 ",\"kind\":\"%s\"", sle_iio_now_ns(), kind);
    if (pl_t_options_value.dual_peer && a->connection_id)
        fprintf(a->log,
                ",\"peer_slot\":%u,\"connection\":%" PRIu64,
                a->context_slot,
                a->connection_id);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(a->log, fmt, ap);
    va_end(ap);
    fputs("}\n", a->log);
}

int main(int argc, char **argv) {
    return sle_pl_terminal_main(argc, argv, 1);
}
