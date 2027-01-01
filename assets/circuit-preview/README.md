Falstad source stays UTF-8 text through `show_media`, saved chats, and the phone API (`falstad` response field). `.falstad` / `.circuit` attachments and Markdown fences use the same offline viewer as native WebKit. Invalid or unsupported elements show the parser error and original source.

Rebuild the bundled renderer from the matching TypeScript sources in `poe-code` (Falstad, circuit engine and diagram-style):

```sh
bash tools/update-circuit-assets.sh ../poe-code/packages/safe-bash-command-falstad
PLAYWRIGHT_CORE=<playwright-core path> node tools/circuit_preview_checks.js
```

The browser package exports `mountCircuit(container, source, {theme, paused, drawingStyle})` with `play`, `pause`, and `dispose`. The host pauses offscreen previews and disposes removed views. Native checks use `HEY_BOSS_AUDIT_CIRCUIT=<scratch directory>` with an audit app bundle containing `circuits.js` in Resources.

The bundled engine supports linear components, diodes/LEDs, op-amps, logic gates, 555 timers, and decade counters. Host checks cover RC and public-format 555 fixtures; the engine package owns electrical correctness and broader format acceptance. This is not universal Falstad compatibility.
