/* SPDX-License-Identifier: AGPL-3.0-only */
/* One SSAP endpoint, selected by the AT owner for the current session. */
#include "user_role.h"
#include "controller_profile.h"
#include "uart_discovery.h"
#include <stdarg.h>
#include <string.h>
#include "app_mode.h"
#include "marker.h"
#include "sle_debug_trace.h"
#include "at.h"
#include "securec.h"
#include "sle_connection_manager.h"
#include "sle_device_discovery.h"
#include "sle_ssap_client.h"
#include "sle_ssap_server.h"
#include "sle_errcode.h"
#include "soc_osal.h"
#include "tcxo.h"

enum {
    APP_MTU = 520,
    VALUE_MAX = 512,
    RX_DEPTH = 4
};
static const uint8_t e310_peer[] = {0xc2, 0x53, 0x4c, 0x45, 0x00, 0x20};
volatile uint32_t g_sle_probe_connection_interval = 200;

struct packet {
    uint16_t length;
    uint8_t bytes[VALUE_MAX];
};
static bool require_security = true;
static sle_addr_t selected_address, previous_address;
static bool address_selected, previous_saved;

bool app_user_select_address(const uint8_t *address) {
    if (address) {
        /* Use a locally administered unicast address in the SDK public-address slot. */
        if ((address[0] & 3U) != 2U || memcmp(address, e310_peer, SLE_ADDR_LEN) == 0)
            return false;
        memcpy(selected_address.addr, address, SLE_ADDR_LEN);
    }
    address_selected = address != NULL;
    return true;
}

/* The SDK accepts only PUBLIC for get/set. Read back its host copy after controller submission. */
static errcode_t prepare_address(sle_addr_t *local) {
    errcode_t rc = sle_get_local_addr(local);
    if (rc || (!address_selected && !previous_saved))
        return rc;
    if (address_selected && !previous_saved) {
        previous_address = *local;
        previous_saved = true;
    }
    sle_addr_t *desired = address_selected ? &selected_address : &previous_address;
    rc = sle_set_local_addr(desired);
    if (rc)
        return rc;
    rc = sle_get_local_addr(local);
    if (rc)
        return rc;
    if (memcmp(local->addr, desired->addr, SLE_ADDR_LEN) != 0)
        return ERRCODE_SLE_FAIL;
    if (!address_selected)
        previous_saved = false;
    return ERRCODE_SUCC;
}

struct traffic {
    unsigned submitted, submitted_bytes, submit_failed, confirmed, confirm_failed;
    unsigned received, received_bytes, dropped;
    uint64_t first_rx_us, last_rx_us;
};
static struct traffic traffic;

void app_user_set_security(bool secure) {
    require_security = secure;
}
bool app_user_secure(void) {
    return require_security;
}

void app_user_set_connection_interval(uint32_t slots) {
    g_sle_probe_connection_interval = slots;
}

uint32_t app_user_connection_interval(void) {
    return g_sle_probe_connection_interval;
}

static struct {
    bool initiator, filter_address, server_registered;
    uint8_t preferred[SLE_ADDR_LEN];
    sle_addr_t peer;
    uint16_t conn_id, service, property;
    uint8_t server;
    volatile bool active, enabled, disabled, announced, matched, seek_stopped, connected,
        disconnected, paired, encrypted, discovered, ready, tx_busy, tx_queued, tx_ft2, tx_no_pilot;
    volatile uint16_t mtu;
    volatile errcode_t error;
    struct packet tx, rx[RX_DEPTH];
    unsigned rx_read, rx_write, rx_count;
    unsigned interop_count, interop_seq;
    uint64_t interop_next_us;
} session;

static void report(const char *fmt, ...) {
    char line[152];
    va_list args;
    va_start(args, fmt);
    int count = vsnprintf_s(line, sizeof(line), sizeof(line) - 1, fmt, args);
    va_end(args);
    if (count > 0)
        uapi_at_report_to_single_channel(AT_UART_PORT, line);
}

void app_user_stats(void) {
    unsigned irq = osal_irq_lock();
    struct traffic t = traffic;
    osal_irq_restore(irq);
    report("+SLESTATS:ACCESS,resource_refusals=%u\r\n", (unsigned)sle_user_resource_refusals());
    report("+SLESTATS:TX,submitted=%u,bytes=%u,failed=%u,write_confirm=%u,confirm_failed=%u\r\n",
           t.submitted,
           t.submitted_bytes,
           t.submit_failed,
           t.confirmed,
           t.confirm_failed);
    report("+SLESTATS:RX,received=%u,bytes=%u,report_dropped=%u,first_to_last_us=%llu\r\n",
           t.received,
           t.received_bytes,
           t.dropped,
           (unsigned long long)(t.last_rx_us - t.first_rx_us));
}

