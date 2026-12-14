/* SPDX-License-Identifier: AGPL-3.0-only */
/* Passive reports are retained in the debugger-visible ring and printed by the worker. */
#include "scan_records.h"
#include "app_mode.h"
#include "soc_osal.h"
#include "osal_timer.h"
#define SCAN_RING_SIZE 16U
#define SCAN_DATA_MAX 255U
#define SCAN_NAME_TYPE 0x0BU
#define SCAN_BAD_RESULT 0xF0000003U

/* Debugger reads slot only when guard is even and unchanged before/after copy. */
typedef struct {
    uint32_t guard;
    uint32_t serial;
    uint32_t ticks_lo;
    uint32_t ticks_hi;
    uint8_t addr_type;
    uint8_t addr[SLE_ADDR_LEN];
    uint8_t event_type;
    uint8_t rssi_raw;
    uint8_t data_status;
    uint8_t data_len;
    uint8_t data[SCAN_DATA_MAX];
} sle_scan_record_t;

volatile uint32_t g_sle_scan_total = 0U;
volatile uint32_t g_sle_scan_all_total = 0U;
volatile uint32_t g_sle_scan_ignored_total = 0U;
volatile uint32_t g_sle_scan_filter_enable = 1U;
volatile uint32_t g_sle_scan_overrun = 0U;
volatile uint32_t g_sle_scan_bad_result_count = 0U;
volatile uint32_t g_sle_scan_last_error = 0U;
volatile sle_scan_record_t g_sle_scan_ring[SCAN_RING_SIZE];

void scan_on_result(sle_seek_result_info_t *result) {
    if (result == NULL || (result->data_length != 0U && result->data == NULL)) {
        ++g_sle_scan_bad_result_count;
        g_sle_scan_last_error = SCAN_BAD_RESULT;
        return;
    }
    ++g_sle_scan_all_total;
    const uint8_t *addr = result->addr.addr;
    uint8_t target =
        (result->addr.type == 6U && addr[0] == 0xC2U && addr[1] == 0x53U && addr[2] == 0x4CU
         && addr[3] == 0x45U && addr[4] == 0x00U && (addr[5] == 0x01U || addr[5] == 0x03U));
    if (target == 0U) {
        ++g_sle_scan_ignored_total; /* non-target callbacks, even if the filter is disabled */
        if (g_sle_scan_filter_enable != 0U) {
            return;
        }
    }
    uint32_t serial = g_sle_scan_total + 1U;
    volatile sle_scan_record_t *slot = &g_sle_scan_ring[(serial - 1U) % SCAN_RING_SIZE];
    uint64_t ticks = osal_get_jiffies();
    slot->guard = (serial << 1) | 1U;
    __sync_synchronize();
    slot->serial = serial;
    slot->ticks_lo = (uint32_t)ticks;
    slot->ticks_hi = (uint32_t)(ticks >> 32);
    slot->addr_type = result->addr.type;
    for (unsigned int i = 0; i < SLE_ADDR_LEN; ++i) {
        slot->addr[i] = result->addr.addr[i];
    }
    slot->event_type = result->event_type;
    slot->rssi_raw = result->rssi;
    slot->data_status = result->data_status;
    slot->data_len = result->data_length;
    for (unsigned int i = 0; i < result->data_length; ++i) {
        slot->data[i] = result->data[i];
    }
    __sync_synchronize();
    slot->guard = serial << 1;
    __sync_synchronize();
    g_sle_scan_total = serial;
}

static void print_record(const sle_scan_record_t *r) {
    char name[SLE_NAME_MAX_LEN + 1U];
    uint32_t off = 0;
    uint8_t malformed = 0;
    name[0] = '\0';
    while (off < r->data_len) {
        uint8_t length = r->data[off]; /* legacy AD length includes the type byte */
        if (length == 0U) {
            break;
        }
        if ((uint32_t)length > (uint32_t)r->data_len - off - 1U) {
            malformed = 1U;
            break;
        }
        if (r->data[off + 1U] == SCAN_NAME_TYPE && name[0] == '\0') {
            uint32_t count = (uint32_t)length - 1U;
            if (count > SLE_NAME_MAX_LEN) {
                count = SLE_NAME_MAX_LEN;
            }
            for (uint32_t i = 0; i < count; ++i) {
                uint8_t ch = r->data[off + 2U + i];
                name[i] = (ch >= 0x20U && ch <= 0x7EU) ? (char)ch : '.';
            }
            name[count] = '\0';
        }
        off += (uint32_t)length + 1U;
    }
    osal_printk("[sle-rx] n=%u tick=%u:%u addr_type=%u addr=",
                r->serial,
                r->ticks_hi,
                r->ticks_lo,
                r->addr_type);
    for (unsigned int i = 0; i < SLE_ADDR_LEN; ++i) {
        osal_printk("%s%02X", i == 0U ? "" : ":", r->addr[i]);
    }
    osal_printk(" event=%u rssi=%d(raw=0x%02X) status=%u len=%u hex=",
                r->event_type,
                (int)(int8_t)r->rssi_raw,
                r->rssi_raw,
                r->data_status,
                r->data_len);
    for (unsigned int i = 0; i < r->data_len; ++i) {
        osal_printk("%02X", r->data[i]);
    }
    osal_printk(" name=%s malformed=%u\r\n", name[0] == '\0' ? "<none>" : name, malformed);
}

static void drain_records(uint32_t *cursor) {
    uint32_t total = g_sle_scan_total;
    if (total - *cursor > SCAN_RING_SIZE) {
        uint32_t lost = total - *cursor - SCAN_RING_SIZE;
        g_sle_scan_overrun += lost;
        *cursor += lost;
        osal_printk("[sle-rx] ring overrun: %u reports lost\r\n", lost);
    }
    while (*cursor != total) {
        uint32_t serial = *cursor + 1U;
        volatile sle_scan_record_t *slot = &g_sle_scan_ring[(serial - 1U) % SCAN_RING_SIZE];
        sle_scan_record_t copy;
        uint32_t before = slot->guard;
        if ((before & 1U) != 0U || before != (serial << 1)) {
            break;
        }
        __sync_synchronize();
        copy.serial = slot->serial;
        copy.ticks_lo = slot->ticks_lo;
        copy.ticks_hi = slot->ticks_hi;
        copy.addr_type = slot->addr_type;
        for (unsigned int i = 0; i < SLE_ADDR_LEN; ++i) {
            copy.addr[i] = slot->addr[i];
        }
        copy.event_type = slot->event_type;
        copy.rssi_raw = slot->rssi_raw;
        copy.data_status = slot->data_status;
        copy.data_len = slot->data_len;
        for (unsigned int i = 0; i < copy.data_len; ++i) {
            copy.data[i] = slot->data[i];
        }
        __sync_synchronize();
        if (slot->guard != before || copy.serial != serial) {
            break;
        }
        print_record(&copy);
        *cursor = serial;
    }
}

uint32_t scan_begin(uint32_t filter) {
    g_sle_scan_filter_enable = filter;
    return g_sle_scan_total;
}

void scan_monitor(uint32_t cursor) {
    while (!app_wait_stop(20U)) {
        drain_records(&cursor);
    }
    drain_records(&cursor);
}
