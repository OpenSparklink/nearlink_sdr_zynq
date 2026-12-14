// SPDX-License-Identifier: AGPL-3.0-only
// PipeWire 1.4+ playback for verified 44.1 kHz stereo S16_LE notifications.
// Each stdin record holds 120 sample pairs. The resampler clocks both channels.
#include <pipewire/pipewire.h>
#include <spa/param/audio/format-utils.h>
#include <inttypes.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "sle_pcm_buffer.h"
#define PACKET 120u
#define MASK 131071u

typedef struct {
    int16_t v[2];
} Frame;

static struct pw_stream *stream;
static Frame ring[MASK + 1];
// Only the writer advances produced. Only the audio thread advances consumed.
static atomic_uint produced, consumed, under, peak, calls, quantum, target;
static atomic_int latency_us, correction_ppm, rate_error;

static void play(void *data) {
    struct sle_pcm_buffer *c = data;
    struct pw_buffer *b = pw_stream_dequeue_buffer(stream);
    if (!b)
        return;
    struct spa_data *p = &b->buffer->datas[0];
    unsigned n = SPA_MIN(b->requested ? b->requested : 128u, p->maxsize / sizeof(Frame));
    unsigned pos = atomic_load(&consumed), q = atomic_load(&produced) - pos;
    if (n > atomic_load(&quantum))
        atomic_store(&quantum, n);
    if (q > atomic_load(&peak))
        atomic_store(&peak, q);
    Frame *out = p->data;
    bool playing = c->running;
    if (n && sle_pcm_regulate(c, q, n)) {
        unsigned first = SPA_MIN(n, MASK + 1 - (pos & MASK));
        memcpy(out, ring + (pos & MASK), first * sizeof(Frame));
        memcpy(out + first, ring, (n - first) * sizeof(Frame));
        atomic_store(&consumed, pos + n);
    } else {
        if (playing && !c->running)
            atomic_fetch_add(&under, 1);
        memset(out, 0, n * sizeof(Frame));
    }
    atomic_store(&target, c->goal);
    atomic_store(&correction_ppm, (int)c->ppm);
    // A lower playback resampler ratio consumes more input per output frame.
    int rc = pw_stream_set_rate(stream, 1.0 - c->ppm / 1e6);
    if (rc < 0)
        atomic_store(&rate_error, rc);
    struct pw_time t = {0};
    if (!pw_stream_get_time_n(stream, &t, sizeof(t)) && t.rate.denom)
        atomic_store(&latency_us,
                     t.delay * 1000000LL * t.rate.num / t.rate.denom
                         + (t.queued + t.buffered) * 1000000LL / PCM_RATE);
    p->chunk->offset = 0;
    p->chunk->size = sizeof(Frame) * n;
    p->chunk->stride = sizeof(Frame);
    b->size = n;
    pw_stream_queue_buffer(stream, b);
    atomic_fetch_add(&calls, 1);
}

static const struct pw_stream_events events = {PW_VERSION_STREAM_EVENTS, .process = play};

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: %s initial-ms pipewire-target\n", argv[0]);
        return 1;
    }
    char *end;
    long ms = strtol(argv[1], &end, 10);
    if (*end || ms < 40 || ms > 180 || !*argv[2])
        return 2;
    struct sle_pcm_buffer c = {.goal = PCM_FRAMES(ms)};
    pw_init(NULL, NULL);
    struct pw_thread_loop *loop = pw_thread_loop_new("sle-pcm", NULL);
    if (!loop)
        return 3;
    stream = pw_stream_new_simple(pw_thread_loop_get_loop(loop),
                                  "SLE Return",
                                  pw_properties_new(PW_KEY_MEDIA_TYPE,
                                                    "Audio",
                                                    PW_KEY_MEDIA_CATEGORY,
                                                    "Playback",
                                                    PW_KEY_MEDIA_ROLE,
                                                    "Music",
                                                    PW_KEY_TARGET_OBJECT,
                                                    argv[2],
                                                    PW_KEY_NODE_DONT_RECONNECT,
                                                    "true",
                                                    "node.dont-move",
                                                    "true",
                                                    "node.dont-fallback",
                                                    "true",
                                                    PW_KEY_NODE_LATENCY,
                                                    "176/44100",
                                                    NULL),
                                  &events,
                                  &c);
    if (!stream)
        return 3;
    uint8_t buf[1024];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(buf, sizeof(buf));
    const struct spa_pod *format = spa_format_audio_raw_build(
        &builder,
        SPA_PARAM_EnumFormat,
        &(struct spa_audio_info_raw){.format = SPA_AUDIO_FORMAT_S16_LE,
                                     .rate = PCM_RATE,
                                     .channels = 2,
                                     .position = {SPA_AUDIO_CHANNEL_FL, SPA_AUDIO_CHANNEL_FR}});
    if (pw_stream_connect(stream,
                          PW_DIRECTION_OUTPUT,
                          PW_ID_ANY,
                          PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS
                              | PW_STREAM_FLAG_RT_PROCESS,
                          &format,
                          1)
            < 0
        || pw_thread_loop_start(loop) < 0)
        return 3;
    for (int k = 0; k < 300 && atomic_load(&calls) < 60; k++)
        usleep(10000);
    if (atomic_load(&calls) < 60)
        return 5;
    if (atomic_load(&rate_error)) {
        fprintf(stderr, "PipeWire rate control: %s\n", strerror(-atomic_load(&rate_error)));
        return 6;
    }
    printf("PLAYER_READY %u\n", atomic_load(&quantum));
    fflush(stdout);
    uint64_t count = 0;
    Frame packet[PACKET];
    for (;;) {
        size_t got = fread(packet, 1, sizeof(packet), stdin);
        if (got != sizeof(packet)) {
            if (got || ferror(stdin))
                return 7;
            break;
        }
        unsigned pos = (unsigned)count;
        if (pos - atomic_load(&consumed) + PACKET > MASK)
            return 4;
        for (unsigned i = 0; i < PACKET; i++)
            ring[(pos + i) & MASK] = packet[i];
        count += PACKET;
        atomic_store(&produced, (unsigned)count);
        if (count % (PCM_RATE * 2) == 0) {
            if (atomic_load(&rate_error))
                return 6;
            // Total frames, queued, peak, underruns, target frames, speed ppm, device us.
            printf("PLAY %" PRIu64 " %u %u %u %u %d %d\n",
                   count,
                   (unsigned)count - atomic_load(&consumed),
                   atomic_load(&peak),
                   atomic_load(&under),
                   atomic_load(&target),
                   atomic_load(&correction_ppm),
                   atomic_load(&latency_us));
            fflush(stdout);
        }
    }
    usleep(265000);
    pw_thread_loop_stop(loop);
    pw_stream_destroy(stream);
    pw_thread_loop_destroy(loop);
    pw_deinit();
    return 0;
}
