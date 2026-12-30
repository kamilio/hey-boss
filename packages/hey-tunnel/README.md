# Browser WireGuard tunnel

A Rust client compiled to WebAssembly connects a website to a private HTTP(S)
backend through an ordinary WireGuard router. No device VPN or browser extension.

```text
Website: Rust/WASM + TCP/IP
        │ encrypted WireGuard packets over WSS
        ▼
Public bridge: WebSocket ↔ UDP
        │ standard WireGuard UDP
        ▼
Router: WireGuard → private backend
```

The router decrypts traffic. The bridge has no WireGuard keys and forwards to
one fixed endpoint. The router's WireGuard port must be reachable from the
bridge; the backend has no public listener. This does not bypass carrier NAT.

## Build

Requires Rust with `wasm32-unknown-unknown`, `wasm-bindgen-cli` 0.2.128, and a
WASM-capable Clang (`brew install llvm` on macOS). Run `./build.sh`. Outputs:
`target/release/hey-tunnel` and `web/pkg/`. Serve `web/` with your website.
Run the binary directly, or place it on your server's PATH for the commands below.
Serve `.wasm` as `application/wasm`, and allow the bridge's WSS origin in your
site's `connect-src` policy. WASM also needs `'wasm-unsafe-eval'` in `script-src`
when a Content Security Policy is present. This does not require `'unsafe-eval'`.

The WireGuard core is vendored BoringTun 0.7.1 with a browser clock patch;
smoltcp supplies TCP/IP and DNS; rustls supplies TLS and certificate validation.
We own the browser integration and bridge, not a new
cryptographic protocol. No VPN framework or hosted service is required.

## Configure

Run a standalone WSS bridge with your domain's certificate and private key:

```sh
hey-tunnel --listen 0.0.0.0:8443 --router-endpoint router.example.com:51820 \
  --origin https://app.example.com --tls-cert fullchain.pem --tls-key privkey.pem
```

Add `--log-directory DIRECTORY` to collect `bridge.jsonl` beside your local
diagnostics. It retains two files of at most 5 MiB each, with owner-only access.
Connection records include timestamps, peer address, stage, byte totals, and OS
error codes; they never include packets, headers, keys, or error text. JSON is
also emitted to stderr. `router_handshake_reply` means the router replied; only
the client can verify WireGuard authentication.

The router endpoint can be an IP or hostname; DNS is refreshed for each new
connection. Restart after renewing the bridge's certificate. Without TLS,
listeners must be on loopback. To use your existing HTTPS server instead:

```sh
hey-tunnel --router-endpoint 203.0.113.10:51820 --origin https://app.example.com --proxy-limits
```

Proxy `wss://app.example.com/tunnel` to `http://127.0.0.1:8787/tunnel`, preserving
the WebSocket upgrade and Origin header. Keep that loopback listener private.
The bridge allows only the configured origin and fixed router endpoint, caps
concurrent connections and frame sizes, and expires idle connections. Apply
your HTTPS server's connection/rate limits at the public edge. Origin checking
is browser isolation; WireGuard peer keys provide authentication.
Each source IP can open ten connections per ten seconds, with eight active at
once. A connection must receive the router's WireGuard handshake response within
ten seconds; unauthenticated connections can forward at most four handshake
attempts and no data packets. Pings cannot extend that authentication deadline.
Behind a reverse proxy, enforce those per-client limits at the proxy and use
`--proxy-limits` to avoid combining all clients into the loopback address's bucket.
This option requires a loopback listener; global and handshake limits remain active.

The client generates and saves its identity in IndexedDB, atomically across
tabs. Reloading reuses it; storage errors never silently rotate the key. Do not
serve private keys in static files or put them in URLs. Each browser needs its
own peer and address. A Web Lock prevents two tabs using the same peer at once.

```js
import {getIdentity, connect} from './tunnel.js';
const identity = await getIdentity();
// Enroll identity.public_key on the router; the private key stays in the browser.
```

Add this peer on the router, with forwarding/firewall permission to reach the
backend and a return route for the tunnel subnet:

```ini
[Peer]
PublicKey = <browser public key>
AllowedIPs = 10.77.0.2/32
```

