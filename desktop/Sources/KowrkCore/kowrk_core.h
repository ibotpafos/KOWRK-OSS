#ifndef KOWRK_CORE_H
#define KOWRK_CORE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Data is valid only during the callback. Keep context alive until stop returns.
typedef void (*kowrk_event_fn)(void *context, const uint8_t *data, size_t length);
void *kowrk_start(kowrk_event_fn callback, void *context);
bool kowrk_command(void *handle, const uint8_t *data, size_t length);
// Stops the worker and joins its thread. Never call from the event callback.
void kowrk_stop(void *handle);

// RNNoise denoiser for the microphone. The state is created on the audio thread.
void *kowrk_denoise_new(void);
void kowrk_denoise_free(void *handle);
bool kowrk_denoise_process(void *handle, float *samples, size_t frames);
float kowrk_vad_probability(void *handle, const float *samples, size_t frames);
#endif
