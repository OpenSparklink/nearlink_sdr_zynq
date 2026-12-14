/* SPDX-License-Identifier: AGPL-3.0-only */
/* Access profile for the pinned 1.10.108 controller library.
 * This is a link-time adapter, not a public SDK parameter API.
 * em_wr is called by initiate_pack_con_ind with env+154 and 60 bytes.
 * set_rx_desc copies that same buffer to start_acl_fsm, which passes it
 * to acb_init_task_param. Never patch just the exchange-memory copy.
 */
#include "controller_profile.h"
#include <string.h>
#include "sle_connection_manager.h"
#include "soc_osal.h"
#include "tcxo.h"

enum {
    ACCESS_INDICATION_SIZE = 60,
    INITIATOR_INDICATION_OFFSET = 154,
    ACB_ROLE_OFFSET = 60
};

static bool user_profile_active, user_rate_only, user_profile_ft2;
static unsigned user_profile_pilot = 3u;

extern uint32_t __real_evt_task_gle_acb_start(uint32_t id, const uint8_t *param);
uint32_t __wrap_evt_task_gle_acb_start(uint32_t id, const uint8_t *param);
extern const uint16_t g_em_comm_sed_offset;
extern const uint8_t *evt_task_gle_acb_get_phy_info(uint32_t id);
/* 1.10.108 evt_task_gle_acb_update_sed_phy_info programs these halfwords.
 * Snapshot the controller's exchange-memory descriptor after setup, before
 * scheduling the first event. Retained across disconnect for SWD readout. */
volatile struct {
    uint32_t starts, connection_id, role;
    uint8_t first_format, second_format, first_bw, second_bw;
    uint8_t sed_tx_format, sed_rx_format, sed_tx_bw, sed_rx_bw;
} g_sle_probe_link_phy;

/* SDK 1.10.108 stores TX modulation in SED[92] bits 14:13 and coding
 * in SED[126] bits 3:2. Use the SDK's own inverse MCS table. */
extern uint8_t evt_task_gle_get_mcs_by_polar_and_rate(uint8_t polar, uint8_t rate);
uint8_t sle_user_sed_tx_mcs(uint16_t conn) {
    const volatile uint16_t *sed =
        (const volatile uint16_t *)(uintptr_t)(0x49010000u + g_em_comm_sed_offset + 196u * conn);
    return evt_task_gle_get_mcs_by_polar_and_rate((sed[126 / 2] >> 2) & 3u,
                                                  (sed[92 / 2] >> 13) & 3u);
}

static void capture_link_phy(uint32_t id, const uint8_t *param) {
    const uint8_t *phy = evt_task_gle_acb_get_phy_info(id);
    const volatile uint16_t *sed =
        (const volatile uint16_t *)(uintptr_t)(0x49010000u + g_em_comm_sed_offset + 196u * id);
    uint16_t rates = sed[92 / 2];
    g_sle_probe_link_phy.connection_id = id;
    g_sle_probe_link_phy.role = param[ACB_ROLE_OFFSET];
    g_sle_probe_link_phy.first_format = phy[0];
    g_sle_probe_link_phy.second_format = phy[1];
    g_sle_probe_link_phy.first_bw = phy[2];
    g_sle_probe_link_phy.second_bw = phy[3];
    g_sle_probe_link_phy.sed_tx_format = (sed[168 / 2] >> 10) & 3u;
    g_sle_probe_link_phy.sed_rx_format = (sed[154 / 2] >> 13) & 3u;
    g_sle_probe_link_phy.sed_tx_bw = (rates >> 8) & 7u;
    g_sle_probe_link_phy.sed_rx_bw = rates & 7u;
    ++g_sle_probe_link_phy.starts;
}

extern uint8_t *evt_task_gle_initiate_get_env(void);
extern const uint16_t *evt_task_gle_acb_get_effective_data_length(uint32_t id);
extern uint32_t __real_em_wr(void *src, uint32_t capacity, uint32_t offset, uint32_t size);
uint32_t __wrap_em_wr(void *src, uint32_t capacity, uint32_t offset, uint32_t size);

volatile uint32_t g_sle_probe_connection_bw;

volatile uint32_t g_sle_probe_profile_enable;
volatile uint32_t g_sle_probe_profile_packed;
volatile uint32_t g_sle_probe_profile_inherited;
volatile uint32_t g_sle_probe_profile_fault;
volatile uint32_t g_sle_probe_profile_role;
uint8_t g_sle_probe_profile_wire[ACCESS_INDICATION_SIZE];
uint8_t g_sle_probe_profile_connection[ACCESS_INDICATION_SIZE];
uint16_t g_sle_probe_profile_lengths[4];

static volatile uint32_t resource_refusals;
static unsigned min_start_slots;

