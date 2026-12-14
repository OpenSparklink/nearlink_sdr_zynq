/* SPDX-License-Identifier: AGPL-3.0-only */
#include <stddef.h>
#include "app_mode.h"
#include "controller_profile.h"
#include "marker.h"
#include "securec.h"
#include "soc_osal.h"
#include "timing_suite.h"
#include "user_role.h"

typedef struct {
    uint32_t present;
    int32_t mode, option;
    uint8_t *peer;
    uint32_t peer_length;
} mode_args_t;

typedef struct {
    uint32_t present;
    uint8_t *bytes;
    uint32_t length;
} send_args_t;

static at_ret_t mode_select(const void *raw) {
    const mode_args_t *args = raw;
    app_role_t role = (app_role_t)args->mode;
    bool with_option = (args->present & (1U << 1)) != 0;
    bool with_peer = (args->present & (1U << 2)) != 0;
    uint32_t option =
        with_option ? (uint32_t)args->option : (role == APP_ROLE_USER_G || role == APP_ROLE_SCAN);
    if ((role == APP_ROLE_IDLE || role == APP_ROLE_USER_T || role == APP_ROLE_NATIVE)
        && with_option) {
        return AT_RET_CMD_PARA_ERROR;
    }
    if ((role == APP_ROLE_SCAN && option > 1) || (role == APP_ROLE_BROADCAST && option > 3)
        || (role == APP_ROLE_USER_G && option != 1 && option != 2 && option != 4 && option != 11
            && option != 12 && option != 14 && option != 21 && option != 22 && option != 24)
        || (with_peer && (role != APP_ROLE_USER_G || args->peer_length != 6))) {
        return AT_RET_CMD_PARA_ERROR;
    }
    return app_mode_select(role, option, with_peer ? args->peer : NULL);
}

static at_ret_t set_address(const void *raw) {
    const send_args_t *args = raw;
    if (app_state() != APP_IDLE)
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    if (args->length != 6 || !app_user_select_address(args->bytes))
        return AT_RET_CMD_PARA_ERROR;
    return AT_RET_OK;
}

static at_ret_t clear_address(void) {
    if (app_state() != APP_IDLE)
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    app_user_select_address(NULL);
    return AT_RET_OK;
}

static at_ret_t user_send(const void *raw) {
    const send_args_t *args = raw;
    if (!app_user_running()) {
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    }
    if (args->length == 0 || app_user_send(args->bytes, (uint16_t)args->length) != 0) {
        return AT_RET_CMD_PARA_ERROR;
    }
    return AT_RET_OK;
}

typedef struct {
    uint32_t present;
    int32_t value;
} integer_args_t;

static at_ret_t interop(const void *raw) {
    const integer_args_t *args = raw;
    return app_user_running() && app_user_interop((unsigned)args->value) == 0
               ? AT_RET_OK
               : AT_RET_CMD_IN_PROGRESS_BLOCK;
}

static at_ret_t set_security(const void *raw) {
    if (app_state() != APP_IDLE)
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    app_user_set_security(((const integer_args_t *)raw)->value != 0);
    return AT_RET_OK;
}
static at_ret_t get_security(void) {
    uapi_at_report(app_user_secure() ? "+SLESECURITY:1,paired-encrypted\r\n"
                                     : "+SLESECURITY:0,unpaired\r\n");
    return AT_RET_OK;
}

static at_ret_t set_interval(const void *raw) {
    if (app_state() != APP_IDLE)
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    app_user_set_connection_interval(((const integer_args_t *)raw)->value);
    return AT_RET_OK;
}

static at_ret_t set_min_start(const void *raw) {
    if (app_state() != APP_IDLE)
        return AT_RET_CMD_IN_PROGRESS_BLOCK;
    sle_user_set_min_start_slots(((const integer_args_t *)raw)->value);
    return AT_RET_OK;
}

static at_ret_t get_interval(void) {
    char line[32];
    if (snprintf_s(line,
                   sizeof(line),
                   sizeof(line) - 1,
                   "+SLEINTERVAL:%u\r\n",
                   (unsigned)app_user_connection_interval())
        > 0) {
        uapi_at_report(line);
    }
    return AT_RET_OK;
}

