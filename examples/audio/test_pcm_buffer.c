// SPDX-License-Identifier: AGPL-3.0-only
#include <assert.h>
#include "sle_pcm_buffer.h"

int main(void) {
    struct sle_pcm_buffer c = {.goal = PCM_FRAMES(64)};
    const unsigned period = PCM_FRAMES(4);
    assert(!sle_pcm_regulate(&c, c.goal - 1, period));
    assert(sle_pcm_regulate(&c, c.goal, period));
    for (unsigned i = 0; i < 3000; i++) {
        assert(sle_pcm_regulate(&c, c.goal, period));
        assert(c.ppm >= -4000 && c.ppm <= 4000);
    }
    assert(c.goal == PCM_MIN_DEPTH);

    // A dip should increase the reserve before the ring runs dry.
    assert(sle_pcm_regulate(&c, PCM_FRAMES(7), period));
    unsigned raised = c.goal;
    assert(raised > PCM_MIN_DEPTH && c.hold);
    for (unsigned i = 0; i < 1500; i++) {
        assert(sle_pcm_regulate(&c, raised, period));
        assert(c.goal == raised);
    }
    for (unsigned i = 0; i < 4000; i++)
        assert(sle_pcm_regulate(&c, c.goal, period));
    assert(c.goal == PCM_MIN_DEPTH);

    // No partial read on starvation. Refill the new target before resuming.
    assert(!sle_pcm_regulate(&c, period - 1, period));
    assert(!c.running && c.goal > PCM_MIN_DEPTH && c.ppm == 0);
    assert(!sle_pcm_regulate(&c, c.goal - 1, period));
    assert(sle_pcm_regulate(&c, c.goal, period));
    for (unsigned i = 0; i < 500; i++)
        assert(sle_pcm_regulate(&c, c.goal + PCM_FRAMES(80), period));
    assert(c.ppm == 4000);
    assert(sle_pcm_regulate(&c, PCM_FRAMES(300), period));
    assert(sle_pcm_regulate(&c, period, period));
    assert(c.goal == PCM_MAX_DEPTH);
    for (unsigned i = 0; i < 500; i++)
        assert(sle_pcm_regulate(&c, PCM_FRAMES(60), period));
    assert(c.ppm == -4000);
    return 0;
}