Do not set a browser endpoint on the router: it learns the bridge's UDP address
from the authenticated handshake. Use a distinct tunnel address for each peer.
The browser pins the router public key and sends a keepalive every 25 seconds.

```js
const tunnel = await connect({
  bridge_url: 'wss://app.example.com/tunnel',
  router_public_key: '<router public key>',
  tunnel_address: '10.77.0.2',
  backend_url: 'http://192.168.1.20:8080/',
});

const response = await tunnel.request('/api/status', {
  headers: {Authorization: 'Bearer …'},
});
console.log(await response.json());
await tunnel.close();
```

`tunnel.request()` supports methods, headers, binary bodies, streaming responses,
and `AbortSignal`. Responses are ordinary `Response` objects. IPv4 and IPv6 are
supported; the tunnel, DNS server, and backend addresses must use the same family.
For a hostname, add `dns_server: '192.168.1.1'`: queries travel inside WireGuard,
never through the browser's public DNS. Resolution happens once per connection.
Use `backend_url: 'https://backend.internal/'` for TLS all the way to the backend.
Public CAs are trusted by default; add `ca_certificate` containing a private CA's
PEM certificate when needed. Certificate chain, hostname/IP, and expiry checks
are always enforced. There is no insecure TLS bypass.

`connect()` resolves only after WireGuard authenticates the router and private
DNS succeeds. Its optional third argument is an AbortSignal for connecting.
`getIdentity()` supplies the key by default; the optional second argument is an
explicit private key for applications managing their own identity. `http:` is
also supported: encryption then ends at the router, with HTTP on the LAN hop.

Only explicit tunnel requests use the VPN. Native `fetch`, images, cookies,
redirects, and WebSockets are not automatically intercepted. Pass application
authentication headers explicitly. Redirect responses are returned to the
caller; requests cannot leave the configured backend origin. Compressed HTTP
bodies are rejected; requests ask for identity encoding.

The client bounds TCP buffers, applies response backpressure, permits 32
concurrent requests, and buffers uploads up to 16 MiB. A broken bridge rejects
pending requests; call `connect()` again to establish a fresh tunnel. Await
`close()` before reusing an identity so its cross-tab lock is released. Requests
are never automatically replayed, including POSTs. Backgrounded or suspended
browser tabs may lose their connection.

## Local checks

```sh
PLAYWRIGHT_CORE=/path/to/playwright-core ./check.sh
```

Browser checks use OpenSSL, installed Chrome, and Playwright WebKit. A test-only
`wireguard-go` peer serves HTTP inside its own userspace network, inaccessible
through host TCP sockets. Tests cover real WireGuard interoperability, binary
POSTs, concurrent requests, large bodies, slow readers, streaming, cancellation,
HEAD, backend restrictions, WSS, IPv6, wrong keys, and reconnects after a lost
connection, private DNS, HTTPS certificate rejection, and durable browser keys.
The Chrome check also holds a connection through WireGuard's two-minute rekey
interval and checks that packets use a new session afterward.
The Go dependencies are test-only. No router settings,
system routes, or administrator access are needed.

To test an actual Linux kernel WireGuard router with a separate private LAN:

```sh
DOCKER_CONTEXT=your-linux-docker PLAYWRIGHT_CORE=/path/to/playwright-core ./kernel-check.sh
```

Requires Docker with kernel WireGuard and `netem` support, plus the build/browser
tools above and Go. Docker Desktop or a dedicated Colima VM can provide Linux
on macOS. The test builds its own image and creates disposable containers:

```text
Chrome / WebKit → WSS bridge → kernel wg0 router → private HTTP(S)/DNS backend
                  WAN only       WAN + LAN          internal LAN only
```

The backend publishes no ports; direct IPv4/IPv6 access from the bridge must
fail. Both browsers run the same interoperability suite, then transfer data
with 2% packet loss, 1% duplication, and 25 ± 10 ms delay. Checks also revoke
the peer with `wg`, reject a forged source address through `AllowedIPs`, block
and restore forwarding, and interrupt an accepted POST before its response to
verify reconnecting does not apply it twice. Chrome verifies a real session
rekey after 125 seconds. Containers and networks are removed when the suite
finishes; the Docker image remains for reruns. No host VPN routes are changed.
