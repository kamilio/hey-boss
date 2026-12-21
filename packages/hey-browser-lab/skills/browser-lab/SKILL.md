---
name: browser-lab
description: Run standalone server browsers and attach services or tests through Playwright, including iPhone and Android emulation. Use for Browser Lab sessions, not the user's existing logged-in browser.
---

Use `browser-lab --help`. Commands default to this machine; `--host devbox` routes through the fleet supervisor's existing connection. Run automation on the owning server; its Playwright endpoint is loopback-only.

`browser-lab open --profile iphone` uses WebKit; `--profile android` uses Chromium. These emulate mobile browsers, not the operating systems. Desktop also supports Firefox and installed Chrome.

`browser-lab connect SESSION` returns the Playwright engine, version, endpoint and private headers. Keep headers out of logs. Use the reported Playwright version and pass both endpoint and headers to the matching engine's `connect`. Reuse its existing context and page.

Disconnect with `browser.close()` when done; the service keeps the session alive. Stop only sessions you own with `browser-lab close SESSION`. Unattached sessions expire after 30 idle minutes. Manual control disconnects automation; release control before reconnecting.

For a new host: `setup`, then `start`; `doctor` checks HTTPS, rendering and reconnection. `stop` terminates all browsers on that host. Fleet availability is best effort; sessions belong to each host independently.
