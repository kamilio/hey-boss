# Browser WireGuard tunnel

A Rust client compiled to WebAssembly connects a website to a private HTTP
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

The WireGuard core is vendored BoringTun 0.7.1 with a browser clock patch;
smoltcp supplies TCP/IP. We own the browser integration and bridge, not a new
cryptographic protocol. No VPN framework or hosted service is required.

## Configure

Start the bridge beside your existing HTTPS server:

```sh
hey-tunnel --router-endpoint 203.0.113.10:51820 --origin https://app.example.com
```

Proxy `wss://app.example.com/tunnel` to `http://127.0.0.1:8787/tunnel`, preserving
the WebSocket upgrade and Origin header. Keep that loopback listener private.
The bridge allows only the configured origin and fixed router endpoint, caps
concurrent connections and frame sizes, and expires idle connections. Apply
your HTTPS server's connection/rate limits at the public edge. Origin checking
is browser isolation; WireGuard peer keys provide authentication.

Generate an identity **in the browser**, then save the private key in that
browser's local storage (for example IndexedDB). Do not serve private keys in
static files or put them in URLs. Each browser needs its own peer and address;
only one active tunnel may use a peer identity at a time.

```js
import {createIdentity, connect} from './tunnel.js';
const identity = await createIdentity();
// Save identity.private_key locally; enroll identity.public_key on the router.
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
}, identity.private_key);

const response = await tunnel.request('/api/status', {
  headers: {Authorization: 'Bearer …'},
});
console.log(await response.json());
tunnel.close();
```

`tunnel.request()` supports methods, headers, binary bodies, streaming responses,
and `AbortSignal`. Responses are ordinary `Response` objects. IPv4 and IPv6 are
supported; the tunnel and backend addresses must use the same family. Backend
URLs currently require a literal IP and `http:`; HTTP bytes are encrypted by
WireGuard between the browser and router. The router-to-backend hop is normal
LAN HTTP. DNS and an additional inner HTTPS layer are not implemented.

Only explicit tunnel requests use the VPN. Native `fetch`, images, cookies,
redirects, and WebSockets are not automatically intercepted. Pass application
authentication headers explicitly. Redirect responses are returned to the
caller; requests cannot leave the configured backend origin. Compressed HTTP
bodies are rejected; requests ask for identity encoding.

The client bounds TCP buffers, applies response backpressure, permits 32
concurrent requests, and buffers uploads up to 16 MiB. A broken bridge rejects
pending requests; call `connect()` again to establish a fresh tunnel. Requests
are never automatically replayed, including POSTs. Backgrounded or suspended
browser tabs may lose their connection.

## Local checks

```sh
./build.sh
CARGO_TARGET_DIR="$PWD/target" cargo test
node --test tests/http.mjs
TMPDIR="$PWD/target/tmp" go -C tests/peer build -o ../../target/interop-peer .
PLAYWRIGHT_CORE=/path/to/playwright-core TMPDIR="$PWD/target/tmp" node tests/browser.mjs
```

Browser checks use OpenSSL, installed Chrome, and Playwright WebKit. A test-only
`wireguard-go` peer serves HTTP inside its own userspace network, inaccessible
through host TCP sockets. Tests cover real WireGuard interoperability, binary
POSTs, concurrent requests, large bodies, slow readers, streaming, cancellation,
HEAD, backend restrictions, WSS, IPv6, wrong keys, and reconnects after a lost
connection. The Go dependencies are test-only. No router settings,
system routes, or administrator access are needed.
