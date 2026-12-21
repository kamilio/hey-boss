# Browser Lab

Each enabled machine owns an independent browser service. Services connect to
their local Playwright endpoint; the Hey Boss Browser tab reaches the same
sessions over the existing fleet connection. Closing a viewer or disconnecting
the fleet does not stop browsers.

```text
Browser tab ── fleet connection ── dev box ── Browser Lab
                                      local services ─┘
```

Run `hey-boss browser-lab setup` on machines that will run browsers. Bun is required;
Linux also needs `xvfb`, `xauth`, and Playwright's browser system libraries. Enable the service in
`~/.hey-boss/fleet.yaml` on the fleet supervisor:

```yaml
machines:
  local:
    browser: false
  devbox:
    browser: true
  devboxkjopekpoe:
    browser: true
```

Keep the machine's existing workers and projects. `browser` defaults to false.
systemd or launchd owns each enabled service. Run `hey-boss browser-lab doctor` on
the server to verify Chromium, Firefox, WebKit, HTTPS, rendering, and reconnection.
Chrome is also supported if installed separately. There is no Agent Browser dependency.
On Linux, Chromium and Chrome use a private Xvfb display on their server. They run
in normal headed mode without opening a client window or spoofing browser identity.

`hey-boss browser-lab open --host devbox --engine chromium` creates a session.
Use `--profile iphone` (iPhone 13 / WebKit) or `--profile android` (Pixel 7 /
Chromium) for mobile viewport, pixel density, touch, and user-agent settings.
The Browser tab offers the same profiles under New browser. Desktop is the default;
mobile profiles emulate the browser, not iOS or Android itself.
On that server, `hey-boss browser-lab connect SESSION` returns `wsEndpoint` and
`headers`; pass both to Playwright's `chromium.connect(wsEndpoint, {headers})`
(or the matching engine). Treat the headers as credentials. Client and server
must use the same Playwright version, currently 1.62.1.

The loopback port is chosen automatically. Discovery and credentials live in
the owner-private `~/.local/share/hey-boss/browser-lab/` directory. No public
listener or extra SSH tunnel is needed. Unattached sessions expire after thirty
minutes without input; connected test clients keep their browsers alive.

Taking manual control disconnects test clients. Release control and reconnect
the test to resume. Manual control expires after thirty seconds without a viewer
heartbeat. Watching alone never changes the viewport or keeps idle sessions alive.

The Playwright backend is adapted from `quora/bug-analyzer`'s Browser Lab;
the standalone service and fleet integration live here.
