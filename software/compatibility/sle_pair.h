/* SPDX-License-Identifier: AGPL-3.0-only */
/* G-role WS63 Just Works / AC2-AC2-HA2-KE2, frame types 1/2 only.
 * See GB/T 46803.2 Chapter 7 and the pairing vectors in
 * verification/software/sle-stack/staging/test_sle_pair.c.
 *
 * WS63 interoperable profile (PAIRING RF validation, 2026-09-27):
 * - P-256 X/Y, DH x and MAC addresses use little-endian wire byte strings.
 * - CMAC_reverse(K,M) = reverse(CMAC(reverse(K),reverse(M))). Link/DK
 *   messages start with memory bytes "kl"/"kd" (SDK disassembly).
 * - Session SK_le = reverse(AES(reverse(LinkKey_le), reverse(GSKD||TSKD)));
 *   CCM AES key = reverse(SK_le). IV = GIV||TIV with its first four bytes
 *   XOR sync_low32 in LE. This WS63 profile is not a claim about all SLE suites.
 * - CCM: MIC4, nonce13, AAD ONE byte 0x00 (not zero bytes of AAD); counter
 *   LE39 + direction in bit39 (G TX=1), then IV. Counters inherit this
 *   connection's accepted nonempty plaintext PDU counts before switching.
 * - Physical empty frames have no MIC/counter/SN and preserve retry caches;
 *   a 3-byte control 07 00 00 IS NOT empty. Cached retries do not advance counts.
 * - SLE_PAIR_PROFILE_WS63 selects this profile. Explicit variant 0 retains
 *   the historical CMAC session derivation/zero-counter hypothesis for replay.
 *
 * No bonding persistence, IRK/address distribution, PSK, OOB, SM suites or
 * refresh. AuthReq=0x05 follows the recorded SDK default; despite its MITM
 * bit this profile is Just Works and provides NO MITM authentication.
 *
 * The C ABI only exposes external cipher ownership and counter tracking.
 */
#ifndef SLE_PAIR_H
#define SLE_PAIR_H

#include <stddef.h>
#include <stdint.h>
#include "sle_crypto.h"