void sle_user_set_min_start_slots(unsigned slots) {
    min_start_slots = slots;
}

uint32_t sle_user_resource_refusals(void) {
    return resource_refusals;
}

void sle_user_profile_begin(void) {
    user_profile_active = true;
    g_sle_probe_link_phy.starts = 0;
}

void sle_user_profile_select(bool e310, unsigned option) {
    unsigned rate = option % 10u;
    unsigned mode = option / 10u;
    g_sle_probe_profile_packed = 0;
    g_sle_probe_profile_inherited = 0;
    g_sle_probe_profile_fault = 0;
    g_sle_probe_connection_bw = rate == 4 ? SLE_PHY_4M : rate == 2 ? SLE_PHY_2M : SLE_PHY_1M;
    user_rate_only = !e310 && rate != 1 && mode == 0;
    user_profile_ft2 = e310 && mode != 0;
    user_profile_pilot = mode == 2 ? 0u : mode == 1 ? 2u : 3u;
    g_sle_probe_profile_enable = e310;
}

bool sle_user_profile_is_ft2(void) {
    return user_profile_ft2;
}

void sle_user_profile_end(void) {
    g_sle_probe_profile_enable = 0;
    user_rate_only = false;
    user_profile_ft2 = false;
    user_profile_pilot = 3u;
    user_profile_active = false;
    sle_uart_security_cancel();
}

static unsigned field_get(const uint8_t *p, unsigned bit, unsigned width) {
    unsigned value = 0;
    for (unsigned i = 0; i < width; ++i) {
        unsigned pos = bit + i;
        value |= ((p[pos / 8] >> (pos % 8)) & 1u) << i;
    }
    return value;
}

static void field_put(uint8_t *p, unsigned bit, unsigned width, unsigned value) {
    for (unsigned i = 0; i < width; ++i) {
        unsigned pos = bit + i;
        uint8_t mask = (uint8_t)(1u << (pos % 8));
        p[pos / 8] = (uint8_t)((p[pos / 8] & ~mask) | (((value >> i) & 1u) ? mask : 0));
    }
}

static void set_ft1_rates(uint8_t *p) {
    field_put(p, 184, 4, 0);
    field_put(p, 188, 4, 0);
    field_put(p, 256, 2, g_sle_probe_connection_bw);
    field_put(p, 258, 2, g_sle_probe_connection_bw);
}

static void apply_e310_profile(uint8_t *p) {
    /* Keep period, identities and 125 us IFS.
     * 40/40 reserves 10.25 ms within the existing 12.5 ms period.
     * FT1 profile; the adapted indication is checked
     * against the independent receiver's capture.
     */
    /* Delay event zero by whole groups so its channel and phase stay aligned.
     * The last auxiliary self-observation precedes ACCESS_REQ by 2.5 ms;
     * the 10.25 ms grant must also fit inside the E310 calibration lease. */
    const unsigned slot_us = 125u;
    const unsigned max_start_us = 250000u - 2500u - (40u + 40u + 2u) * slot_us;
    unsigned group_slots = field_get(p, 56, 16);
    unsigned start_us = field_get(p, 32, 24);
    unsigned delay_slots;
    if (min_start_slots) {
        /* Keep the native sub-slot timing. The request and local ACL inherit
         * the same adjusted start slot even when the phase changes. */
        unsigned minimum = min_start_slots * slot_us;
        delay_slots = start_us < minimum ? (minimum - start_us + slot_us - 1u) / slot_us : 0u;
    } else {
        unsigned groups = 4u;
        while (groups && start_us + groups * group_slots * slot_us > max_start_us)
            --groups;
        delay_slots = groups * group_slots;
    }
    field_put(p, 0, 32, (field_get(p, 0, 32) + delay_slots) & 0x3fffffff);
    field_put(p, 32, 24, start_us + delay_slots * slot_us);
    /* The initiator's master role is carried separately at offset
     * 60 into acb_init; it selects TX-first in the controller.
     * first_second describes the receiving T, so advertise T-second
     * to match the actual G-first execution.
     */
    unsigned format = user_profile_ft2 ? 1u : 0u;
    field_put(p, 182, 1, 1);
    field_put(p, 184, 4, format);
    field_put(p, 188, 4, format);
    field_put(p, 194, 6, 26);
    field_put(p, 200, 3, 7);
    field_put(p, 256, 2, g_sle_probe_connection_bw);
    field_put(p, 258, 2, g_sle_probe_connection_bw);
    field_put(p, 260, 2, user_profile_pilot);
    field_put(p, 262, 2, user_profile_pilot);
    field_put(p, 264, 11, 255);
    field_put(p, 275, 11, 255);
    field_put(p, 286, 9, 40);
    field_put(p, 295, 9, 40);
    memcpy(g_sle_probe_profile_wire, p, ACCESS_INDICATION_SIZE);
    ++g_sle_probe_profile_packed;
}