static void count_submit(errcode_t status, uint16_t length) {
    unsigned irq = osal_irq_lock();
    if (status) {
        ++traffic.submit_failed;
    } else {
        ++traffic.submitted;
        traffic.submitted_bytes += length;
    }
    osal_irq_restore(irq);
}

static bool security_ready(void) {
    return !session.error && (!require_security || (session.paired && session.encrypted));
}

static void record_error(const char *operation, errcode_t rc) {
    if (rc) {
        session.error = rc;
        report("+SLEUSER:ERROR,%s,%08x\r\n", operation, (unsigned)rc);
    }
}

static void on_enable(errcode_t rc) {
    if (session.active) {
        SLE_TRACE(SLE_T_ENABLE_CB, rc, 0, 0, 0, 0, 0);
        record_error("enable", rc);
        session.enabled = rc == 0;
    }
}
static void on_disable(errcode_t rc) {
    record_error("disable", rc);
    session.disabled = rc == 0;
}
static void on_seek(errcode_t rc) {
    if (session.active) {
        SLE_TRACE(session.initiator ? SLE_T_SCAN_ENABLE_CB : SLE_T_ADV_ENABLE_CB,
                  rc,
                  0,
                  0,
                  0,
                  0,
                  0);
        record_error("seek", rc);
        session.announced = !rc;
    }
}
static void on_announce(uint32_t handle, errcode_t rc) {
    if (handle == UART_ANNOUNCE_HANDLE)
        on_seek(rc);
}
static void on_seek_stop(errcode_t rc) {
    if (session.active) {
        SLE_TRACE(SLE_T_SCAN_DISABLE_CB, rc, 0, 0, 0, 0, 0);
        record_error("seek-stop", rc);
        session.seek_stopped = !rc;
    }
}
static void on_result(sle_seek_result_info_t *result) {
    if (!session.active || !session.initiator || session.matched || !result || !result->data
        || (session.filter_address && memcmp(result->addr.addr, session.preferred, SLE_ADDR_LEN)))
        return;
    if (uart_discovery_matches(result)) {
        SLE_TRACE(SLE_T_NAME_MATCH,
                  result->data_length,
                  result->event_type,
                  result->addr.type,
                  sle_trace_pack(result->addr.addr, 4),
                  sle_trace_pack(result->addr.addr + 4, 2),
                  1);
        session.peer = result->addr;
        session.matched = true;
    }
}

