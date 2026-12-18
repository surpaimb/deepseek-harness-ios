#ifndef DSH_AEC3_H
#define DSH_AEC3_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DSHAEC3 DSHAEC3;

enum {
    DSH_AEC3_OK = 0,
    DSH_AEC3_INVALID_ARGUMENT = 1,
    DSH_AEC3_PROCESSING_FAILED = 2,
};

/// Creates an independent mono processor at 16000, 32000 or 48000 Hz.
DSHAEC3 *dsh_aec3_create(int32_t sample_rate);
void dsh_aec3_destroy(DSHAEC3 *processor);

/// Discards filter history after a route change, discontinuity or session switch.
int32_t dsh_aec3_reset(DSHAEC3 *processor);

/// Processes one chronological pair of 10 ms signed PCM frames. Render holds the
/// samples sent to playback, capture holds the input to filter, and output holds
/// the filtered capture. Each buffer must have sample_rate / 100 samples.
/// Serialize calls on a processor and provide the measured 0...500 ms delay.
int32_t dsh_aec3_process(DSHAEC3 *processor,
                        const int16_t *render, size_t render_count,
                        const int16_t *capture, size_t capture_count,
                        int16_t *output, size_t output_count,
                        int32_t delay_ms);

#ifdef __cplusplus
}
#endif

#endif
