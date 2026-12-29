# hey-airplay

Rust library and CLI for projecting conversation diagrams to an AirPlay TV.
Projection is **off by default, separately for each thread**.

```text
show_media → existing Mermaid/Graphviz renderer → image on the Mac/phone
                                               │
                                  thread enabled? → hey-airplay
                                                      │
                                         SVG/PNG/JPEG → 1080p frame
                                                      │ paired, encrypted AirPlay
                                                      TV
```

## Use

Build with `cargo build --release -p hey-airplay`; install that binary alongside
`hey-boss` or on PATH. `hey-boss chat airplay` forwards to the standalone CLI. Normal
Hey Boss upgrades include the binary. Run on the Mac hosting the conversation,
on the receiver's local network.

```sh
hey-boss chat airplay discover
hey-boss chat airplay pair 'Living Room TV'
hey-boss chat airplay on 'Living Room TV' --thread CHAT_ID
hey-boss chat airplay status --thread CHAT_ID
hey-boss chat airplay on 'Bedroom TV' --thread CHAT_ID
hey-boss chat airplay off --thread CHAT_ID
```

Inside a Hey Boss conversation, `HEY_BOSS_CHAT_ID` supplies `--thread`, so the
assistant can run `hey-boss chat airplay on 'Living Room TV'`. Outside a conversation,
an explicit ID is required. Names must match discovery exactly (ignoring case);
ambiguous names and audio-only receivers are rejected. A receiver belongs to
one enabled thread at a time. Switching targets tears down the previous session.

Pair once using the PIN shown on the TV, or its configured AirPlay password.
`hey-boss chat airplay pair NAME` starts the TV challenge, then opens Hey Boss's
private credential dialog when the receiver requests a code. The assistant runs
the command and waits; the user enters the code in that dialog. Codes (including
leading zeros) and passwords pass directly to the pairing process through a
private socket, never command arguments, environment variables, files or tool output.
Cancellation ends the attempt; do not automatically ask again. Pairing credentials
are stored privately and reused. Standalone `hey-airplay pair NAME` reads stdin,
hidden on an interactive terminal; redirected private input works too.

For an assistant: discover the exact mirroring receiver name, enable it for the
current thread, then use `show_media`. `enabled: true` means configured; it does
not mean the TV has received a frame. If projection reports pairing is required,
run `pair NAME`, wait for successful `paired: true`, then retry that diagram once.
Stop on cancellation or failed pairing. Use `status` to check projection and
`off` to stop; never guess a thread ID or treat a numeric-looking ID as a number.
Outside Hey Boss, pass the actual Hey Boss conversation ID explicitly; a T3 thread
ID is not interchangeable with it. The screen image stays available on failure.

Once enabled, every image or rendered diagram passed to `show_media` projects
automatically after its normal screen display succeeds. `hide_media` clears the
TV while retaining the target. `off` (also `stop`) clears the TV and disables
future projection. Failures are reported in the tool result; the screen image
remains available. Interactive Falstad circuits are not still images.

Standalone images use the same persistent session:

```sh
hey-airplay show diagram.svg --thread CHAT_ID
hey-airplay show updated.png --thread CHAT_ID
hey-airplay hide --thread CHAT_ID
hey-airplay off --thread CHAT_ID
```

PNG, JPEG and self-contained SVG are fitted on an opaque white 1920×1080 canvas,
without cropping. Transparency composites onto white. Input is limited to
12 MiB; raster decoding has dimension and allocation limits. SVG image references
cannot read local files. Mermaid and Graphviz use Hey Boss's existing renderer
before reaching this package, avoiding a second diagram implementation.

The local service owns the connections after the CLI exits and updates frames
in place at two frames per second. An update waits for the video queue to accept
its frame; this acknowledgement does not prove a physical display showed it.
SVG updates reuse the loaded font database. It never captures the desktop or sends audio.
Configuration lives in `~/.hey-boss/airplay/threads.json`; the directory is 0700
and configuration/pairing files are 0600. Use CLI commands rather than editing
configuration while the service runs. After a service restart, targets remain
enabled but no old image is replayed; the next `show_media` reconnects. Receiver
loss ends the session; a new image explicitly retries it. `hey-airplay shutdown`
tears down all sessions and stops the service, retaining configuration.

