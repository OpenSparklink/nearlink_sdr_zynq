/* SPDX-License-Identifier: AGPL-3.0-only */
/* Compile the layered C interfaces together on host and ARM. */
#include "sle_crypto.h"
#include "sle_mbedtls_config.h"
#include "sle_sample.h"
#include "sle_result.h"
#include "sle_app_core.h"

#include "sle_phy.h"
#include "sle_gfsk.h"
#include "sle_wave.h"
#include "sle_demod.h"

#include "sle_access.h"
#include "sle_clock.h"
#include "sle_link.h"
#include "sle_sdu.h"
#include "sle_ll_conn.h"
#include "sle_ll_init.h"
#include "sle_ll_proc.h"

#include "sle_iio.h"
#include "sle_radio_core.h"
#include "sle_radio_port.h"

#include "sle_cmtc.h"
#include "sle_ssap.h"

#include <stdio.h>

int main(void) {
    puts("test_headers: layered headers compile together");
    return 0;
}
