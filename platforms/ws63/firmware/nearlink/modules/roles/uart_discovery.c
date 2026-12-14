/* SPDX-License-Identifier: AGPL-3.0-only */
#include "uart_discovery.h"
#include <string.h>

static const char service_name[] = "sle_uart_server";

bool uart_discovery_matches(const sle_seek_result_info_t *result) {
    for (unsigned i = 0; i + sizeof(service_name) - 1 <= result->data_length; ++i) {
        if (!memcmp(result->data + i, service_name, sizeof(service_name) - 1))
            return true;
    }
    return false;
}

errcode_t uart_start_seek(uint8_t local_type) {
    sle_seek_param_t seek = {.own_addr_type = local_type,
                             .seek_phys = 1,
                             .seek_type = {1},
                             .seek_interval = {100},
                             .seek_window = {100}};
    errcode_t rc = sle_set_seek_param(&seek);
    return rc ? rc : sle_start_seek();
}

errcode_t uart_start_advertising(const sle_addr_t *local) {
    /* Same primary advertising data and scan response as the verified UART server. */
    uint8_t ad[] = {2, 1, SLE_ANNOUNCE_LEVEL_NORMAL, 2, 2, 0};
    uint8_t scan[5 + sizeof(service_name) - 1] = {2, 12, 10, sizeof(service_name), 11};
    memcpy(scan + 5, service_name, sizeof(service_name) - 1);
    sle_announce_param_t p = {.announce_handle = UART_ANNOUNCE_HANDLE,
                              .announce_mode = SLE_ANNOUNCE_MODE_CONNECTABLE_SCANABLE,
                              .announce_gt_role = SLE_ANNOUNCE_ROLE_T_CAN_NEGO,
                              .announce_level = SLE_ANNOUNCE_LEVEL_NORMAL,
                              .announce_channel_map = 7,
                              .announce_interval_min = 200,
                              .announce_interval_max = 200,
                              .conn_interval_min = 100,
                              .conn_interval_max = 100,
                              .conn_max_latency = 499,
                              .conn_supervision_timeout = 500,
                              .announce_tx_power = 18,
                              .own_addr = *local};
    errcode_t rc = sle_set_announce_param(UART_ANNOUNCE_HANDLE, &p);
    if (rc)
        return rc;
    sle_announce_data_t data = {.announce_data = ad,
                                .announce_data_len = sizeof(ad),
                                .seek_rsp_data = scan,
                                .seek_rsp_data_len = sizeof(scan)};
    rc = sle_set_announce_data(UART_ANNOUNCE_HANDLE, &data);
    return rc ? rc : sle_start_announce(UART_ANNOUNCE_HANDLE);
}
