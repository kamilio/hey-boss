#ifndef HEY_CODE_CORE_H
#define HEY_CODE_CORE_H
// A handle belongs to one serial caller. Every response must be freed.
typedef struct Store HCStore;
HCStore *hc_open(const char *path);
char *hc_call(HCStore *store, const char *request);
// Thread-safe, independent of the store. Call off the UI thread; free with hc_free.
char *hc_highlight(const char *request);
// One cancellation handle per call. Cancel is thread-safe; close after the call returns.
typedef struct HCAgentCall HCAgentCall;
HCAgentCall *hc_agent_new(void);
char *hc_agent_call(HCAgentCall *call, const char *request);
void hc_agent_cancel(HCAgentCall *call);
void hc_agent_close(HCAgentCall *call);
void hc_close(HCStore *store);
void hc_free(char *value);
#endif
