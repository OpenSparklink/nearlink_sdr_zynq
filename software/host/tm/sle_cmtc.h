/* SPDX-License-Identifier: AGPL-3.0-only */
/* Narrow CMTC (DTAP TCID 0x02) capability exchange for WS63 SDK 1.10.108.
 *
 * 1.10.108 libbth_gle.a gle_tm_lcid_init sends CAPABILITY_REQ bitmap 0xa0
 * on every new link, in both roles; 1.10.102 does not. Only that exact
 * unfragmented request is admitted before encryption; everything else in
 * plaintext DATA remains rejected by the pair state machines.
 * Codec checks: verification/software/sle-stack/staging/test_terminal_protocol.c
 *
 * GB/T 48336.301 8.2 and 8.5.2: the TCID is one byte. The byte after it is
 * the frame type and flags, 0 for a basic frame, so SLE_CMTC_TCID >> 8 is
 * that byte's expected value, not a TCID high byte.
 * 301 table 145: bit5 MTU, bit6 MPS, bit7 VER. SLE_CMTC_MPS and the mps
 * parameter below keep their old names but carry the bit5 (MTU) field.
 * 301 table 146 specifies version 1.2 (bytes 01 02); SLE_CMTC_VERSION is
 * 1.1 (bytes 01 01), taken from the SDK, not from the standard. */
#ifndef SLE_CMTC_H
#define SLE_CMTC_H
#include <stddef.h>
#include <stdint.h>

#define SLE_CMTC_TCID 0x0002u
#define SLE_CMTC_BITMAP 0xa0u    /* bit5 MTU, bit7 VER */
#define SLE_CMTC_MPS 90u         /* discarded by 1.10.108 capability_cfm */
#define SLE_CMTC_VERSION 0x0101u /* g_tm_version_default in 1.10.108 */
#define SLE_CMTC_REQ_SDU_LEN 12u
#define SLE_CMTC_RSP_SDU_LEN 16u

/* Complete PDU (2-byte GB/T 46803.2 table 146 header + SDU), plaintext. Any
 * identifier; a response may carry any MTU/version values (WS63 sends 672 /
 * 0x0101). */
int sle_cmtc_capability_req_pdu(const uint8_t *p, size_t n);
int sle_cmtc_capability_rsp_pdu(const uint8_t *p, size_t n);
/* Our own request, sent once per link like 1.10.108 gle_tm_lcid_init. The
 * peer then classifies us through capability_ind first (dev_type 3), which
 * keeps its SSAP discovery in the 1.10.102 format. */
int sle_cmtc_capability_request(uint8_t identifier, uint8_t *sdu, size_t cap, size_t *len);
/* Parse a peer response SDU; returns 0 or -1. */
int sle_cmtc_capability_parse_rsp(const uint8_t *sdu,
                                  size_t n,
                                  uint8_t *identifier,
                                  uint16_t *mps,
                                  uint16_t *version);
/* Input is a reassembled DTAP SDU; output is the DTAP SDU to queue.
 * The request identifier is echoed. Returns 0 or -1. */
int sle_cmtc_capability_reply(const uint8_t *req,
                              size_t n,
                              uint8_t *reply,
                              size_t cap,
                              size_t *reply_len);
#endif
