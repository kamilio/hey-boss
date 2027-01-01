# Hey Conversation for iPhone

A native SwiftUI voice app for the existing Mac conversations. Native audio,
Keychain sign-in, durable text outbox, and the shared Rust WireGuard core.

```text
iPhone ── trusted LAN HTTPS ───────── private Conversations service
   └──── Rust WireGuard UDP → home VPN ────────┘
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

## Local OTA install

Run `./publish.sh` on the Mac to build, sign, and print an iPhone install link.
Install `zsign` with `brew install zsign`. The script retrieves the certificate
ZIP from Hey Boss secrets (`ios/flarestore/iphone-signing`) and signs locally.
Only the application identity, team identity, and one app-specific Keychain group
are included; publishing rejects any added entitlement. Signing files are
extracted privately and removed on exit. Nothing is uploaded to a signing service.

```text
./publish.sh → build → sign locally → Hey Boss Wi-Fi HTTPS → iPhone
```

The signed app is `.build/HeyConversation-signed.ipa`; the latest link is in
`.build/install-url`. It uses the existing `hey-boss chat web --install` service.
Keep the Mac awake and the iPhone on the same Wi-Fi. Safari and the iOS installer
must trust the existing Hey Boss Wi-Fi certificate: install its `.cer` file, then
enable it in Settings → General → About → Certificate Trust Settings.
Open the link in Safari on the registered iPhone (iOS 18+), install, then pair below.
`./package.sh` builds only the unsigned `.build/HeyConversation.ipa`.

Switching signing teams can require reinstalling and pairing again; send or copy
unsent drafts first. For later updates, rebuild and sign with the same identity
and bundle ID, then install over the app. Certificates expire and can be revoked.
The IPA contains no pairing credentials.
The purchased certificate still belongs to its provider's Apple team; local
signing does not give us ownership of that team or prevent certificate revocation.

## Connect

Run `hey-boss chat web --pair-app` on your Mac and open the returned link on the
iPhone. Tap Open Hey Conversation. The eight-character code works once and expires
after ten minutes; the app exchanges it directly with the Mac for its profile.
The link pins the Mac's certificate, with hostname and expiry checks still enforced.
The iPhone's private key stays in Keychain. A valid profile is saved before the
first connection, so retries and app updates do not require pairing again. After
the first successful exchange, the app also accepts just a fresh code.

Use Settings → Update connection when the server address changes. Updating the
same Mac keeps drafts and queued message IDs. Recent transcript and unsent text
remain available after an offline relaunch. Earlier messages are available online;
reading history keeps the latest offline transcript intact.

If the Mac reports that this device identity was revoked, touch and hold the
connection screen's title and choose Create new pairing identity, then create a
fresh pairing link on your Mac. This keeps drafts and queued messages on the iPhone.

HTTPS and WSS validate the certificate supplied by your Mac or a public CA. The
private backend certificate is also verified inside Rust. No system VPN or
device-wide routing is installed; only Conversations traffic enters
the tunnel. Public IP literals are rejected in bridge and LAN URLs, including
saved profiles, without discarding drafts or the local identity. No home router
web ports need exposure. The native app uses the existing VPN's UDP port when
`router.json` includes `"vpn":{"interface":"wghome","endpoint":"udp://vpn-host:59347"}`.
Use a separate WireGuard interface from the browser bridge and allow its peers
to reach the Mac's Conversations HTTPS port, including the return route or SNAT.
Enrollment preserves existing VPN peers and assigns each phone its own address.
Browser profiles continue using the WSS bridge.

Existing native pairings learn and verify the VPN settings automatically on
their next successful connection at home; open the updated app there once before
leaving. New app pairings include them immediately. The app prefers trusted LAN
HTTPS, uses the Rust tunnel away from home, and closes it when LAN returns.
Both paths verify the Mac's HTTPS certificate. Offline launch shows saved chats
and keeps queued text until connectivity returns, without pairing again.

Voice continues in the background; a call or disconnected headset ends capture.

## Local checks

`./check.sh` requires `ffmpeg`, builds the simulator app, and runs protocol and UI
checks against an isolated HTTPS fixture and an actual WireGuard test peer.
It retains XCTest screenshots and videos with 3 fps contact sheets in `.build/review`.
The denied-microphone check runs last; microphone access is restored on exit. Physical-device
microphone quality, Bluetooth routing, lock-screen audio, and signing still
need a connected iPhone.