static bool is_access_indication(void *src, uint32_t capacity, uint32_t size) {
    if (capacity != ACCESS_INDICATION_SIZE || size != ACCESS_INDICATION_SIZE)
        return false;
    uint8_t *env = evt_task_gle_initiate_get_env();
    return env && src == env + INITIATOR_INDICATION_OFFSET;
}

uint32_t __wrap_em_wr(void *src, uint32_t capacity, uint32_t offset, uint32_t size) {
    /* WS63 peers use native scheduling and security. Only FT1 rates change. */
    if (user_rate_only && is_access_indication(src, capacity, size))
        set_ft1_rates(src);
    if (g_sle_probe_profile_enable && is_access_indication(src, capacity, size))
        apply_e310_profile(src);
    return __real_em_wr(src, capacity, offset, size);
}

uint32_t __wrap_evt_task_gle_acb_start(uint32_t id, const uint8_t *param) {
    if (g_sle_probe_profile_enable && g_sle_probe_profile_packed) {
        memcpy(g_sle_probe_profile_connection, param, ACCESS_INDICATION_SIZE);
        g_sle_probe_profile_role = param[ACB_ROLE_OFFSET];
        const uint16_t *lengths = evt_task_gle_acb_get_effective_data_length(id);
        memcpy(g_sle_probe_profile_lengths, lengths, sizeof(g_sle_probe_profile_lengths));
        /* The library initially negotiates 31-byte payloads. Check actual
         * TX/RX limits as well as propagation of the full indication.
         */
        if (memcmp(param, g_sle_probe_profile_wire, ACCESS_INDICATION_SIZE)
            || g_sle_probe_profile_role != 0 || lengths[0] > 255 || lengths[2] > 255) {
            g_sle_probe_profile_fault = 1;
            return 0x20;
        }
        ++g_sle_probe_profile_inherited;
    }
    if (user_profile_active)
        capture_link_phy(id, param);
    return __real_evt_task_gle_acb_start(id, param);
}

/* The pinned controller enables CCM and queues 0007 immediately after 0006.
 * Keep the queued message for two connection intervals: the radio continues
 * sending EMPTY ACKs, allowing the T owner to retire its final plaintext and
 * activate security. No controller thread sleeps, and empty frames consume no
 * CCM packet counter. The UART worker releases this message through the same
 * FSM enqueue API. */
extern void __real_fsm_send_msg(uint32_t destination, uint32_t source, uint32_t id, void *message);
extern void fsm_msg_buf_free(void *message);
static struct {
    void *message;
    uint32_t destination, source, id;
    uint64_t release_us;
} security_start;
volatile uint32_t g_sle_probe_security_delayed, g_sle_probe_security_released;

void __wrap_fsm_send_msg(uint32_t destination, uint32_t source, uint32_t id, void *message) {
    const uint8_t *p = message;
    /* SDK 1.10.108 rsp_rx_handle posts the addressed initiator response;
     * byte 1 is the decoded request response type. Count across G restarts. */
    if (g_sle_probe_profile_enable && id == 0xb006c && p && p[1] == 2)
        ++resource_refusals;
    if (g_sle_probe_profile_enable && id == 0xb0006 && (destination & 0xffff0000u) == 0x500000 && p
        && p[0] == 7 && p[1] == 0) {
        unsigned flags = osal_irq_lock();
        if (!security_start.message) {
            security_start.destination = destination;
            security_start.source = source;
            security_start.id = id;
            security_start.release_us =
                uapi_tcxo_get_us() + 2u * g_sle_probe_connection_interval * 125u;
            security_start.message = message;
            ++g_sle_probe_security_delayed;
            osal_irq_restore(flags);
            return;
        }
        osal_irq_restore(flags);
    }
    __real_fsm_send_msg(destination, source, id, message);
}
void sle_uart_security_poll(void) {
    unsigned flags = osal_irq_lock();
    if (security_start.message && uapi_tcxo_get_us() >= security_start.release_us) {
        void *message = security_start.message;
        uint32_t destination = security_start.destination, source = security_start.source;
        uint32_t id = security_start.id;
        security_start.message = NULL;
        ++g_sle_probe_security_released;
        osal_irq_restore(flags);
        __real_fsm_send_msg(destination, source, id, message);
        return;
    }
    osal_irq_restore(flags);
}
void sle_uart_security_cancel(void) {
    unsigned flags = osal_irq_lock();
    void *message = security_start.message;
    security_start.message = NULL;
    osal_irq_restore(flags);
    if (message)
        fsm_msg_buf_free(message);
}
