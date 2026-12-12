#include <speak_lib.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int16_t *pcm = NULL;
static size_t pcm_count = 0, pcm_capacity = 0;
static espeak_EVENT *events = NULL;
static size_t event_count = 0, event_capacity = 0;

static int collect(short *samples, int count, espeak_EVENT *incoming) {
    if (samples && count > 0) {
        if (pcm_count + (size_t)count > pcm_capacity) {
            pcm_capacity = (pcm_count + (size_t)count) * 2;
            pcm = realloc(pcm, pcm_capacity * sizeof(int16_t));
            if (!pcm) return 1;
        }
        memcpy(pcm + pcm_count, samples, (size_t)count * sizeof(int16_t));
        pcm_count += (size_t)count;
    }
    if (incoming) for (espeak_EVENT *e = incoming; e->type != espeakEVENT_LIST_TERMINATED; e++) {
        if (e->type == espeakEVENT_WORD || e->type == espeakEVENT_PHONEME) {
            if (event_count == event_capacity) {
                event_capacity = event_capacity ? event_capacity * 2 : 1024;
                events = realloc(events, event_capacity * sizeof(espeak_EVENT));
                if (!events) return 1;
            }
            events[event_count++] = *e;
        }
    }
    return 0;
}

static void le16(FILE *f, uint16_t x) { fputc(x & 255, f); fputc((x >> 8) & 255, f); }
static void le32(FILE *f, uint32_t x) { le16(f, x & 65535); le16(f, x >> 16); }

int main(int argc, char **argv) {
    if (argc != 5) { fprintf(stderr, "Usage: espeak_bridge INPUT.txt VOICE AUDIO.wav MARKERS.tsv\n"); return 2; }
    FILE *in = fopen(argv[1], "rb"); if (!in) { perror(argv[1]); return 1; }
    fseek(in, 0, SEEK_END); long len = ftell(in); rewind(in);
    char *text = calloc((size_t)len + 1, 1); fread(text, 1, (size_t)len, in); fclose(in);
    int rate = espeak_Initialize(AUDIO_OUTPUT_SYNCHRONOUS, 20, NULL, espeakINITIALIZE_PHONEME_EVENTS);
    if (rate <= 0) { fprintf(stderr, "espeak_Initialize failed\n"); return 1; }
    espeak_SetSynthCallback(collect);
    if (espeak_SetVoiceByName(argv[2]) != EE_OK) { fprintf(stderr, "Unknown eSpeak voice: %s\n", argv[2]); return 1; }
    unsigned int id = 0;
    espeak_ERROR e = espeak_Synth(text, (size_t)len + 1, 0, POS_CHARACTER, 0,
        espeakCHARS_UTF8 | espeakENDPAUSE, &id, NULL);
    if (e != EE_OK) { fprintf(stderr, "eSpeak Synth failed: %d\n", e); return 1; }
    espeak_ERROR syncResult=espeak_Synchronize();
    if (syncResult != EE_OK) { fprintf(stderr, "eSpeak synchronize failed: %d\n", syncResult); return 1; }
    FILE *wav = fopen(argv[3], "wb"); if (!wav) { perror(argv[3]); return 1; }
    fwrite("RIFF",1,4,wav); le32(wav,(uint32_t)(36+pcm_count*2)); fwrite("WAVEfmt ",1,8,wav);
    le32(wav,16); le16(wav,1); le16(wav,1); le32(wav,(uint32_t)rate); le32(wav,(uint32_t)rate*2);
    le16(wav,2); le16(wav,16); fwrite("data",1,4,wav); le32(wav,(uint32_t)(pcm_count*2));
    fwrite(pcm,sizeof(int16_t),pcm_count,wav); fclose(wav);
    FILE *out = fopen(argv[4], "w"); if (!out) { perror(argv[4]); return 1; }
    for (size_t i=0; i<event_count; i++) {
        espeak_EVENT *event=&events[i];
        char phoneme[9]={0};
        if (event->type==espeakEVENT_PHONEME) { memcpy(phoneme,event->id.string,8); phoneme[8]=0; }
        fprintf(out,"%d\t%d\t%d\t%d\t%s\n",event->type,event->text_position,event->length,event->audio_position,phoneme);
    }
    fclose(out);
    fprintf(stderr,"eSpeak: %zu samples, %zu events, %d Hz\n",pcm_count,event_count,rate);
    espeak_Terminate(); free(text); free(pcm); free(events); return 0;
}