#ifdef __cplusplus
extern "C" {
#endif

#define SLE_PAIR_CTRL_MAX 73u
#define SLE_PAIR_CTRL_INPUT_MAX 258u /* any control: opcode2 + length1 + data255 */
#define SLE_PAIR_WIRE_MAX 2047u
#define SLE_PAIR_MIC_BYTES 4u
#define SLE_PAIR_PLAIN_MAX (SLE_PAIR_WIRE_MAX - SLE_PAIR_MIC_BYTES)
#define SLE_PAIR_COUNTER_LIMIT (UINT64_C(1) << 39)

typedef enum {
    SLE_PAIR_UNINITIALIZED,
    SLE_PAIR_IDLE,
    SLE_PAIR_READY,
    SLE_PAIR_WAIT_RESPONSE,
    SLE_PAIR_WAIT_PUBLIC_KEY,
    SLE_PAIR_WAIT_ECDH,
    SLE_PAIR_WAIT_CONFIRM,
    SLE_PAIR_WAIT_RB,
    SLE_PAIR_WAIT_DHKEY,
    SLE_PAIR_WAIT_SECURITY_RESPONSE,
    SLE_PAIR_WAIT_SECURITY_START,
    SLE_PAIR_WAIT_SECURITY_ACK,
    SLE_PAIR_ENCRYPTED,
    SLE_PAIR_FAILED
} sle_pair_state_t;

enum {
    SLE_PAIR_OK = 0,
    SLE_PAIR_DUPLICATE = 1,
    SLE_PAIR_ERR_ARGUMENT = -1,
    SLE_PAIR_ERR_STATE = -2,
    SLE_PAIR_ERR_TIMEOUT = -3,
    SLE_PAIR_ERR_IDENTITY = -4,
    SLE_PAIR_ERR_LENGTH = -5,
    SLE_PAIR_ERR_PARAMETER = -6,
    SLE_PAIR_ERR_UNSUPPORTED = -7,
    SLE_PAIR_ERR_PUBLIC_KEY = -8,
    SLE_PAIR_ERR_RNG = -9,
    SLE_PAIR_ERR_CRYPTO = -10,
    SLE_PAIR_ERR_DHKEY = -11,
    SLE_PAIR_ERR_REMOTE = -12,
    SLE_PAIR_ERR_QUEUE = -13,
    SLE_PAIR_ERR_MIC = -14,
    SLE_PAIR_ERR_COUNTER = -15,
    SLE_PAIR_ERR_SEQUENCE = -16,
    SLE_PAIR_ERR_BUFFER = -17,
    SLE_PAIR_ERR_CLOCK = -18
};

typedef struct {
    uint8_t g_addr[6], t_addr[6]; /* exact bytes used in access PDUs */
    uint32_t sync_low32;          /* full sync low32, NOT truncated 24-bit LID */
    sle_crypto_rng_t rng;
    void *rng_ctx;
    uint64_t step_timeout_ms;  /* 0 => policy default 5000 */
    uint64_t total_timeout_ms; /* 0 => policy default 30000 */
    unsigned variant;          /* explicit SLE_PAIR_V_* mask; use SLE_PAIR_PROFILE_WS63 for WS63 */
    uint8_t t_first;           /* negotiated order: T transmits with CCM direction 1 when set */
} sle_pair_config_t;

/* WS63 ROM g_encrypt_key_deriv_tab[1] runs ONE hardware AES block (not CMAC)
 * on the LE LinkKey/SKD buffers, the same path as BLE SK = e(LTK, SKD):
 * SK_le = reverse(AES(reverse(LinkKey_le), reverse(SKD))). */
#define SLE_PAIR_V_KDF_ECB 0x100u
#define SLE_PAIR_V_COUNT_PLAIN 0x200u /* inherit this connection's plaintext PDU counts */
#define SLE_PAIR_V_MASK (SLE_PAIR_V_KDF_ECB | SLE_PAIR_V_COUNT_PLAIN)
#define SLE_PAIR_PROFILE_WS63 (SLE_PAIR_V_KDF_ECB | SLE_PAIR_V_COUNT_PLAIN)

typedef struct {
    uint8_t data[SLE_PAIR_CTRL_MAX]; /* owns bytes: 2B opcode LE + 1B len */
    size_t len;
    int encrypted; /* protect before handing to PHY */
} sle_pair_pdu_t;

typedef struct {
    uint8_t cookie[16], private_be[32], peer_le[64];
    sle_crypto_rng_t rng;
    void *rng_ctx;
    int valid;
} sle_pair_work_t;

typedef struct {
    uint8_t cookie[16], shared_le[32];
    int error, valid;
} sle_pair_work_result_t;

typedef struct {
    uint8_t key[16], iv[8];
    uint64_t tx_next, rx_next;
    uint8_t tx_sn, rx_sn;
    int tx_valid, rx_valid;
    int counters_seeded;
    int rx_control, rx_is_pair; /* classification of the shared RX cache */
    size_t tx_len, rx_len;
    uint8_t tx_plain[SLE_PAIR_PLAIN_MAX];
    uint8_t tx_wire[SLE_PAIR_WIRE_MAX], rx_wire[SLE_PAIR_WIRE_MAX];
} sle_pair_cipher_t;

/* Public layout for stack allocation only. Treat every member as private;
 * use status to inspect. Init/clear do not own or free cfg.rng_ctx. */
typedef struct {
    sle_pair_config_t cfg;
    sle_pair_state_t state;
    int error;
    uint8_t failure_reason, remote_reason;
    uint64_t start_ms, step_ms, last_ms;
    int active, secure, start_sent, pending, work_taken, have_confirm;
    int external_cipher; /* PL owns CCM and packet counters after handoff. */
    int confirm_matches; /* -1 unknown; 0 mismatch; 1 match; diagnostic ONLY */
    uint8_t peer_io;
    uint8_t private_be[32], public_le[64], peer_le[64], cookie[16];
    uint8_t dh_le[32], ra[16], rb[16], t_confirm[16];
    uint8_t link_key[16], expected_dh[16], giv_skd[12];
    sle_pair_pdu_t outgoing;
    uint8_t last_ctrl[SLE_PAIR_CTRL_MAX], last_ctrl_sn;
    size_t last_ctrl_len;
    /* Separate plaintext ARQ cache: generic controls must not replace the
     * pairing transcript above. Invalidated by the first authenticated RX. */
    uint8_t plain_rx[SLE_PAIR_CTRL_INPUT_MAX], plain_rx_sn;
    size_t plain_rx_len;
    int plain_rx_is_pair;
    sle_pair_cipher_t cipher;
} sle_pair_t;

typedef struct {
    sle_pair_state_t state;
    int error, secure, confirm_matches;
    uint8_t failure_reason, remote_reason;
    uint64_t tx_next, rx_next;
} sle_pair_status_t;

/* One-way handoff to an authenticated frame backend. The caller installs this
 * secret bundle into the SAME established connection, then wipes the bundle.
 * A failed installation requires teardown; software CCM cannot resume. Only
 * the native nonce/MIC order is supported. COUNT_PLAIN must already be seeded
 * from unique committed nonempty frames, including plaintext 0006. */
typedef struct {
    uint8_t key[16], iv[8];
    uint64_t tx_next, rx_next;
    uint8_t tx_direction, rx_direction;
} sle_pair_material_t;
int sle_pair_handoff(sle_pair_t *p, sle_pair_material_t *out);
/* Call only after the backend proves actual first TX of our encrypted 0007.
 * Repeated actual transmissions are idempotent and allocate no software nonce. */
int sle_pair_external_start_sent(sle_pair_t *p);
/* Input is a NEW control already authenticated/committed by the backend.
 * Duplicates have no new plaintext and must not be dispatched again. This
 * function performs protocol dispatch only, never authentication or ARQ. */
int sle_pair_on_authenticated_control(sle_pair_t *p,
                                      const uint8_t peer_addr[6],
                                      const uint8_t *plain,
                                      size_t len,
                                      uint64_t now_ms,
                                      int *is_pair);
/* Read-only owner snapshots: permit the exhausted cursor, never invent a
 * software increment or accept a rollback. Bound identity/sequence in IO. */
int sle_pair_observe_counters(sle_pair_t *p, uint64_t tx_next, uint64_t rx_next);

int sle_pair_init(sle_pair_t *p, const sle_pair_config_t *cfg);
void sle_pair_clear(sle_pair_t *p);
/* COUNT_PLAIN only: once, immediately after accepted plaintext 0006 and
 * before any protected TX/RX. Counts must be below the 39-bit limit.
 * State/range errors leave cipher state unchanged. CTR1 is incompatible. */
int sle_pair_seed_plain_counters(sle_pair_t *p, uint64_t tx, uint64_t rx);
#ifdef __cplusplus
}
#endif
#endif
