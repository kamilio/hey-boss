WireGuard protocol core from Cloudflare BoringTun 0.7.1 (BSD-3-Clause).
Source: https://github.com/cloudflare/boringtun

Only the protocol, serialization, and clock modules are included. Device drivers,
CLI, and foreign-language bindings are unused. Native clocks are unchanged;
WASM uses `web-time` for its monotonic clock, and handshake timestamps use
`web-time::SystemTime` (which delegates to std on native targets). The protocol
and cryptographic implementation are unchanged.