## Protocol choice and compatibility

Research: December 2026. [tvpipe 0.4.1](https://github.com/mitsuhiko/tvpipe)
is pinned with only `airplay` and `h264` features. It supplies mDNS discovery,
HomeKit/SRP pairing, encrypted control and mirroring channels, timing,
keyframe requests, keepalives and teardown, plus a Rust H.264 encoder. Its only
enabled direct dependency is `ring`. SVG/raster rendering uses `resvg` and
`image`. The package uses the public Rust API, with no subprocess media player,
FFmpeg, Python, browser, or macOS screen-mirroring automation.

This is a maintained but young library, not a claim of universal AirPlay support.
Its [protocol specification](https://github.com/mitsuhiko/tvpipe/blob/main/docs/airplay-mirroring.md)
and fake-receiver tests cover current Apple TVs and several smart-TV behaviors.
The Apache-2.0 implementation supports authenticated HAP mirroring. The optional
LGPL FairPlay feature is disabled; receivers requiring legacy FairPlay fail
explicitly. Home-only access restrictions are not bypassed. Discovery currently
uses IPv4 multicast; guest-network isolation can prevent it from finding TVs.

Alternatives researched:

| Implementation | Decision |
| --- | --- |
| [airplay2-rs](https://github.com/lmcgartland/airplay2-rs) | Audio-focused, unstable high-level API, broader dependencies and GPL licensing. |
| [pyatv](https://github.com/postlund/pyatv) | Useful protocol reference; not Rust and its streaming API does not provide diagram mirroring. |
| [Luch](https://github.com/Luch-stream/luch-linux/blob/main/docs/airplay.md) | Independent confirmation of modern still-frame mirroring; a whole streaming application rather than a small library. |
| [Legacy `/photo`](https://nto.github.io/AirPlay.html#photos) | Insufficient for current Apple TVs: the local tvOS 26.6.1 receiver does not advertise Photo and rejects unauthenticated requests. |

No proprietary protocol is reimplemented here. Cryptography and receiver quirks
stay in the pinned upstream library. License notices are in `LICENSES/`.

## Tests

```sh
cargo test -p hey-airplay
cargo test --manifest-path assets/conversation-native/Cargo.toml airplay
bash tools/airplay_receiver_checks.sh /path/to/built/hey-boss
```

Local tests cover rendering, default-off behavior, per-thread isolation, receiver
ownership, target switching, configuration persistence, malformed IPC, duplicate
service startup and shutdown. Upstream AirPlay tests exercise pairing proofs,
encrypted frames, fake receiver disconnects/stalls, keyframe recovery, timing
fallbacks and teardown. These are protocol tests, not proof that a physical TV
actually displayed an image.

The receiver check runs on macOS with Bonjour (`dns-sd`), FFmpeg and Ruby. It
copies the pinned tvpipe source into a temporary directory under the checkout
and compiles its test-only receiver there, without modifying the dependency or
adding runtime dependencies. The release CLI discovers the simulator through
Bonjour, authenticates using its legacy raw profile, and sends encrypted video.
FFmpeg independently decodes the captured frames to verify red/blue image updates.
The native `show_media` tool also runs through the supplied Hey Boss CLI and
real AirPlay service; only its ordinary screen acknowledgement is simulated.
It checks connection reuse, a one-minute hold, receiver loss, failed updates,
reconnection, hide/teardown, restart without replay, and stopping despite a failed
configuration write. The fixture is **not** a physical Apple TV or proof of HAP
mirroring compatibility; upstream SRP/HAP tests cover that authentication protocol.

Validation on December 29, 2026: twelve package tests, six media-tool scenarios,
the existing Mermaid/Graphviz media test, and 105 upstream AirPlay tests passed.
The three upstream hardware tests were skipped. Live discovery matched Bonjour
and rejected an audio-only speaker; an AppleTV5,3 on tvOS 26.6.1 required pairing.
Physical-TV image display, updates and teardown remain unverified pending pairing.

For a physical receiver: discover, pair, enable a dedicated test thread, send a
PNG and two different SVG diagrams, leave the second visible for at least a
minute, hide, show again, then turn off. Check that another disabled thread never
changes the TV. Repeat after receiver sleep/network loss and service restart.
Verify the picture and stop behavior on the receiver itself.
