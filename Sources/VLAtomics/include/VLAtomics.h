#ifndef VLATOMICS_H
#define VLATOMICS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Small lock-free state shared between the CoreAudio real-time callback and
/// the engine queue. All accessors are C11 atomics, so the callback never
/// allocates, locks, or touches the Objective-C runtime.
typedef struct VLRTState VLRTState;

VLRTState *vl_rt_create(void);
void vl_rt_destroy(VLRTState *state);

void vl_rt_set_gain(VLRTState *state, float gain);
float vl_rt_get_gain(VLRTState *state);

void vl_rt_report(VLRTState *state, float inputPeak, float outputPeak);
uint64_t vl_rt_callbacks(VLRTState *state);
float vl_rt_input_peak(VLRTState *state);
float vl_rt_output_peak(VLRTState *state);
/// Peak hold with decay (~0.998 per render block): used by the engine's
/// exposure sampler to tell whether audio was actually flowing recently.
float vl_rt_input_peak_hold(VLRTState *state);
float vl_rt_output_peak_hold(VLRTState *state);
void vl_rt_reset_stats(VLRTState *state);

#ifdef __cplusplus
}
#endif

#endif