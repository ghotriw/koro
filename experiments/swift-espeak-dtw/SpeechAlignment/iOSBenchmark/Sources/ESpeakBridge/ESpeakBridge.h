#ifndef ESPEAK_BRIDGE_H
#define ESPEAK_BRIDGE_H

#include <stddef.h>

int koro_espeak_synthesize(
    const char *utf8_text,
    const char *voice_name,
    const char *data_path,
    const char *wav_path,
    const char *events_path,
    char *error_buffer,
    size_t error_buffer_size
);

#endif
