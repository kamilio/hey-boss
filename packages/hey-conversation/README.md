# Hey Conversation for iPhone

A native SwiftUI voice app for the existing Mac conversations. Native audio,
Keychain sign-in, durable text outbox, and the shared Rust WireGuard core.

```text
iPhone ── trusted LAN HTTPS ───────── private Conversations service
   └──── Rust WireGuard over relay WSS ────────┘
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

## FlareStore

Run `./publish.sh` on the Mac to build, sign, and print an iPhone install link.
It uses FlareStore's [signing API](https://flarestore.app/pages/api.html) and the
certificate ZIP saved in Hey Boss secrets as `ios/flarestore/iphone-signing`.
No browser or connected phone is needed to publish. Signing files are extracted
privately and removed on exit; FlareStore receives them to sign the app.

```text
./publish.sh → build IPA → retrieve secret → sign → iPhone install link
```

The signed app is `.build/HeyConversation-signed.ipa`; the latest link is in
`.build/flarestore-install-url`. Open it in Safari on the registered iPhone
(iOS 18+), install, enable Developer Mode if prompted, then pair below.
`./package.sh` builds only the unsigned `.build/HeyConversation.ipa`.

Switching signing teams can require reinstalling and pairing again; send or copy
unsent drafts first. For later updates, rebuild and sign with the same identity
and bundle ID, then install over the app. Certificates expire and can be revoked.
The IPA contains no pairing credentials.

## Connect

Copy the pairing command from the app, run it on your Mac, then paste the returned
connection profile into the app. The iPhone generates its own WireGuard identity;
its private key stays in Keychain. The app verifies the authenticated conversation
through Rust TLS before saving the profile.

Use Settings → Update connection when the relay address changes. Updating the
same Mac keeps drafts and queued message IDs. Recent transcript and unsent text
remain available after an offline relaunch. Earlier messages are available online;
reading history keeps the latest offline transcript intact.

If the Mac reports that this device identity was revoked, touch and hold
Copy pairing command and choose Create new pairing identity, then run the new
command on your Mac. This keeps drafts and queued messages on the iPhone.

The HTTPS site and outbound relay WSS use a publicly trusted certificate. The
private backend certificate is verified inside Rust. No system VPN, certificate
profile, or device-wide routing is installed; only Conversations traffic enters
the tunnel. Public IP literals are rejected in bridge and LAN URLs, including
saved profiles, without discarding drafts or the local identity. No home router
ports need exposure. Omit `local_url` until trusted private DNS is available;
then the app prefers LAN while reachable and closes the tunnel on return.

Voice continues in the background; a call or disconnected headset ends capture.

## Local checks

`./check.sh` requires `ffmpeg`, builds the simulator app, and runs protocol and UI
checks against an isolated HTTPS fixture and an actual WireGuard test peer.
It retains XCTest screenshots and videos with 3 fps contact sheets in `.build/review`.
The denied-microphone check runs last; microphone access is restored on exit. Physical-device
microphone quality, Bluetooth routing, lock-screen audio, and signing still
need a connected iPhone.
