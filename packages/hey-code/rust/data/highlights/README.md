# Pinned native highlighting

`highlights.wasm` is the unmodified `dist/highlights.wasm` from [`@pierre/highlights@0.5.1`](https://registry.npmjs.org/@pierre/highlights/-/highlights-0.5.1.tgz), Apache-2.0. SHA-256: `4ecae68679343350e10c00b322337575043f2685474d2fc0ef4928c01339b672`. It is byte-identical to T3 Code Nightly `0.1.12-nightly.20261123.5138`. Rust runs it through Wasmi; no JavaScript or web renderer is used.

`languages.json` and `token-types.json` contain that release's complete language aliases and token order. `colors.json` contains `[light, dark]` RGB integers for each token, resolved with the release's `prepareTheme`: Pierre Dark and T3's adjusted Pierre Light. The original Pierre palettes come from [commit 861ce3c](https://github.com/pierrecomputer/pierre/blob/861ce3c61e1cfeaf283d83e95a3767479e75bfee/packages/theme/zed/themes/pierre.json). T3's light adjustment repeatedly floors each RGB channel multiplied by 0.96 until `0.74 / (relative_sRGB_luminance + 0.05)` reaches 4.5, or 6 for original colors `#1ca1c7`, `#636363`, and `#1a85d4`. The sRGB linearization threshold is 0.03928. Token scope inheritance and the foreground fallback match `prepareTheme`.

`parity.json` records foreground spans from the published JavaScript wrapper for all 43 picker languages, embedded code, Unicode, CRLF/NUL, and aliases. Whitespace-only tokens are omitted like T3's composer; adjacent spans with identical light and dark colors are merged.

The versioned module ABI uses UTF-8 input at byte 81920, language ID at byte 0, output mode 3 at byte 1, and input byte length at bytes 2–5. After `highlight()`, bytes 6–13 contain the output address and byte length. Output is little-endian `(endUtf16, tokenId)` pairs; token `0xffffffff` advances past a line ending. The two host imports implement Unicode 17 `ID_Start`/`ID_Continue`, with U+200C/U+200D allowed as continuation. Pinning `unicode-id-start` prevents Unicode-version drift.

Distribution licenses and attribution for the engine, palettes, runtime, and Unicode tables are bundled in [`CodeHighlightingNotices.txt`](../../../Sources/HeyCode/Resources/CodeHighlightingNotices.txt).