static at_ret_t set_link_phy(const void *raw) {
    return app_user_change_phy(((const integer_args_t *)raw)->value) == 0 ? AT_RET_OK
                                                                          : AT_RET_CMD_PARA_ERROR;
}

static at_ret_t set_link_mcs(const void *raw) {
    return app_user_change_mcs(((const integer_args_t *)raw)->value) == 0 ? AT_RET_OK
                                                                          : AT_RET_CMD_PARA_ERROR;
}

static at_ret_t get_link_mcs(void) {
    return app_user_read_mcs() == 0 ? AT_RET_OK : AT_RET_CMD_PARA_ERROR;
}

static at_ret_t get_stats(void) {
    app_user_stats();
    return AT_RET_OK;
}

static at_ret_t app_version(void) {
    uapi_at_report("+SLE VERSION app=nearlink api=1 sdk=1.10.108\r\n");
    return AT_RET_OK;
}

static at_ret_t app_help(void) {
    uapi_at_report(
        "+SLE HELP AT+SLEVERSION; AT+SLEMODE=mode[,option[,peer]]; AT+SLESTART; AT+SLESTATUS; AT+SLESTOP; AT+SLEADDR=12hex (T/G local unicast); AT+SLEADDR (restore on next T/G start); AT+SLESECURITY=0/1; AT+SLESECURITY?; AT+SLESTATS?; AT+SLESEND=hex; AT+SLEPHY=option; AT+SLEMCS=6/8; AT+SLEMCS?; AT+SLEINTEROP=0..100; AT+SLEMARKER=0..200; AT+SLEMARKER?\r\n"
        "+SLE G INTERVAL AT+SLEINTERVAL=80..800 (125 us slots, idle); AT+SLEINTERVAL?; AT+SLESTARTMIN=0..1897 (125 us slots, 0=automatic)\r\n"
        "+SLE MODES 0=idle 1=broadcast(variant=0..3) 2=scan(filter=0/1) 3=T 4=G(rate=1/2/4|ft2:11..24,peer=12hex) 5=native; AT+TMRHELP\r\n");
    return AT_RET_OK;
}

static const at_para_parse_syntax_t mode_syntax[] = {
    {.type = AT_SYNTAX_TYPE_INT,
     .attribute = AT_SYNTAX_ATTR_AT_MIN_VALUE | AT_SYNTAX_ATTR_AT_MAX_VALUE,
     .offset = offsetof(mode_args_t, mode),
     .entry.int_range = {0, APP_ROLE_NATIVE}},
    {.type = AT_SYNTAX_TYPE_INT,
     .attribute =
         AT_SYNTAX_ATTR_OPTIONAL | AT_SYNTAX_ATTR_AT_MIN_VALUE | AT_SYNTAX_ATTR_AT_MAX_VALUE,
     .offset = offsetof(mode_args_t, option),
     .entry.int_range = {0, 24}},
    {.type = AT_SYNTAX_TYPE_OCTET_STRING,
     .last = true,
     .attribute = AT_SYNTAX_ATTR_OPTIONAL | AT_SYNTAX_ATTR_MAX_LENGTH,
     .offset = offsetof(mode_args_t, peer),
     .entry.octet_string = {.length_field_offset = offsetof(mode_args_t, peer_length),
                            .max_length = 6}},
};

static const at_para_parse_syntax_t send_syntax[] = {
    {.type = AT_SYNTAX_TYPE_OCTET_STRING,
     .last = true,
     .attribute = AT_SYNTAX_ATTR_MAX_LENGTH,
     .offset = offsetof(send_args_t, bytes),
     .entry.octet_string = {.length_field_offset = offsetof(send_args_t, length),
                            .max_length = 512}},
};

static const at_para_parse_syntax_t address_syntax[] = {
    {.type = AT_SYNTAX_TYPE_OCTET_STRING,
     .last = true,
     .attribute = AT_SYNTAX_ATTR_MAX_LENGTH,
     .offset = offsetof(send_args_t, bytes),
     .entry.octet_string = {.length_field_offset = offsetof(send_args_t, length), .max_length = 6}},
};

