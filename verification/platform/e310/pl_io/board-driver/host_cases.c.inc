/* SPDX-License-Identifier: AGPL-3.0-only */
#include <assert.h>
#include <stdio.h>
#include "sle_io_backend.h"

/* The only shared input is a binary record: 8/4/10 little-endian words,
 * then one UAPI command header and the resulting UAPI receipt. */
static void check_driver_output(const char *path) {
    FILE *in = fopen(path, "rb");
    assert(in);
    const uint32_t expected[] = {
        0x32434c53, 0xb,  0x00ff0011, 0x66a275, 0x551234,   0x00100028, 0x07ff0000, 0x10007,
        0x32464c53, 0x33, 0x00fb0005, 0x1f603,  0x32454c53, 0x91513,    0x0021004d, 11,
        123,        300,  0xfffffff4, 100,      600,        0xf0002,
    };
    uint32_t words[8 + 4 + 10];
    _Static_assert(sizeof(words) == sizeof(expected), "descriptor size");
    assert(fread(words, sizeof(words), 1, in) == 1);
    for (size_t i = 0; i < sizeof(words) / sizeof(*words); i++)
        assert(le32toh(words[i]) == expected[i]);
    struct slio_header command;
    struct slio_result receipt;
    assert(fread(&command, sizeof(command), 1, in) == 1);
    assert(fread(&receipt, sizeof(receipt), 1, in) == 1);
    assert(fgetc(in) == EOF && !ferror(in));
    assert(!fclose(in));
    struct slio_ref installed = {.id = htole64(3),
                                 .kind = htole16(SLIO_CONTEXT),
                                 .generation = htole32(1)};
    assert(command.kind == installed.kind && command.object_id == installed.id);
    assert(le64toh(receipt.result_id) == 2);
    assert(sle_io_retained_ordinary_valid(&receipt, &command, &installed, sizeof(receipt)));
    for (unsigned i = 0; i < sizeof(receipt); i++) {
        if (i >= 64 && i < 72)
            continue; /* Runtime accepts any nonzero result identity. */
        ((unsigned char *)&receipt)[i] ^= 0x80;
        assert(!sle_io_retained_ordinary_valid(&receipt, &command, &installed, sizeof(receipt)));
        ((unsigned char *)&receipt)[i] ^= 0x80;
    }
}

