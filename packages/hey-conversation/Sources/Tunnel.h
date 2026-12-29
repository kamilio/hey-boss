#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
void *hc_create(const char *config);
void hc_destroy(void *client);
const char *hc_error(void *client);
bool hc_ready(void *client);
int32_t hc_poll(void *client);
uint32_t hc_next_delay(void *client);
int32_t hc_receive(void *client, const uint8_t *bytes, size_t len);
int32_t hc_packet(void *client, uint8_t *bytes);
int32_t hc_open(void *client, uint16_t port);
int32_t hc_write(void *client, uint32_t id, const uint8_t *bytes, size_t len);
int32_t hc_read(void *client, uint32_t id, uint8_t *bytes);
int32_t hc_finished(void *client, uint32_t id);
void hc_close(void *client, uint32_t id);
