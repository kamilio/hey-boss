#ifndef HEY_TALK_ORUKEET_H
#define HEY_TALK_ORUKEET_H
#include <stdint.h>
typedef struct HMRecognizer HMRecognizer;
HMRecognizer *hm_create(const char *library, const char *model);
const char *hm_error(void);
char *hm_transcribe(HMRecognizer *recognizer, const float *samples, int32_t count);
void hm_free_text(char *text);
void hm_destroy(HMRecognizer *recognizer);
#endif