int main(int argc, char **argv) {
    assert(argc == 2);
    check_driver_output(argv[1]);
    struct slio_ref frame = {.id = htole64(42),
                             .generation = htole32(1),
                             .kind = htole16(SLIO_FRAME)};
    struct sle_io_backend runtime = {.retained = 1,
                                     .session = 1,
                                     .epoch = 7,
                                     .profile_gen = 1,
                                     .event_id = 19,
                                     .event_command = 9,
                                     .context = 3};
    struct slio_event_submit reject = {.ack = SLIO_ACK_BUSY};
    reject.reject.reason = htole32(SLIO_REASON_NO_CREDIT);
    assert(sle_io_event_reject(&runtime, &reject) == -ENOBUFS);
    assert(runtime.no_credit == 1);
    reject.reject.command_id = htole64(9);
    assert(sle_io_event_reject(&runtime, &reject) == -EPROTO);
    reject.reject.session_id = htole64(1);
    reject.reject.parsed_mask = htole32(3);
    assert(sle_io_event_reject(&runtime, &reject) == -ENOBUFS);
    assert(runtime.no_credit == 2);
    runtime.retained = 0;
    reject.reject.command_id = reject.reject.session_id = 0;
    reject.reject.parsed_mask = 0;
    assert(sle_io_event_reject(&runtime, &reject) == -EPROTO);
    runtime.retained = 1;
    struct slio_control built =
        sle_io_retained_control(&runtime,
                                SLIO_FETCH_RESULT,
                                (struct slio_ref){.kind = htole16(SLIO_RESULT)});
    assert(!built.h.command_id && !built.h.object_id && !built.h.object_gen);
    assert(!runtime.command);
    struct slio_ref result_ref = {.id = htole64(73), .kind = htole16(SLIO_RESULT)};
    built = sle_io_retained_control(&runtime, SLIO_ACK_RESULT, result_ref);
    assert(built.h.object_id == result_ref.id && !built.h.object_gen);
    assert(le64toh(built.h.command_id) == 1);
    struct slio_result observation = {0};
    observation.h = sle_io_header(&runtime, SLIO_RESULT, sizeof(observation), 19);
    observation.h.command_id = htole64(9);
    observation.result_id = htole64(73);
    observation.result_kind = htole16(SLIO_RESULT_RX);
    observation.context_ref = (struct slio_ref){.id = htole64(3),
                                                .generation = htole32(1),
                                                .kind = htole16(SLIO_CONTEXT)};
    observation.rx_frame_ref = frame;
    observation.valid_flags = htole32(SLIO_VALID_BODY_ANCHOR);
    observation.body_anchor = htole64(12345);
    assert(sle_io_retained_result_valid(&runtime, &observation, sizeof(observation)));
    observation.h.epoch++;
    assert(!sle_io_retained_result_valid(&runtime, &observation, sizeof(observation)));
    observation.h.epoch = htole64(7);
    struct slio_frame received = {.h = observation.h,
                                  .context_ref = observation.context_ref,
                                  .data_offset = htole32(160),
                                  .direction = htole16(SLIO_RX),
                                  .representation = htole32(SLIO_RX_UNENCRYPTED),
                                  .observation_id = htole32(SLIO_OBSERVATION_RX_FRAME),
                                  .time_valid = htole32(SLIO_FRAME_FIRST_VALID),
                                  .rx_first_sample = observation.body_anchor};
    received.h.kind = htole16(SLIO_FRAME);
    received.h.bytes = htole32(160);
    received.h.object_id = frame.id;
    received.h.object_gen = frame.generation;
    assert(sle_io_retained_frame_valid(&observation, &received, 160));
    received.h.object_id++;
    assert(!sle_io_retained_frame_valid(&observation, &received, 160));
    received.h.object_id = frame.id;
    received.rx_first_sample++;
    assert(!sle_io_retained_frame_valid(&observation, &received, 160));

    struct slio_result fault = {.h = {.session_id = htole64(1),
                                      .epoch = htole64(7),
                                      .profile_gen = htole32(1),
                                      .domain_id = htole32(SLIO_DOMAIN_PREPACK)},
                                .result_id = htole64(1),
                                .result_kind = htole16(SLIO_RESULT_FAULT),
                                .status = htole16(SLIO_UNKNOWN)};
    fault.h.kind = htole16(SLIO_RESULT);
    fault.h.schema = htole16(SLIO_SCHEMA);
    fault.h.bytes = htole32(sizeof(fault));
    for (unsigned reason = SLIO_REASON_CLOCK_FAULT; reason <= SLIO_REASON_UNKNOWN_OWNERSHIP;
         reason++) {
        fault.reason = htole32(reason);
        assert(sle_io_retained_result_valid(&runtime, &fault, sizeof(fault)));
        fault.h.command_id = htole64(9);
        assert(!sle_io_retained_result_valid(&runtime, &fault, sizeof(fault)));
        fault.h.command_id = 0;
    }
    struct slio_event_wait w = {0};
    for (unsigned status = 0; status <= 6; status++)
        for (unsigned reason = 0; reason <= 28; reason++) {
            w.status = status;
            w.reason = reason;
            enum sle_io_event_class cls = sle_io_event_classify(&w);
            assert((cls == SLE_IO_EVENT_OK) == (status == SLIO_OK && reason == 0));
            assert((cls == SLE_IO_EVENT_NO_REPLY)
                   == (status == SLIO_FAILED && reason == SLIO_REASON_NO_RX));
            assert((cls == SLE_IO_EVENT_PREPARE_LATE)
                   == (status == SLIO_FAILED && reason == SLIO_REASON_PREPARE_LATE));
            assert((cls == SLE_IO_EVENT_MISMATCH)
                   == (status == SLIO_FAILED && reason == SLIO_REASON_CONTEXT_MISMATCH));
            assert((cls == SLE_IO_EVENT_UNKNOWN) == (status == SLIO_UNKNOWN));
        }
    puts("PASS runtime receipt, frame identity, fault and event classification");
    return 0;
}
