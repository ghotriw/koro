#ifndef SPEECH_ALIGNMENT_ESPEAK_BRIDGE_H
#define SPEECH_ALIGNMENT_ESPEAK_BRIDGE_H

#include <stddef.h>

/// What `speech_alignment_espeak_synthesize` returns when `is_cancelled` stopped it. 0 is success, any other value an error.
#define SPEECH_ALIGNMENT_ESPEAK_CANCELLED 2

/// Asked on the thread of the synthesis, while it waits for its turn and while it speaks.
typedef int (*speech_alignment_espeak_is_cancelled)(void *context);

/// Speaks the text into a WAV file and its word and phoneme events into a TSV file. One synthesis runs at a time;
/// others wait. `is_cancelled` may be NULL and stops only this one.
int speech_alignment_espeak_synthesize(
    const char *utf8_text,
    const char *voice_name,
    const char *data_path,
    const char *wav_path,
    const char *events_path,
    speech_alignment_espeak_is_cancelled is_cancelled,
    void *cancellation_context,
    char *error_buffer,
    size_t error_buffer_size
);

#endif