static void on_connection(uint16_t conn,
                          const sle_addr_t *peer,
                          sle_acb_state_t state,
                          sle_pair_state_t pair,
                          sle_disc_reason_t reason) {
    if (!session.active)
        return;
    SLE_TRACE(SLE_T_CONN_CB, conn, state, pair, reason, 0, 0);
    if (state == SLE_ACB_STATE_CONNECTED && peer) {
        session.peer = *peer;
        session.conn_id = conn;
        session.connected = true;
        session.paired = pair == SLE_PAIR_PAIRED;
        report("+SLEUSER:CONNECTED,%u,%u\r\n", conn, pair);
        session.tx_ft2 = sle_user_profile_is_ft2();
        session.tx_no_pilot = false;
        if (session.initiator && session.tx_ft2) {
            errcode_t mcs_rc = sle_set_mcs(conn, SLE_MCS_06);
            report("+SLEUSER:MCS,%u,%u,%08x\r\n", conn, SLE_MCS_06, (unsigned)mcs_rc);
            if (mcs_rc)
                record_error("mcs", mcs_rc);
        }
        if (!require_security && pair != SLE_PAIR_NONE)
            record_error("unexpected-bond", ERRCODE_SLE_FAIL);
        else if (require_security && session.initiator && pair == SLE_PAIR_NONE)
            record_error("pair-request", sle_pair_remote_device(peer));
    } else if (state == SLE_ACB_STATE_DISCONNECTED) {
        session.ready = false;
        session.connected = false;
        session.disconnected = true;
        report("+SLEUSER:DISCONNECTED,%u\r\n", reason);
    }
}
static void on_pair(uint16_t conn, const sle_addr_t *peer, errcode_t rc) {
    (void)peer;
    if (!session.active || !session.connected || conn != session.conn_id)
        return;
    SLE_TRACE(SLE_T_PAIR_CB, conn, rc, 0, 0, 0, 0);
    if (!require_security) {
        session.ready = false;
        record_error("unexpected-pair", rc ? rc : ERRCODE_SLE_FAIL);
        return;
    }
    record_error("pair", rc);
    session.paired = !rc;
    report("+SLEUSER:PAIR,%u,%08x\r\n", conn, (unsigned)rc);
}
static void
on_auth(uint16_t conn, const sle_addr_t *peer, errcode_t rc, const sle_auth_info_evt_t *evt) {
    (void)peer;
    if (!session.active || !session.connected || conn != session.conn_id)
        return;
    SLE_TRACE(SLE_T_AUTH_CB,
              conn,
              rc,
              evt ? evt->crypto_algo : 0,
              evt ? evt->key_deriv_algo : 0,
              evt ? evt->integr_chk_ind : 0,
              evt ? evt->is_bond : 0);
    if (!require_security) {
        session.ready = false;
        record_error("unexpected-auth", rc ? rc : ERRCODE_SLE_FAIL);
        return;
    }
    if (!rc && (!evt || evt->integr_chk_ind != SLE_ENCRYPTION_ENABLE_INTEGRITY_CHK_ENABLE))
        rc = ERRCODE_SLE_FAIL;
    record_error("authentication", rc);
    session.encrypted = !rc;
    if (evt)
        report("+SLEUSER:AUTH,%u,%08x,crypto=%u,kdf=%u,integr=%u\r\n",
               conn,
               (unsigned)rc,
               evt->crypto_algo,
               evt->key_deriv_algo,
               evt->integr_chk_ind);
}

