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
// Null indicates invalid pointers. Source may be null only when length is zero.
uint8_t *hc_render_diagram(uint32_t kind, const uint8_t *source, size_t length,
                           size_t *output_length, bool *success);
// Same ownership and source rules. Style is UTF-8 JSON: "classic", "sketch",
// or an object with optional fontFamily, ink, fill, paper, strokeWidth,
// roughness and seed fields. An empty style selects classic. Style may be null
// only when style_length is zero. Input and style are each limited to 1 MB.
uint8_t *hc_render_diagram_with_style(uint32_t kind, const uint8_t *source, size_t length,
                                      const uint8_t *style, size_t style_length,
                                      size_t *output_length, bool *success);
void hc_free_diagram(uint8_t *data, size_t length);

#ifdef __cplusplus
}
#endif

#endif
