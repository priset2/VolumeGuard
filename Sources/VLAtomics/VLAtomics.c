#include "VLAtomics.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct VLRTState {
    _Atomic uint32_t gainBits;
    _Atomic uint64_t callbacks;
    _Atomic uint32_t inputPeakBits;
    _Atomic uint32_t outputPeakBits;
    _Atomic uint32_t inputHoldBits;
    _Atomic uint32_t outputHoldBits;
};

static uint32_t float_to_bits(float value) {
    uint32_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static float bits_to_float(uint32_t bits) {
    float value = 0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

VLRTState *vl_rt_create(void) {
    VLRTState *state = (VLRTState *)calloc(1, sizeof(VLRTState));
    if (!state) { return NULL; }
    atomic_init(&state->gainBits, float_to_bits(0.0f));
    atomic_init(&state->callbacks, 0);
    atomic_init(&state->inputPeakBits, float_to_bits(0.0f));
    atomic_init(&state->outputPeakBits, float_to_bits(0.0f));
    atomic_init(&state->inputHoldBits, float_to_bits(0.0f));
    atomic_init(&state->outputHoldBits, float_to_bits(0.0f));
    return state;
}

void vl_rt_destroy(VLRTState *state) {
    free(state);
}

void vl_rt_set_gain(VLRTState *state, float gain) {
    if (!state) { return; }
    if (gain < 0.0f) { gain = 0.0f; }
    if (gain > 1.0f) { gain = 1.0f; }
    atomic_store_explicit(&state->gainBits, float_to_bits(gain), memory_order_relaxed);
}

float vl_rt_get_gain(VLRTState *state) {
    if (!state) { return 0.0f; }
    return bits_to_float(atomic_load_explicit(&state->gainBits, memory_order_relaxed));
}

void vl_rt_report(VLRTState *state, float inputPeak, float outputPeak) {
    if (!state) { return; }
    atomic_store_explicit(&state->inputPeakBits, float_to_bits(inputPeak), memory_order_relaxed);
    atomic_store_explicit(&state->outputPeakBits, float_to_bits(outputPeak), memory_order_relaxed);
    /* Single writer (the render callback); readers only load. Decay per block
       is ~1 s time-constant at 512 frames / 48 kHz, so playback detection
       stops within a few seconds after audio ends. */
    float heldIn = bits_to_float(atomic_load_explicit(&state->inputHoldBits, memory_order_relaxed)) * 0.99f;
    if (inputPeak > heldIn) { heldIn = inputPeak; }
    atomic_store_explicit(&state->inputHoldBits, float_to_bits(heldIn), memory_order_relaxed);
    float heldOut = bits_to_float(atomic_load_explicit(&state->outputHoldBits, memory_order_relaxed)) * 0.99f;
    if (outputPeak > heldOut) { heldOut = outputPeak; }
    atomic_store_explicit(&state->outputHoldBits, float_to_bits(heldOut), memory_order_relaxed);
    atomic_fetch_add_explicit(&state->callbacks, 1, memory_order_relaxed);
}

uint64_t vl_rt_callbacks(VLRTState *state) {
    if (!state) { return 0; }
    return atomic_load_explicit(&state->callbacks, memory_order_relaxed);
}

float vl_rt_input_peak(VLRTState *state) {
    if (!state) { return 0.0f; }
    return bits_to_float(atomic_load_explicit(&state->inputPeakBits, memory_order_relaxed));
}

float vl_rt_output_peak(VLRTState *state) {
    if (!state) { return 0.0f; }
    return bits_to_float(atomic_load_explicit(&state->outputPeakBits, memory_order_relaxed));
}

float vl_rt_input_peak_hold(VLRTState *state) {
    if (!state) { return 0.0f; }
    return bits_to_float(atomic_load_explicit(&state->inputHoldBits, memory_order_relaxed));
}

float vl_rt_output_peak_hold(VLRTState *state) {
    if (!state) { return 0.0f; }
    return bits_to_float(atomic_load_explicit(&state->outputHoldBits, memory_order_relaxed));
}

void vl_rt_reset_stats(VLRTState *state) {
    if (!state) { return; }
    atomic_store_explicit(&state->callbacks, 0, memory_order_relaxed);
    atomic_store_explicit(&state->inputPeakBits, float_to_bits(0.0f), memory_order_relaxed);
    atomic_store_explicit(&state->outputPeakBits, float_to_bits(0.0f), memory_order_relaxed);
    atomic_store_explicit(&state->inputHoldBits, float_to_bits(0.0f), memory_order_relaxed);
    atomic_store_explicit(&state->outputHoldBits, float_to_bits(0.0f), memory_order_relaxed);
}