static bool current_link(uint16_t conn) {
    return session.active && session.connected && session.conn_id == conn;
}
static void on_exchange(uint8_t client, uint16_t conn, ssap_exchange_info_t *info, errcode_t rc) {
    if (!session.initiator || !current_link(conn))
        return;
    SLE_TRACE(SLE_T_EXCHANGE_CB,
              client,
              conn,
              rc,
              info ? info->mtu_size : 0,
              info ? info->version : 0,
              0);
    if (!rc && info) {
        session.mtu = info->mtu_size;
        ssapc_find_structure_param_t find = {.type = SSAP_FIND_TYPE_PROPERTY,
                                             .start_hdl = 1,
                                             .end_hdl = UINT16_MAX};
        rc = ssapc_find_structure(client, conn, &find);
    }
    record_error("discover", rc);
}
static void
on_property(uint8_t client, uint16_t conn, ssapc_find_property_result_t *prop, errcode_t rc) {
    (void)client;
    if (!session.initiator || !current_link(conn) || rc || !prop)
        return;
    SLE_TRACE(SLE_T_PROPERTY_CB,
              client,
              conn,
              rc,
              prop->handle,
              prop->operate_indication,
              prop->descriptors_count);
    if (prop->uuid.len == 2 && prop->uuid.uuid[14] == 0x23 && prop->uuid.uuid[15] == 0x23)
        session.property = prop->handle;
}
static void
on_discovered(uint8_t client, uint16_t conn, ssapc_find_structure_result_t *result, errcode_t rc) {
    (void)client;
    (void)result;
    if (!session.initiator || !current_link(conn))
        return;
    SLE_TRACE(SLE_T_DISCOVERY_DONE_CB,
              client,
              conn,
              rc,
              result ? result->type : 0,
              result ? result->uuid.len : 0,
              0);
    record_error("property", rc ? rc : session.property ? 0 : ERRCODE_SSAP_INVALID_HANDLE);
    session.discovered = rc == 0 && session.property;
}
static void on_mtu(uint8_t server, uint16_t conn, ssap_exchange_info_t *info, errcode_t rc) {
    /* SDK 1.10.108 reports this connection-wide event with server ID zero. */
    if (session.initiator || !current_link(conn))
        return;
    SLE_TRACE(SLE_T_EXCHANGE_CB,
              server,
              conn,
              rc,
              info ? info->mtu_size : 0,
              info ? info->version : 0,
              0);
    record_error("mtu", rc);
    if (!rc && info) {
        session.mtu = info->mtu_size;
        session.discovered = true;
    }
}
static void receive_value(const uint8_t *data, uint16_t len) {
    if (!security_ready() || !data || !len || len > VALUE_MAX)
        return;
    unsigned irq = osal_irq_lock();
    uint64_t now = uapi_tcxo_get_us();
    if (!traffic.received)
        traffic.first_rx_us = now;
    traffic.last_rx_us = now;
    ++traffic.received;
    traffic.received_bytes += len;
    if (session.rx_count == RX_DEPTH) {
        ++traffic.dropped;
    } else {
        struct packet *pkt = &session.rx[session.rx_write];
        memcpy(pkt->bytes, data, len);
        pkt->length = len;
        session.rx_write = (session.rx_write + 1) % RX_DEPTH;
        ++session.rx_count;
    }
    osal_irq_restore(irq);
}
static void on_value(uint8_t client, uint16_t conn, ssapc_handle_value_t *value, errcode_t rc) {
    (void)client;
    if (session.initiator && current_link(conn) && !rc && value
        && value->handle == session.property)
        receive_value(value->data, value->data_len);
}
static void on_notify(uint8_t client, uint16_t conn, ssapc_handle_value_t *value, errcode_t rc) {
    SLE_TRACE(SLE_T_NOTIFY_CB, client, conn, rc, value ? value->data_len : 0, 0, 0);
    on_value(client, conn, value, rc);
}
static void on_indicate(uint8_t client, uint16_t conn, ssapc_handle_value_t *value, errcode_t rc) {
    SLE_TRACE(SLE_T_INDICATE_CB, client, conn, rc, value ? value->data_len : 0, 0, 0);
    on_value(client, conn, value, rc);
}
static void on_write(uint8_t server, uint16_t conn, ssaps_req_write_cb_t *req, errcode_t rc) {
    if (session.initiator || !current_link(conn) || server != session.server || !req)
        return;
    SLE_TRACE(SLE_T_WRITE_CB, server, conn, rc, req->handle, req->length, 1);
    if (!rc && !security_ready())
        rc = ERRCODE_SSAP_BEARER_NOT_ENCRYPTED;
    if (!rc && req->handle != session.property)
        rc = ERRCODE_SSAP_INVALID_HANDLE;
    if (!rc && req->type == SSAP_PROPERTY_TYPE_VALUE)
        receive_value(req->value, req->length);
    if (req->need_rsp) {
        ssaps_send_rsp_t rsp = {.request_id = req->request_id, .status = (uint8_t)rc};
        record_error("write-response", ssaps_send_response(server, conn, &rsp));
    }
}
static void
on_confirmation(uint8_t client, uint16_t conn, ssapc_write_result_t *write, errcode_t rc) {
    (void)client;
    (void)write;
    if (!session.initiator || !current_link(conn))
        return;
    SLE_TRACE(SLE_T_WRITE_CB,
              client,
              conn,
              rc,
              write ? write->handle : 0,
              write ? write->type : 0,
              write ? write->data_len : 0);
    unsigned irq = osal_irq_lock();
    if (rc)
        ++traffic.confirm_failed;
    else
        ++traffic.confirmed;
    osal_irq_restore(irq);
    report("+SLEUSER:WRITE_CONFIRM,%u,%08x\r\n", session.tx.length, (unsigned)rc);
    session.tx_busy = false;
}
static void on_service(uint8_t server, uint16_t handle, errcode_t rc) {
    if (session.active && !session.initiator && server == session.server
        && handle == session.service) {
        SLE_TRACE(SLE_T_SERVICE_START_CB, server, handle, rc, 0, 0, 0);
        record_error("service", rc);
        /* Service may start before a connection exists; MTU callback enables data. */
    }
}
static errcode_t register_discovery(void) {
    static sle_announce_seek_callbacks_t cb = {.sle_enable_cb = on_enable,
                                               .sle_disable_cb = on_disable,
                                               .seek_enable_cb = on_seek,
                                               .seek_disable_cb = on_seek_stop,
                                               .seek_result_cb = on_result,
                                               .announce_enable_cb = on_announce};
    return sle_announce_seek_register_callbacks(&cb);
}
static void on_phy(uint16_t conn, errcode_t status, const sle_set_phy_t *phy) {
    app_marker_phy(conn, status, phy);
    if (!current_link(conn) || !phy)
        return;
    report("+SLEUSER:PHY,%u,rc=%08x,format=%u/%u,bw=%u/%u,pilot=%u/%u\r\n",
           conn,
           (unsigned)status,
           phy->tx_format,
           phy->rx_format,
           phy->tx_phy,
           phy->rx_phy,
           phy->tx_pilot_density,
           phy->rx_pilot_density);
    if (!status) {
        session.tx_ft2 = phy->tx_format == SLE_RADIO_FRAME_2;
        session.tx_no_pilot = phy->tx_pilot_density == SLE_PHY_PILOT_DENSITY_NO;
    }
    if (!status && session.initiator && session.tx_ft2
        && !memcmp(session.peer.addr, e310_peer, SLE_ADDR_LEN)) {
        uint8_t mcs = session.tx_no_pilot ? SLE_MCS_08 : SLE_MCS_06;
        errcode_t rc = sle_set_mcs(conn, mcs);
        report("+SLEUSER:MCS,%u,%u,%08x\r\n", conn, mcs, (unsigned)rc);
    }
}

