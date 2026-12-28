# Hey Conversation for iPhone

A native SwiftUI voice app for the existing Mac conversations. Native audio,
Keychain sign-in, durable text outbox, and the shared Rust WireGuard core.

```text
iPhone ── HTTPS on Wi-Fi ─────────────────────── Mac
   └──── WireGuard over WSS ── bridge ── router ──┘
```

## Install and renew

Requires Xcode, Rust (`rustup`), and the `aarch64-apple-ios` and
`aarch64-apple-ios-sim` targets. The checked-in Xcode project is ready to open;
`brew install xcodegen` is needed only when editing `project.yml`.

1. Add your Apple account in Xcode → Settings → Accounts.
2. Connect your iPhone, trust this Mac, and enable Settings → Privacy & Security → Developer Mode.
3. Find its ID with `xcrun devicectl list devices`. Find your Team ID in Xcode’s signing settings.
4. Run `./install.sh DEVICE_ID APPLE_TEAM_ID`. Trust the developer in Settings → General → VPN & Device Management if prompted.

With a free Personal Team, repeat the install about every 7 days. Keep the same
team and bundle ID; install over the app to retain sign-in and drafts. A paid
Apple developer account normally permits longer development provisioning.

## Connect

Run `hey-boss chat web --copy-link` on the Mac and paste the link into the app.
Use the website’s trusted Wi-Fi certificate: install its certificate profile on
the iPhone, then enable it under Settings → General → About → Certificate Trust
Settings. The app never bypasses certificate verification.

Remote access uses the same `hey-boss chat web --tunnel-config` enrollment as the
website. Configure the Mac’s real WireGuard router and WSS bridge first; the app
then enrolls its own key. No system VPN entitlement or VPN app is needed.
Voice continues in the background; a call or disconnected headset ends capture.

## Local checks

`./check.sh` builds the simulator app, runs protocol and UI checks, and records
the flows. It uses an isolated HTTPS fixture and an actual WireGuard test peer.
Review its screenshots and sample the recording at 3 fps. Physical-device
microphone quality, Bluetooth routing, lock-screen audio, and signing still
need a connected iPhone.
