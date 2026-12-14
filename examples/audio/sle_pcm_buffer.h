// SPDX-License-Identifier: AGPL-3.0-only
#ifndef SLE_PCM_BUFFER_H
#define SLE_PCM_BUFFER_H

#include <stdbool.h>
#include <spa/utils/defs.h>

#define PCM_RATE 44100u
#define PCM_FRAMES(ms) ((ms) * PCM_RATE / 1000u)
#define PCM_MIN_DEPTH PCM_FRAMES(40)
#define PCM_MAX_DEPTH PCM_FRAMES(180)

struct sle_pcm_buffer {
    unsigned goal, hold, stable;
    double high, average, ppm;
    bool running;
};

// Track how much audio an arrival drought used, including back-to-back
// delays. Decaying the high water mark ignores intentional slow draining.
static inline bool sle_pcm_regulate(struct sle_pcm_buffer *c, unsigned queued, unsigned n) {
    if (!c->running) {
        if (queued < c->goal || queued < 2 * n)
            return false;
        c->running = true;
        c->high = c->average = queued;
        c->stable = 0;
    }
    c->high = SPA_MAX((double)queued, c->high - n * 0.02);
    unsigned drawdown = (unsigned)(c->high - queued);
    unsigned reserve = SPA_MAX(PCM_FRAMES(12), 3 * n);
    if (queued < n) {
        c->running = false;
        c->goal = SPA_MIN(PCM_MAX_DEPTH, c->goal + PCM_FRAMES(24));
        c->hold = 10 * PCM_RATE;
        c->ppm = 0;
        return false;
    }
    if (drawdown + reserve > c->goal || (!c->hold && queued < reserve)) {
        unsigned needed = drawdown + reserve + PCM_FRAMES(6);
        if (queued < reserve)
            needed = SPA_MAX(needed, c->goal + PCM_FRAMES(12));
        c->goal = SPA_MIN(PCM_MAX_DEPTH, needed);
        c->hold = 8 * PCM_RATE;
        c->stable = 0;
    } else if (c->hold) {
        c->hold -= SPA_MIN(n, c->hold);
    } else if ((c->stable += n) >= PCM_RATE) {
        c->goal = SPA_MAX(PCM_MIN_DEPTH, c->goal - PCM_FRAMES(3));
        c->stable = 0;
    }
    // Slew PipeWire's stereo resampler, not individual PCM words. Smooth
    // occupancy over ~250 ms and leave a 1 ms dead band for packet batching.
    c->average += ((double)queued - c->average) * n / (PCM_RATE / 4.0 + n);
    double error = c->average - c->goal;
    double desired = (error > PCM_FRAMES(1) || error < -(double)PCM_FRAMES(1))
                         ? SPA_CLAMP(error * 1e6 / (2 * PCM_RATE), -4000., 4000.)
                         : 0.;
    double slew = n * 0.2;
    c->ppm += SPA_CLAMP(desired - c->ppm, -slew, slew);
    return true;
}

#endif