static bool encrypted_e310_gateway(uint16_t *conn) {
    unsigned irq = osal_irq_lock();
    bool valid = session.active && session.ready && session.connected && session.initiator
                 && session.encrypted && !memcmp(session.peer.addr, e310_peer, SLE_ADDR_LEN);
    if (valid)
        *conn = session.conn_id;
    osal_irq_restore(irq);
    return valid;
}

int app_user_change_mcs(unsigned mcs) {
    uint16_t conn;
    if ((mcs != SLE_MCS_06 && mcs != SLE_MCS_08) || !encrypted_e310_gateway(&conn)
        || !session.tx_ft2 || ((mcs == SLE_MCS_08) != session.tx_no_pilot))
        return -1;
    errcode_t rc = sle_set_mcs(conn, mcs);
    report("+SLEUSER:MCS,%u,%u,%08x\r\n", conn, mcs, (unsigned)rc);
    return rc ? -1 : 0;
}

int app_user_read_mcs(void) {
    uint16_t conn;
    if (!encrypted_e310_gateway(&conn) || !session.tx_ft2)
        return -1;
    report("+SLEUSER:TX_MCS,%u,%u\r\n", conn, sle_user_sed_tx_mcs(conn));
    return 0;
}

int app_user_change_phy(unsigned option) {
    uint16_t conn;
    unsigned rate = option % 10u, mode = option / 10u;
    if ((rate != 1 && rate != 2 && rate != 4) || mode > 3 || !encrypted_e310_gateway(&conn))
        return -1;
    uint8_t bw = rate == 1 ? SLE_PHY_1M : rate == 2 ? SLE_PHY_2M : SLE_PHY_4M;
    uint8_t format = mode ? SLE_RADIO_FRAME_2 : SLE_RADIO_FRAME_1;
    uint8_t pilot = mode == 2   ? SLE_PHY_PILOT_DENSITY_4_TO_1
                    : mode == 1 ? SLE_PHY_PILOT_DENSITY_16_TO_1
                                : SLE_PHY_PILOT_DENSITY_NO;
    sle_set_phy_t phy = {.tx_format = format,
                         .rx_format = format,
                         .tx_phy = bw,
                         .rx_phy = bw,
                         .tx_pilot_density = pilot,
                         .rx_pilot_density = mode == 3 ? SLE_PHY_PILOT_DENSITY_16_TO_1 : pilot,
                         .g_feedback = 26,
                         .t_feedback = 7};
    errcode_t rc = sle_set_phy_param(conn, &phy);
    report("+SLEUSER:PHY_REQUEST,%u,%u,%08x\r\n", conn, option, (unsigned)rc);
    return rc ? -1 : 0;
}
static errcode_t register_role(void) {
    static sle_connection_callbacks_t connection = {.connect_state_changed_cb = on_connection,
                                                    .set_phy_cb = on_phy,
                                                    .auth_complete_cb = on_auth,
                                                    .pair_complete_cb = on_pair};
    static ssapc_callbacks_t client = {.exchange_info_cb = on_exchange,
                                       .ssapc_find_property_cbk = on_property,
                                       .find_structure_cmp_cb = on_discovered,
                                       .notification_cb = on_notify,
                                       .indication_cb = on_indicate,
                                       .write_cfm_cb = on_confirmation};
    static ssaps_callbacks_t server = {.write_request_cb = on_write,
                                       .mtu_changed_cb = on_mtu,
                                       .start_service_cb = on_service};
    errcode_t rc = sle_connection_register_callbacks(&connection);
    if (rc)
        return rc;
    return session.initiator ? ssapc_register_callbacks(&client)
                             : ssaps_register_callbacks(&server);
}

