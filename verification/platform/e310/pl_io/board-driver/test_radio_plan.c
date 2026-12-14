/* SPDX-License-Identifier: GPL-2.0-only */
/* Actual pure kernel request validation functions, no SPI/OS or device stand-in. */
#include <assert.h>
#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include "sle_io_uapi.h"
#include "pl_io_radio_plan.h"

int main(void) {
    unsigned checks = 0;
    struct slio_radio request = {.size = sizeof(request)};
    assert(sizeof(request) == 160 && offsetof(struct slio_radio, first_sample) == 112);
    assert(_IOC_SIZE(SLE_IO_RADIO) == sizeof(request) && _IOC_NR(SLE_IO_RADIO) == 0x4a);
    assert(!pl_io_radio_request_valid(&request));
    request.size--;
    assert(pl_io_radio_request_valid(&request) == -EINVAL);
    request.size = sizeof(request);
    request.operation = SLIO_RADIO_ACK + 1;
    assert(pl_io_radio_request_valid(&request) == -EINVAL);
    request.operation = SLIO_RADIO_QUERY;
    for (unsigned i = 8; i < sizeof(request); i++) {
        ((unsigned char *)&request)[i] = 1;
        assert(pl_io_radio_request_valid(&request) == -EINVAL);
        ((unsigned char *)&request)[i] = 0;
        checks++;
    }
    request = (struct slio_radio){.size = sizeof(request),
                                  .operation = SLIO_RADIO_SUBMIT,
                                  .session_id = 3,
                                  .epoch = 9,
                                  .command_id = 11,
                                  .profile_gen = 2,
                                  .rx_slot = 0,
                                  .tx_slot = 7,
                                  .hop_start_sample = 100,
                                  .deadline_sample = 200,
                                  .timeout_ms = 100};
    assert(!pl_io_radio_request_valid(&request));
    for (unsigned i = offsetof(struct slio_radio, state); i < sizeof(request); i++) {
        ((unsigned char *)&request)[i] = 1;
        assert(pl_io_radio_request_valid(&request) == -EINVAL);
        ((unsigned char *)&request)[i] = 0;
        checks++;
    }
    request.rx_slot = 8;
    assert(pl_io_radio_request_valid(&request) == -EINVAL);
    request.rx_slot = 0;
    request.tx_slot = 8;
    assert(pl_io_radio_request_valid(&request) == -EINVAL);
    request.tx_slot = 7;
    request.timeout_ms = 1000;
    assert(!pl_io_radio_request_valid(&request));
    request.timeout_ms = 0;
    assert(pl_io_radio_request_valid(&request) == -EINVAL);
    request.timeout_ms = 1001;
    assert(pl_io_radio_request_valid(&request) == -EINVAL);
    request.timeout_ms = 100;
    request.deadline_sample = 100;
    assert(pl_io_radio_request_valid(&request) == -EINVAL);
    request.deadline_sample = 200;
    request.command_id = 0;
    assert(pl_io_radio_request_valid(&request) == -EINVAL);
    for (unsigned op = SLIO_RADIO_CANCEL; op <= SLIO_RADIO_ACK; op++) {
        request = (struct slio_radio){.size = sizeof(request),
                                      .operation = op,
                                      .session_id = 3,
                                      .epoch = 9,
                                      .command_id = 11,
                                      .profile_gen = 2};
        assert(!pl_io_radio_request_valid(&request));
        request.hop_start_sample = 1;
        assert(pl_io_radio_request_valid(&request) == -EINVAL);
        checks += 2;
    }
    printf("PASS radio pure request field checks=%u ABI=%zu ioctl=%#lx\n",
           checks,
           sizeof(request),
           (unsigned long)SLE_IO_RADIO);
    return 0;
}
