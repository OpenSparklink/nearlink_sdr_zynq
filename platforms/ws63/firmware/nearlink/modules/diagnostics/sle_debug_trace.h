/* SPDX-License-Identifier: AGPL-3.0-only */
/* Project diagnostic probes for the official sle_uart sample. No protocol decisions. */
#ifndef SLE_DEBUG_TRACE_H
#define SLE_DEBUG_TRACE_H
#include <stdint.h>
#include <stddef.h>

#define SLE_TRACE_MAGIC 0x534c4554U
#define SLE_TRACE_VERSION 1U
#define SLE_TRACE_CAPACITY 256U

/* Stable on-device format, little endian. Decode against this version, not C pointers. */
typedef struct {
    uint64_t time_us;
    uint32_t sequence;
    uint16_t event;
    uint16_t role; /* 1=client, 2=server, 0=host test/unknown */
    uint32_t arg[6];
} sle_trace_record_t;
typedef struct {
    uint32_t magic;
    uint16_t version;
    uint16_t header_bytes;
    uint16_t record_bytes;
    uint16_t capacity;
    uint32_t count;
    uint32_t dropped;
    uint32_t next_sequence;
    uint32_t enabled;
    uint32_t clock_id; /* 1=uapi_tcxo_get_us; device-local, not host time */
    sle_trace_record_t records[SLE_TRACE_CAPACITY];
} sle_trace_buffer_t;

/* API_BEGIN args: api,b,c,d,e,f. API_END: api,return_code,b,c,d,e.
 * A successful API return is submission success, not asynchronous completion. */
enum sle_trace_event {
    SLE_T_ENTRY = 1,
    SLE_T_TASK = 2,
    SLE_T_INIT = 3,
    SLE_T_WAIT_BEGIN = 4,
    SLE_T_WAIT_END = 5,
    SLE_T_API_BEGIN = 10,
    SLE_T_API_END = 11,
    SLE_T_ENABLE_CB = 20,
    SLE_T_SCAN_ENABLE_CB = 21,
    SLE_T_SCAN_RESULT = 22,
    SLE_T_NAME_MATCH = 23,
    SLE_T_SCAN_DISABLE_CB = 24,
    SLE_T_CONN_CB = 25,
    SLE_T_PEER = 26,
    SLE_T_PAIR_CB = 27,
    SLE_T_EXCHANGE_CB = 28,
    SLE_T_SERVICE_CB = 29,
    SLE_T_PROPERTY_CB = 30,
    SLE_T_DISCOVERY_DONE_CB = 31,
    SLE_T_WRITE_CB = 32,
    SLE_T_NOTIFY_CB = 33,
    SLE_T_INDICATE_CB = 34,
    SLE_T_ADV_ENABLE_CB = 35,
    SLE_T_ADV_DISABLE_CB = 36,
    SLE_T_READ_CB = 37,
    SLE_T_SERVICE_START_CB = 38,
    SLE_T_INVALID_INPUT = 39,
    SLE_T_AUTH_CB = 40 /* conn, status, crypto, kdf, integrity, bond */
};
enum sle_trace_api {
    SLE_A_ENABLE = 1,
    SLE_A_SET_SEEK = 2,
    SLE_A_START_SEEK = 3,
    SLE_A_STOP_SEEK = 4,
    SLE_A_REMOVE_PAIR = 5,
    SLE_A_CONNECT = 6,
    SLE_A_PAIR = 7,
    SLE_A_EXCHANGE = 8,
    SLE_A_FIND = 9,
    SLE_A_WRITE = 10,
    SLE_A_NOTIFY = 11,
    SLE_A_DISCOVERY_CALLBACKS = 12,
    SLE_A_CONNECTION_CALLBACKS = 13,
    SLE_A_SSAP_CALLBACKS = 14,
    SLE_A_SET_ADV_PARAM = 15,
    SLE_A_SET_ADV_DATA = 16,
    SLE_A_START_ADV = 17,
    SLE_A_SET_ADDR = 18,
    SLE_A_REGISTER_SERVER = 19,
    SLE_A_ADD_SERVICE = 20,
    SLE_A_ADD_PROPERTY = 21,
    SLE_A_ADD_DESCRIPTOR = 22,
    SLE_A_START_SERVICE = 23,
    SLE_A_SET_DEFAULT_EXCHANGE = 24
};

/* Address packing is little-endian byte order, not a numeric Bluetooth/SLE address. */
static inline uint32_t sle_trace_pack(const uint8_t *p, size_t n) {
    uint32_t value = 0;
    if (p == NULL) {
        return 0;
    }
    for (size_t i = 0; i < n && i < 4; ++i) {
        value |= (uint32_t)p[i] << (i * 8);
    }
    return value;
}
#if defined(CONFIG_WS63_UNIFIED_APP) || defined(CONFIG_SAMPLE_SLE_PROBE_DEBUG_TRACE)               \
    || defined(SLE_TRACE_HOST_TEST)
#ifdef CONFIG_WS63_UNIFIED_APP
void sle_trace_set_role(uint16_t role);
#endif
extern volatile sle_trace_buffer_t g_sle_debug_trace;
void sle_trace_emit(uint16_t event,
                    uint32_t a,
                    uint32_t b,
                    uint32_t c,
                    uint32_t d,
                    uint32_t e,
                    uint32_t f);
#define SLE_TRACE(event, a, b, c, d, e, f)                                                         \
    sle_trace_emit((event),                                                                        \
                   (uint32_t)(a),                                                                  \
                   (uint32_t)(b),                                                                  \
                   (uint32_t)(c),                                                                  \
                   (uint32_t)(d),                                                                  \
                   (uint32_t)(e),                                                                  \
                   (uint32_t)(f))
#else
/* No argument evaluation, allocation, task, timer, or symbol in a disabled build. */
#define SLE_TRACE(event, a, b, c, d, e, f) ((void)0)
#endif
#define SLE_TRACE_BEGIN(api, b, c, d, e, f) SLE_TRACE(SLE_T_API_BEGIN, api, b, c, d, e, f)
#define SLE_TRACE_END(api, rc, b, c, d, e) SLE_TRACE(SLE_T_API_END, api, rc, b, c, d, e)
#endif