static void print_address(const char *which, const sle_addr_t *addr) {
    report("+SLEUSER:%s,%02X%02X%02X%02X%02X%02X,type=%u\r\n",
           which,
           addr->addr[0],
           addr->addr[1],
           addr->addr[2],
           addr->addr[3],
           addr->addr[4],
           addr->addr[5],
           addr->type);
}
static errcode_t connect_peer(void) {
    print_address("PEER", &session.peer);
    bool e310 = memcmp(session.peer.addr, e310_peer, sizeof(e310_peer)) == 0;
    sle_user_profile_select(e310, app_mode_option());
    /* The E310 qualification profile explicitly starts a fresh security session. */
    uint8_t pair_state = SLE_PAIR_NONE;
    errcode_t rc = sle_get_pair_state(&session.peer, &pair_state);
    if (!rc && e310 && require_security && pair_state == SLE_PAIR_PAIRED) {
        rc = sle_remove_paired_remote_device(&session.peer);
        if (rc)
            return rc;
    }
    if (e310) {
        sle_default_connect_param_t p = {.initiate_phys = 1,
                                         .gt_negotiate = 1,
                                         .scan_interval = 32,
                                         .scan_window = 32,
                                         .min_interval = g_sle_probe_connection_interval,
                                         .max_interval = g_sle_probe_connection_interval,
                                         .timeout = 508};
        rc = sle_default_connection_param_set(&p);
        if (rc)
            return rc;
    }
    return sle_connect_remote_device(&session.peer);
}
static sle_uuid_t uart_uuid(uint8_t byte) {
    sle_uuid_t u = {.len = 2, .uuid = {0x37, 0xbe, 0xa8, 0x80, 0xfc, 0x70, 0x11, 0xea, 0xb7, 0x20}};
    u.uuid[14] = byte;
    u.uuid[15] = byte;
    return u;
}
static errcode_t start_server(void) {
    sle_uuid_t app = {.len = 2, .uuid = {0x12, 0x34}};
    errcode_t rc = ssaps_register_server(&app, &session.server);
    if (rc)
        return rc;
    session.server_registered = true;
    sle_uuid_t service = uart_uuid(0x22);
    rc = ssaps_add_service_sync(session.server, &service, true, &session.service);
    if (rc)
        return rc;
    const uint16_t permissions = SSAP_PERMISSION_READ | SSAP_PERMISSION_WRITE
                                 | (require_security ? SSAP_PERMISSION_ENCRYPTION_NEED : 0);
    uint8_t value = 0;
    ssaps_property_info_t prop = {.uuid = uart_uuid(0x23),
                                  .permissions = permissions,
                                  .operate_indication = SSAP_OPERATE_INDICATION_BIT_READ
                                                        | SSAP_OPERATE_INDICATION_BIT_WRITE
                                                        | SSAP_OPERATE_INDICATION_BIT_NOTIFY,
                                  .value = &value,
                                  .value_len = sizeof(value)};
    rc = ssaps_add_property_sync(session.server, session.service, &prop, &session.property);
    if (rc)
        return rc;
    uint8_t desc_value[] = {1, 0};
    ssaps_desc_info_t desc = {.type = SSAP_DESCRIPTOR_USER_DESCRIPTION,
                              .permissions = permissions,
                              .operate_indication = SSAP_OPERATE_INDICATION_BIT_READ
                                                    | SSAP_OPERATE_INDICATION_BIT_WRITE,
                              .value = desc_value,
                              .value_len = sizeof(desc_value)};
    rc = ssaps_add_descriptor_sync(session.server, session.service, session.property, &desc);
    if (rc)
        return rc;
    ssap_exchange_info_t info = {.mtu_size = APP_MTU, .version = 1};
    rc = ssaps_set_info(session.server, &info);
    if (rc)
        return rc;
    return ssaps_start_service(session.server, session.service);
}
bool app_user_link(uint16_t *conn, bool *initiator) {
    unsigned irq = osal_irq_lock();
    bool valid = session.ready && session.active && session.connected;
    if (valid) {
        *conn = session.conn_id;
        *initiator = session.initiator;
    }
    osal_irq_restore(irq);
    return valid;
}
int app_user_send(const uint8_t *data, uint16_t length) {
    unsigned irq = osal_irq_lock();
    bool accept = session.active && session.ready && !session.tx_busy && data && length
                  && length <= VALUE_MAX && length + 6U <= session.mtu;
    if (accept) {
        memcpy(session.tx.bytes, data, length);
        session.tx.length = length;
        session.tx_busy = session.tx_queued = true;
    }
    osal_irq_restore(irq);
    return accept ? 0 : -1;
}
static errcode_t notify_value(const uint8_t *data, uint16_t length) {
    ssaps_ntf_ind_t p = {.handle = session.property,
                         .type = SSAP_PROPERTY_TYPE_VALUE,
                         .value = (uint8_t *)data,
                         .value_len = length};
    errcode_t rc = ssaps_notify_indicate(session.server, session.conn_id, &p);
    count_submit(rc, length);
    SLE_TRACE_END(SLE_A_NOTIFY, rc, session.conn_id, session.property, length, 0);
    return rc;
}
int app_user_notify_marker(const uint8_t *data, uint16_t length) {
    if (!session.active || session.initiator || !session.ready || !data || !length
        || length > VALUE_MAX || length + 6U > session.mtu)
        return -1;
    return (int)notify_value(data, length);
}
static void send_queued(void) {
    if (!session.tx_queued)
        return;
    uint16_t length = session.tx.length;
    session.tx_queued = false;
    errcode_t rc;
    if (session.initiator) {
        ssapc_write_param_t p = {.handle = session.property,
                                 .type = SSAP_PROPERTY_TYPE_VALUE,
                                 .data = session.tx.bytes,
                                 .data_len = length};
        rc = ssapc_write_req(0, session.conn_id, &p);
        count_submit(rc, length);
        SLE_TRACE_END(SLE_A_WRITE, rc, 0, session.conn_id, p.handle, p.data_len);
    } else {
        rc = notify_value(session.tx.bytes, length);
        report("+SLEUSER:NOTIFY_SUBMIT,%u,%08x\r\n", length, (unsigned)rc);
    }
    if (!session.initiator || rc)
        session.tx_busy = false;
    if (rc)
        report("+SLEUSER:TX_ERROR,%08x\r\n", (unsigned)rc);
}
int app_user_interop(unsigned count) {
    unsigned irq = osal_irq_lock();
    bool allowed = session.active && session.ready && !session.initiator && count <= 100;
    if (allowed) {
        session.interop_count = count;
        session.interop_seq = 0;
        session.interop_next_us = uapi_tcxo_get_us() + 1000000ULL;
    }
    osal_irq_restore(irq);
    return allowed ? 0 : -1;
}

