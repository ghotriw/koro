#include "ESpeakBridge.h"

#include <TargetConditionals.h>
#include <stdio.h>
#if (TARGET_OS_IOS || TARGET_OS_OSX) && !TARGET_OS_MACCATALYST
#include <ESpeakNG/espeak_ng.h>
#include <ESpeakNG/speak_lib.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    int type;
    int text_position;
    int length;
    int audio_position;
    char phoneme[9];
} EventRecord;

static pthread_mutex_t synth_mutex = PTHREAD_MUTEX_INITIALIZER;
// Of the synthesis that holds synth_mutex.
static forced_alignment_espeak_is_cancelled synth_is_cancelled;
static void *synth_cancellation_context;
static FILE *output_wav;
static EventRecord *event_records;
static size_t event_count;
static size_t event_capacity;
static size_t pcm_sample_count;
static int callback_failed;

static bool cancelled(void) {
    return synth_is_cancelled && synth_is_cancelled(synth_cancellation_context);
}

static void set_error(char *buffer, size_t capacity, const char *message) {
    if (buffer && capacity > 0) snprintf(buffer, capacity, "%s", message);
}

static void write_u16_le(FILE *file, uint16_t value) {
    fputc(value & 0xff, file);
    fputc((value >> 8) & 0xff, file);
}

static void write_u32_le(FILE *file, uint32_t value) {
    write_u16_le(file, (uint16_t)(value & 0xffff));
    write_u16_le(file, (uint16_t)(value >> 16));
}

static int collect_output(short *samples, int count, espeak_EVENT *incoming) {
    if (cancelled()) {
        callback_failed = 1;
        return 1;
    }
    if (samples && count > 0) {
        if (!output_wav || fwrite(samples, sizeof(int16_t), (size_t)count, output_wav) != (size_t)count) {
            callback_failed = 1;
            return 1;
        }
        pcm_sample_count += (size_t)count;
    }
    if (!incoming) return callback_failed;

    for (espeak_EVENT *event = incoming; event->type != espeakEVENT_LIST_TERMINATED; event++) {
        if (event->type != espeakEVENT_WORD && event->type != espeakEVENT_PHONEME) continue;
        if (event_count == event_capacity) {
            size_t new_capacity = event_capacity ? event_capacity * 2 : 1024;
            EventRecord *new_records = realloc(event_records, new_capacity * sizeof(EventRecord));
            if (!new_records) { callback_failed = 1; return 1; }
            event_records = new_records;
            event_capacity = new_capacity;
        }
        EventRecord *record = &event_records[event_count++];
        record->type = event->type;
        record->text_position = event->text_position;
        record->length = event->length;
        record->audio_position = event->audio_position;
        memset(record->phoneme, 0, sizeof(record->phoneme));
        if (event->type == espeakEVENT_PHONEME) {
            memcpy(record->phoneme, event->id.string, sizeof(record->phoneme) - 1);
        }
    }
    return callback_failed;
}

static int write_wav_header(FILE *file, uint32_t pcm_bytes, uint32_t sample_rate) {
    rewind(file);
    if (fwrite("RIFF", 1, 4, file) != 4) return 0;
    write_u32_le(file, 36 + pcm_bytes);
    if (fwrite("WAVEfmt ", 1, 8, file) != 8) return 0;
    write_u32_le(file, 16);
    write_u16_le(file, 1);
    write_u16_le(file, 1);
    write_u32_le(file, sample_rate);
    write_u32_le(file, sample_rate * 2);
    write_u16_le(file, 2);
    write_u16_le(file, 16);
    if (fwrite("data", 1, 4, file) != 4) return 0;
    write_u32_le(file, pcm_bytes);
    return ferror(file) == 0;
}

static void reset_state(void) {
    output_wav = NULL;
    free(event_records);
    event_records = NULL;
    event_count = event_capacity = pcm_sample_count = 0;
    callback_failed = 0;
    synth_is_cancelled = NULL;
    synth_cancellation_context = NULL;
}

