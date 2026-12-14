/* SPDX-License-Identifier: AGPL-3.0-only */
/* Minimal fixed-property server, full DTAP SDUs in/out. Owner must supply
 * ARQ-deduplicated, link-reassembled input. Authentication is required
 * unless allow_plaintext is explicitly enabled for the diagnostic terminal. No DTAP/SSAP
 * upper-layer fragmentation. Output needs caller's link framing and CCM.
 * Discovery response mirrors the observed official WS63 property record;
 * compatibility with an actual client remains an RF acceptance item.
 */
#ifndef TERMINAL_SSAP_SERVER_H
#define TERMINAL_SSAP_SERVER_H
#include <stddef.h>
#include <stdint.h>
#define TERMINAL_SSAP_SDU_MAX 1028u
#define TERMINAL_SSAP_VALUE_MAX 512u
typedef struct {
    uint16_t local_mtu, mtu;
    int negotiated, discovered;
    int allow_plaintext; /* Explicit diagnostic opt-in; init defaults to authenticated input. */
    uint8_t value[TERMINAL_SSAP_VALUE_MAX];
    size_t value_len;
    uint64_t writes, notifications;
} terminal_ssap_server;
enum {
    TERMINAL_SSAP_OK = 0,
    TERMINAL_SSAP_ARGUMENT = -1,
    TERMINAL_SSAP_STATE = -2,
    TERMINAL_SSAP_FORMAT = -3,
    TERMINAL_SSAP_UNSUPPORTED = -4,
    TERMINAL_SSAP_BUFFER = -5
};
int terminal_ssap_server_init(terminal_ssap_server *s, uint16_t mtu);
void terminal_ssap_server_clear(terminal_ssap_server *s);
/* No state change on errors, no partial output. WRITE_CMD returns length0;
 * WRITE_REQ always echoes exact bytes as the observed WS63 profile does.
 * data/cap output may overlap input but not server state.
 */
int terminal_ssap_server_rx(terminal_ssap_server *s,
                            int encrypted,
                            const uint8_t *sdu,
                            size_t n,
                            uint8_t *out,
                            size_t cap,
                            size_t *out_len);
int terminal_ssap_server_notify(terminal_ssap_server *s,
                                int encrypted,
                                const uint8_t *value,
                                size_t n,
                                uint8_t *out,
                                size_t cap,
                                size_t *out_len);
#endif