static void interop_poll(void) {
    uint64_t now = uapi_tcxo_get_us();
    unsigned irq = osal_irq_lock();
    if (!session.interop_count || now < session.interop_next_us || session.tx_busy) {
        osal_irq_restore(irq);
        return;
    }
    unsigned seq = session.interop_seq++;
    --session.interop_count;
    session.interop_next_us = now + 1000000ULL;
    osal_irq_restore(irq);
    char data[] = "WS63-UART_INTEROP-ntf-00";
    data[sizeof(data) - 3] = (char)('0' + seq / 10);
    data[sizeof(data) - 2] = (char)('0' + seq % 10);
    if (app_user_send((const uint8_t *)data, sizeof(data) - 1))
        report("+SLEUSER:INTEROP_REJECTED,%u\r\n", seq);
}

static void report_received(void) {
    struct packet p;
    unsigned irq = osal_irq_lock();
    if (!session.rx_count) {
        osal_irq_restore(irq);
        return;
    }
    p = session.rx[session.rx_read];
    session.rx_read = (session.rx_read + 1) % RX_DEPTH;
    --session.rx_count;
    osal_irq_restore(irq);
    app_marker_received(session.initiator, p.bytes, p.length);
    static const char hex[] = "0123456789ABCDEF";
    /* Each record includes the total size and the byte offset. */
    for (unsigned offset = 0; offset < p.length; offset += 48) {
        char encoded[97];
        unsigned chunk = p.length - offset;
        if (chunk > 48)
            chunk = 48;
        for (unsigned j = 0; j < chunk; ++j) {
            encoded[2 * j] = hex[p.bytes[offset + j] >> 4];
            encoded[2 * j + 1] = hex[p.bytes[offset + j] & 15];
        }
        encoded[2 * chunk] = 0;
        report("+SLEUSER:RX,%u,%u,%s\r\n", p.length, offset, encoded);
    }
}
static bool wait_for(volatile bool *flag, bool stopping, unsigned timeout_ms) {
    uint64_t deadline = uapi_tcxo_get_us() + timeout_ms * 1000ULL;
    while (!*flag && uapi_tcxo_get_us() < deadline) {
        if (!stopping && (app_stop_requested() || session.error))
            return false;
        osal_msleep(5);
    }
    return *flag;
}
static void run_endpoint(void) {
    uint64_t plain_exchange_at = 0;
    bool scan_stop_sent = false, connect_sent = false, exchange_sent = false, reported = false;
    while (!app_stop_requested() && !session.error && !session.disconnected) {
        sle_uart_security_poll();
        if (session.announced && !reported) {
            reported = true;
            app_role_started();
        }
        if (session.matched && !scan_stop_sent) {
            scan_stop_sent = true;
            record_error("stop-seek", sle_stop_seek());
        }
        if (session.seek_stopped && !connect_sent) {
            connect_sent = true;
            record_error("connect", connect_peer());
        }
        if (session.initiator && session.connected && !require_security && !plain_exchange_at)
            plain_exchange_at =
                uapi_tcxo_get_us() + 500000; /* Original plain terminal settling time. */
        if (session.initiator && session.connected && security_ready() && !exchange_sent
            && (require_security || uapi_tcxo_get_us() >= plain_exchange_at)) {
            ssap_exchange_info_t info = {.mtu_size = APP_MTU, .version = 1};
            exchange_sent = true;
            record_error("exchange", ssapc_exchange_info_req(0, session.conn_id, &info));
        }
        if (session.connected && security_ready() && session.discovered && !session.ready) {
            session.ready = true;
            report("+SLEUSER:READY,%c,conn=%u,handle=%u,mtu=%u,security=%s\r\n",
                   session.initiator ? 'G' : 'T',
                   session.conn_id,
                   session.property,
                   session.mtu,
                   require_security ? "paired-encrypted" : "unpaired");
        }
        if (session.ready) {
            app_marker_poll();
            interop_poll();
            send_queued();
        }
        report_received();
        (void)app_wait_stop(5);
    }
}
void app_user_run(bool initiator) {
    memset(&session, 0, sizeof(session));
    unsigned irq = osal_irq_lock();
    memset(&traffic, 0, sizeof(traffic));
    osal_irq_restore(irq);
    session.initiator = initiator;
    session.filter_address = app_mode_peer(session.preferred);
    session.active = true;
    sle_trace_set_role(initiator ? 1 : 2);
    SLE_TRACE(SLE_T_ENTRY, initiator ? 1 : 2, 0, 0, 0, 0, 0);
    sle_user_profile_begin();
    errcode_t rc = register_discovery();
    bool enable_submitted = false;
    if (!rc && !app_stop_requested()) {
        rc = enable_sle();
        SLE_TRACE_END(SLE_A_ENABLE, rc, 0, 0, 0, 0);
        enable_submitted = !rc;
        if (!rc && !wait_for(&session.enabled, false, 2000) && !app_stop_requested())
            rc = ERRCODE_SLE_FAIL;
    }
    if (!rc && !app_stop_requested()) {
        /* Install the role's listeners after stack initialization. */
        rc = register_discovery();
        sle_addr_t local = {.type = SLE_ADDRESS_TYPE_PUBLIC};
        if (!rc)
            rc = prepare_address(&local);
        if (!rc)
            rc = register_role();
        if (!rc) {
            print_address("LOCAL", &local);
            if (initiator)
                rc = uart_start_seek(local.type);
            else {
                rc = start_server();
                if (!rc)
                    rc = uart_start_advertising(&local);
            }
        }
        if (!rc)
            run_endpoint();
    }
    if (rc)
        record_error("startup", rc);
    session.ready = session.active = false;
    app_marker_end();
    sle_user_profile_end();
    if (session.server_registered)
        record_error("unregister-server", ssaps_unregister_server(session.server));
    bool off = true;
    if (enable_submitted) {
        rc = disable_sle();
        off = !rc && wait_for(&session.disabled, true, 2000);
        if (!off)
            report("+SLEUSER:DISABLE_FAILED,%08x\r\n", (unsigned)rc);
    }
    if (traffic.dropped)
        report("+SLEUSER:RX_DROPPED,%u\r\n", traffic.dropped);
    app_role_finished(!off                   ? "disable_error"
                      : session.error        ? "user_error"
                      : session.disconnected ? "disconnected"
                                             : "stopped",
                      !off);
}