int forced_alignment_espeak_synthesize(const char *utf8_text, const char *voice_name,
                           const char *data_path, const char *wav_path,
                           const char *events_path, forced_alignment_espeak_is_cancelled is_cancelled,
                           void *cancellation_context, char *error_buffer,
                           size_t error_buffer_size) {
    if (!utf8_text || !voice_name || !data_path || !wav_path || !events_path) {
        set_error(error_buffer, error_buffer_size, "Missing eSpeak input or output path");
        return 1;
    }

    // eSpeak-NG has one global state, so one synthesis runs at a time. A cancelled one stops waiting.
    while (pthread_mutex_trylock(&synth_mutex) != 0) {
        if (is_cancelled && is_cancelled(cancellation_context)) return FORCED_ALIGNMENT_ESPEAK_CANCELLED;
        usleep(10000);
    }
    reset_state();
    synth_is_cancelled = is_cancelled;
    synth_cancellation_context = cancellation_context;
    int initialized = 0, result = 1;
    FILE *events_file = NULL;
    output_wav = fopen(wav_path, "wb+");
    if (!output_wav) { set_error(error_buffer, error_buffer_size, "Could not create reference WAV"); goto cleanup; }
    events_file = fopen(events_path, "w");
    if (!events_file) { set_error(error_buffer, error_buffer_size, "Could not create event TSV"); goto cleanup; }

    // The steps of espeak_Initialize, which ends the whole process when the data cannot be read, or with
    // DONT_EXIT hides the error behind the sample rate of an earlier run.
    espeak_ng_InitializePath(data_path);
    espeak_ng_ERROR_CONTEXT context = NULL;
    espeak_ng_STATUS status = espeak_ng_Initialize(&context);
    espeak_ng_ClearErrorContext(&context);
    if (status == ENS_OK) status = espeak_ng_InitializeOutput(ENOUTPUT_MODE_SYNCHRONOUS, 20, NULL);
    if (status == ENS_OK) status = espeak_ng_SetPhonemeEvents(1, 0);
    int sample_rate = espeak_ng_GetSampleRate();
    if (status != ENS_OK || sample_rate <= 0) { set_error(error_buffer, error_buffer_size, "eSpeak-NG initialization failed"); goto cleanup; }
    initialized = 1;
    espeak_SetSynthCallback(collect_output);
    if (espeak_SetVoiceByName(voice_name) != EE_OK) { set_error(error_buffer, error_buffer_size, "Unknown eSpeak-NG voice"); goto cleanup; }
    if (!write_wav_header(output_wav, 0, (uint32_t)sample_rate)) { set_error(error_buffer, error_buffer_size, "Could not write WAV header"); goto cleanup; }

    unsigned int identifier = 0;
    espeak_ERROR synth_result = espeak_Synth(utf8_text, strlen(utf8_text) + 1, 0, POS_CHARACTER, 0,
                                              espeakCHARS_UTF8 | espeakENDPAUSE, &identifier, NULL);
    if (cancelled()) { result = FORCED_ALIGNMENT_ESPEAK_CANCELLED; goto cleanup; }
    if (synth_result != EE_OK || espeak_Synchronize() != EE_OK || callback_failed) {
        set_error(error_buffer, error_buffer_size, "eSpeak-NG synthesis callback failed"); goto cleanup;
    }
    if (pcm_sample_count > (UINT32_MAX - 36) / sizeof(int16_t)) {
        set_error(error_buffer, error_buffer_size, "Reference WAV exceeds RIFF size limit"); goto cleanup;
    }
    if (!write_wav_header(output_wav, (uint32_t)(pcm_sample_count * sizeof(int16_t)), (uint32_t)sample_rate)) {
        set_error(error_buffer, error_buffer_size, "Could not finalize reference WAV"); goto cleanup;
    }
    for (size_t index = 0; index < event_count; index++) {
        const EventRecord *event = &event_records[index];
        if (fprintf(events_file, "%d\t%d\t%d\t%d\t%s\n", event->type, event->text_position,
                    event->length, event->audio_position, event->phoneme) < 0) {
            set_error(error_buffer, error_buffer_size, "Could not write event TSV"); goto cleanup;
        }
    }
    if (fflush(output_wav) != 0 || fflush(events_file) != 0) {
        set_error(error_buffer, error_buffer_size, "Could not flush synthesized output"); goto cleanup;
    }
    result = 0;

cleanup:
    if (initialized) espeak_Terminate();
    if (output_wav) fclose(output_wav);
    if (events_file) fclose(events_file);
    reset_state();
    pthread_mutex_unlock(&synth_mutex);
    return result;
}
#else
int forced_alignment_espeak_synthesize(const char *utf8_text, const char *voice_name,
                           const char *data_path, const char *wav_path,
                           const char *events_path, forced_alignment_espeak_is_cancelled is_cancelled,
                           void *cancellation_context, char *error_buffer,
                           size_t error_buffer_size) {
    (void)utf8_text; (void)voice_name; (void)data_path; (void)wav_path; (void)events_path;
    (void)is_cancelled; (void)cancellation_context;
    if (error_buffer && error_buffer_size > 0) {
        snprintf(error_buffer, error_buffer_size, "eSpeak-NG synthesis is only available on iOS and native macOS");
    }
    return 1;
}
#endif
