#ifndef CONVERSATION_DIAGRAMS_H
#define CONVERSATION_DIAGRAMS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// kind: 1 = Mermaid, 2 = Graphviz. Source is UTF-8, without a terminator.
// A non-null result contains UTF-8 SVG when success is true, or a UTF-8 error.
// Release every non-null result exactly once with its returned length.
// Null indicates invalid pointers. All pointers must be valid, even for empty input.
uint8_t *hc_render_diagram(uint32_t kind, const uint8_t *source, size_t length,
                           size_t *output_length, bool *success);
void hc_free_diagram(uint8_t *data, size_t length);

#ifdef __cplusplus
}
#endif

#endif
