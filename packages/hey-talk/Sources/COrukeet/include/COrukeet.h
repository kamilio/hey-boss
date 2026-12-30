#ifndef HEY_TALK_ORUKEET_H
#define HEY_TALK_ORUKEET_H
#include <stdint.h>
#include <stddef.h>
typedef struct HMRecognizer HMRecognizer;
typedef struct nemo_speech_asr_result HMResult;
HMRecognizer *hm_create(const char *library, const char *model);
const char *hm_error(void);
HMResult *hm_transcribe(HMRecognizer *recognizer, const float *samples, int32_t count);
const char *hm_text(HMRecognizer *recognizer, HMResult *result);
size_t hm_word_count(HMRecognizer *recognizer, HMResult *result);
const char *hm_word_text(HMRecognizer *recognizer, HMResult *result, size_t index);
int32_t hm_word_start(HMRecognizer *recognizer, HMResult *result, size_t index);
int32_t hm_word_end(HMRecognizer *recognizer, HMResult *result, size_t index);
void hm_free_result(HMRecognizer *recognizer, HMResult *result);
void hm_destroy(HMRecognizer *recognizer);
#endif