static const at_para_parse_syntax_t interop_syntax[] = {
    {.type = AT_SYNTAX_TYPE_INT,
     .last = true,
     .attribute = AT_SYNTAX_ATTR_AT_MIN_VALUE | AT_SYNTAX_ATTR_AT_MAX_VALUE,
     .entry.int_range = {0, 100},
     .offset = offsetof(integer_args_t, value)}};

static const at_para_parse_syntax_t security_syntax[] = {
    {.type = AT_SYNTAX_TYPE_INT,
     .last = true,
     .attribute = AT_SYNTAX_ATTR_AT_MIN_VALUE | AT_SYNTAX_ATTR_AT_MAX_VALUE,
     .entry.int_range = {0, 1},
     .offset = offsetof(integer_args_t, value)}};

static const at_para_parse_syntax_t interval_syntax[] = {
    {.type = AT_SYNTAX_TYPE_INT,
     .last = true,
     .attribute = AT_SYNTAX_ATTR_AT_MIN_VALUE | AT_SYNTAX_ATTR_AT_MAX_VALUE,
     .entry.int_range = {80, 800},
     .offset = offsetof(integer_args_t, value)}};

static const at_para_parse_syntax_t start_syntax[] = {
    {.type = AT_SYNTAX_TYPE_INT,
     .last = true,
     .attribute = AT_SYNTAX_ATTR_AT_MIN_VALUE | AT_SYNTAX_ATTR_AT_MAX_VALUE,
     .entry.int_range = {0, 1897},
     .offset = offsetof(integer_args_t, value)}};

void at_custom_cmd_register(void);
void at_custom_cmd_register(void) {
    static const at_cmd_entry_t commands[] = {
        {.name = "SLEVERSION", .cmd_id = 0x7019, .cmd = app_version},
        {.name = "SLEADDR",
         .cmd_id = 0x701a,
         .cmd = clear_address,
         .set = set_address,
         .syntax = address_syntax},
        {.name = "SLEHELP", .cmd_id = 0x7010, .cmd = app_help},
        {.name = "SLEMODE", .cmd_id = 0x7011, .set = mode_select, .syntax = mode_syntax},
        {.name = "SLESTART", .cmd_id = 0x7012, .cmd = app_mode_start},
        {.name = "SLESTATUS", .cmd_id = 0x7013, .cmd = app_mode_status},
        {.name = "SLESTOP", .cmd_id = 0x7014, .cmd = app_mode_stop},
        {.name = "SLESEND", .cmd_id = 0x7015, .set = user_send, .syntax = send_syntax},
        {.name = "SLEINTEROP", .cmd_id = 0x7016, .set = interop, .syntax = interop_syntax},
        {.name = "SLESECURITY",
         .cmd_id = 0x7017,
         .set = set_security,
         .read = get_security,
         .syntax = security_syntax},
        {.name = "SLEINTERVAL",
         .cmd_id = 0x701b,
         .set = set_interval,
         .read = get_interval,
         .syntax = interval_syntax},
        {.name = "SLESTARTMIN", .cmd_id = 0x701c, .set = set_min_start, .syntax = start_syntax},
        {.name = "SLEMCS",
         .cmd_id = 0x701e,
         .set = set_link_mcs,
         .read = get_link_mcs,
         .syntax = interop_syntax},
        {.name = "SLEPHY", .cmd_id = 0x701d, .set = set_link_phy, .syntax = interop_syntax},
        {.name = "SLESTATS", .cmd_id = 0x7018, .read = get_stats}};
    errcode_t timing = timing_register_commands();
    errcode_t modes = uapi_at_cmd_table_register(commands,
                                                 sizeof(commands) / sizeof(*commands),
                                                 sizeof(mode_args_t));
    errcode_t marker = app_marker_register();
    if (timing != ERRCODE_SUCC || modes != ERRCODE_SUCC || marker != ERRCODE_SUCC) {
        osal_printk("[nearlink] AT registration failed timing=%x modes=%x marker=%x\r\n",
                    timing,
                    modes,
                    marker);
    }
}
