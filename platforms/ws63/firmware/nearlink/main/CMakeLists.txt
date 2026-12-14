# SPDX-License-Identifier: AGPL-3.0-only
set(COMPONENT_NAME "main")
set(modules "${CMAKE_CURRENT_LIST_DIR}/../modules")

set(SOURCES
    ${CMAKE_CURRENT_LIST_DIR}/app_mode.c
    ${CMAKE_CURRENT_LIST_DIR}/app_commands.c
    ${modules}/roles/user_role.c
    ${modules}/roles/uart_discovery.c
    ${modules}/native/native.c
    ${modules}/roles/controller_profile.c
    ${modules}/discovery/discovery.c
    ${modules}/discovery/scan_records.c
    ${modules}/diagnostics/sle_debug_trace.c
    ${modules}/marker/marker.c)
set(PRIVATE_HEADER
    ${CMAKE_CURRENT_LIST_DIR} ${modules}/roles ${modules}/discovery
    ${modules}/native ${modules}/diagnostics ${modules}/marker ${modules}/timing)
target_link_options(${TARGET_NAME} PRIVATE
    -Wl,--wrap=evt_task_gle_acb_start -Wl,--wrap=em_wr
    -Wl,--wrap=fsm_send_msg -Wl,--wrap=at_cmd_find_entry -Wl,--wrap=sle_factory_register_callbacks)

include("${modules}/timing/sources.cmake")

set(WHOLE_LINK true)
set(APP_TARGETS "ws63-liteos-app")
set(BUILD_AS_OBJ false)
set(MAIN_COMPONENT true)
build_component()
