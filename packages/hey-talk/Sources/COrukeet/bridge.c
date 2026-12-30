#include "COrukeet.h"
#include "asr.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Dynamically loaded only by the disposable inference worker.
struct HMRecognizer {
    void *library;
    nemo_speech_asr_recognizer *recognizer;
    __typeof__(&nemo_speech_asr_destroy) destroy;
    __typeof__(&nemo_speech_asr_recognition_options_default) options;
    __typeof__(&nemo_speech_asr_recognize_f32) recognize;
    __typeof__(&nemo_speech_asr_result_transcript) transcript;
    __typeof__(&nemo_speech_asr_result_word_count) word_count;
    __typeof__(&nemo_speech_asr_result_word_text) word_text;
    __typeof__(&nemo_speech_asr_result_word_start_time) word_start;
    __typeof__(&nemo_speech_asr_result_word_end_time) word_end;
    __typeof__(&nemo_speech_asr_result_destroy) destroy_result;
    __typeof__(&nemo_speech_asr_last_error) error;
};
static char last_error[1024];
const char *hm_error(void) { return last_error; }
#define LOAD(field, symbol) do { \
    r->field = dlsym(r->library, #symbol); \
    if (!r->field) { snprintf(last_error, sizeof(last_error), "Missing %s", #symbol); goto failed; } \
} while (0)

HMRecognizer *hm_create(const char *library, const char *model) {
    HMRecognizer *r = calloc(1, sizeof(*r));
    if (!r) { snprintf(last_error, sizeof(last_error), "Cannot allocate Orukeet recognizer"); return NULL; }
    // GGML discovers its Metal backend beside the bundled runtime, not from
    // the user's shell or the release builder's machine.
    char *directory = strdup(library);
    if (!directory) { snprintf(last_error, sizeof(last_error), "Cannot allocate runtime path"); goto failed; }
    char *slash = strrchr(directory, '/');
    if (slash) { *slash = '\0'; setenv("GGML_BACKEND_DL_PATH", directory, 1); }
    free(directory);
    r->library = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!r->library) { snprintf(last_error, sizeof(last_error), "%s", dlerror()); goto failed; }
    __typeof__(&nemo_speech_asr_create) create = dlsym(r->library, "nemo_speech_asr_create");
    if (!create) { snprintf(last_error, sizeof(last_error), "Missing Orukeet factory"); goto failed; }
    LOAD(destroy, nemo_speech_asr_destroy);
    LOAD(options, nemo_speech_asr_recognition_options_default);
    LOAD(recognize, nemo_speech_asr_recognize_f32);
    LOAD(transcript, nemo_speech_asr_result_transcript);
    LOAD(destroy_result, nemo_speech_asr_result_destroy);
    LOAD(error, nemo_speech_asr_last_error);
    LOAD(word_count, nemo_speech_asr_result_word_count);
    LOAD(word_text, nemo_speech_asr_result_word_text);
    LOAD(word_start, nemo_speech_asr_result_word_start_time);
    LOAD(word_end, nemo_speech_asr_result_word_end_time);
    nemo_speech_asr_backend_config backend = {.size = sizeof(backend), .gpu = 0};
    nemo_speech_asr_model_config weights = {.size = sizeof(weights), .path = model};
    nemo_speech_asr_recognizer_config config = {.size = sizeof(config), .backend = &backend, .model = &weights};
    if (create(&config, &r->recognizer) != NEMO_SPEECH_ASR_OK) {
        snprintf(last_error, sizeof(last_error), "%s", r->error()); goto failed;
    }
    return r;
failed:
    hm_destroy(r);
    return NULL;
}

HMResult *hm_transcribe(HMRecognizer *r, const float *samples, int32_t count) {
    nemo_speech_asr_recognition_options options = r->options();
    options.enable_automatic_punctuation = true;
    options.enable_word_time_offsets = true;
    nemo_speech_asr_result *result = NULL;
    nemo_speech_asr_status status = r->recognize(r->recognizer, &options, samples, count, 16000, &result);
    if (status == NEMO_SPEECH_ASR_OK && result) return result;
    snprintf(last_error, sizeof(last_error), "%s", r->error());
    if (result) r->destroy_result(result);
    return NULL;
}
const char *hm_text(HMRecognizer *r, HMResult *result) { return r->transcript(result, 0); }
size_t hm_word_count(HMRecognizer *r, HMResult *result) { return r->word_count(result, 0); }
const char *hm_word_text(HMRecognizer *r, HMResult *result, size_t i) { return r->word_text(result, 0, i); }
int32_t hm_word_start(HMRecognizer *r, HMResult *result, size_t i) { return r->word_start(result, 0, i); }
int32_t hm_word_end(HMRecognizer *r, HMResult *result, size_t i) { return r->word_end(result, 0, i); }
void hm_free_result(HMRecognizer *r, HMResult *result) { r->destroy_result(result); }
void hm_destroy(HMRecognizer *r) {
    if (!r) return;
    if (r->recognizer) r->destroy(r->recognizer);
    if (r->library) dlclose(r->library);
    free(r);
}
