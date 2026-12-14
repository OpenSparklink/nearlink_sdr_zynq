/* SPDX-License-Identifier: AGPL-3.0-only */
/* EXPERIMENTAL OBJECTS LOAD, EVENT EVENT and opt-in RETAINED transport for G/T and the probe.
 * Explicit selection only, no retry/fallback. EVENT callers supply current EVENT
 * times and PS witnesses; RX remains software configured/START2 armed.
 * CONTEXT is installed once per LID/CRC within each control-epoch binding.
 * REPLY_VALID identifies a legacy executor snapshot. Bidirectional LMAC
 * reports the DAC take through FIRST_VALID and the peer ACK in the RX RESULT. */
#ifndef SLE_IO_BACKEND_H
#define SLE_IO_BACKEND_H
#include <endian.h>
#include <errno.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <sys/ioctl.h>
#include "../linux/uapi/pl_io_uapi.h"
#include "../linux/uapi/sle_io_uapi.h"

/* Confirmed PL owner. Retain this across immutable CONTEXT replacement, and
 * clear it only after END_SESSION has returned success. */
struct sle_io_connection_owner {
    uint64_t connection, session, epoch;
    uint32_t profile_gen, secure;
};

struct sle_io_backend {
    int selected, event_selected, event_pending, retained, rx_lmac, tx_lmac, lmac_requested;
    int event_rx_seed;
    int resident_lmac;     /* validate committed receipt sequences in the selected slot */
    uint16_t
        extended_tx_wire;  /* only after the driver reports the matching wire and plain limits */
    uint8_t cached_reply_capable, cached_reply_active;
    unsigned sample_scale; /* ADC samples per 4 MHz scheduling tick, 0 defaults to one. */
    unsigned phy_profile;  /* 0 or 1 for the original 1M profile, 2 or 4 for active GFSK */
    uint64_t lmac_current, lmac_next, lmac_empty, lmac_retired, lmac_sequence, lmac_event;
    unsigned lmac_length, lmac_type, lmac_next_length;
    uint8_t lmac_payload[SLIO_FT2_TX_MAX_PLAIN], lmac_next_payload[SLIO_FT2_TX_MAX_PLAIN];
    uint8_t lmac_bits, lmac_ack;
    uint8_t initial_sn, initial_nesn;
    uint64_t initial_rx_counter, initial_tx_counter;
    int lmac_valid;
    unsigned event_action;
    uint64_t no_credit, release_identity;
    uint32_t ifs_samples, slot_samples, max_rx_age_samples;
    uint64_t event_id, event_command;
    struct slio_event_wait terminal;
    unsigned role;
    uint64_t session, epoch, command, next_id, context, previous;
    uint64_t radio_command; /* separate kernel namespace, never an IO/STOP watermark */
    uint32_t profile_gen, lid, crc, crc32;
    struct slio_ref security;
    struct sle_io_connection_owner owner;
    struct slio_reject reject;
    struct slio_result ordinary;
    struct slio_control disposal; /* exact modifying request across transient errors */
};
void sle_io_connection_commit(struct sle_io_backend *b, uint64_t connection);
int sle_io_transfer(int fd,
                    unsigned long op,
                    void *object,
                    unsigned bytes,
                    struct sle_io_backend *b);
struct slio_header
sle_io_header(struct sle_io_backend *b, unsigned kind, unsigned bytes, uint64_t id);
int sle_io_caps(int fd, struct slio_caps *caps, struct sle_io_backend *b);
int sle_io_caps_bound(const struct slio_caps *caps);
int sle_io_end(int fd, struct sle_io_backend *b);
int sle_io_release_object(int fd, struct sle_io_backend *b, unsigned kind, uint64_t id);

/* Kernel-owned RADIO transaction, independent of the OBJECTS command IDs. */

int sle_io_bind(int fd, struct sle_io_backend *b, const struct pl_io_phy_tx_load *tx);
int sle_io_context(int fd, struct sle_io_backend *b, const struct pl_io_phy_tx_load *tx);
int sle_io_put_frame(int fd,
                     struct sle_io_backend *b,
                     const struct pl_io_phy_tx_load *tx,
                     uint64_t *stored);
int sle_io_load(int fd, struct sle_io_backend *b, const struct pl_io_phy_tx_load *tx);

/* The shell may reject NO_CREDIT before parsing any EVENT bytes. Only this
 * exact voucher proves non-acceptance without echoed command/session IDs. */
int sle_io_event_reject(struct sle_io_backend *b, const struct slio_event_submit *s);

/* Query headers have no command/object identity. Dispositions echo the
 * fetched target verbatim, including generation zero for RESULT. */
struct slio_control
sle_io_retained_control(struct sle_io_backend *b, unsigned op, struct slio_ref ref);
int sle_io_retained_fetch_request(int fd,
                                  const struct slio_control *c,
                                  void *out,
                                  unsigned capacity);
int sle_io_retained_fetch(int fd,
                          struct sle_io_backend *b,
                          unsigned op,
                          struct slio_ref ref,
                          void *out,
                          unsigned capacity);
int sle_io_retained_dispose(int fd, struct sle_io_backend *b, unsigned op, struct slio_ref ref);
int sle_io_retained_ordinary_valid(const struct slio_result *r,
                                   const struct slio_header *identity,
                                   const struct slio_ref *context,
                                   unsigned bytes);
int sle_io_retained_settle_ordinary(int fd,
                                    struct sle_io_backend *b,
                                    const struct slio_header *identity,
                                    const struct slio_ref *context);
int sle_io_retained_producer_valid(const struct slio_result *r);
int sle_io_retained_result_valid(const struct sle_io_backend *b,
                                 const struct slio_result *r,
                                 unsigned bytes);
int sle_io_retained_frame_valid(const struct slio_result *r,
                                const struct slio_frame *f,
                                unsigned bytes);

int sle_io_event_submit(int fd,
                        struct sle_io_backend *b,
                        const struct slio_event *event,
                        const struct slio_event_metadata *metadata);
int sle_io_event_wait(int fd, struct sle_io_backend *b, unsigned timeout_ms);

/* Hardware OK proves neither RX body nor delivery. Nodes count those from
 * their correlated LL outcomes. Every terminal has a class; unknown pairs
 * fail closed instead of entering a recoverable catch-all. */
enum sle_io_event_class {
    SLE_IO_EVENT_OK,
    SLE_IO_EVENT_NO_REPLY,
    SLE_IO_EVENT_PREPARE_LATE,
    SLE_IO_EVENT_MISMATCH,
    SLE_IO_EVENT_INCOMPLETE,
    SLE_IO_EVENT_UNKNOWN,
    SLE_IO_EVENT_KERNEL,
    SLE_IO_EVENT_UNCLASSIFIED
};
enum sle_io_event_class sle_io_event_classify(const struct slio_event_wait *w);
#endif
