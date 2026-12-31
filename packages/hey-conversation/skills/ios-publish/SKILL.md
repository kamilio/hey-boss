---
name: ios-publish
description: Sign iOS apps locally with the saved Flarestore certificate and publish install links while preserving separate app identities.
---

The saved `ios/flarestore/iphone-signing` secret contains reusable signing credentials. [Flarestore documents unlimited apps per certificate](https://flarestore.app/faq/) on the registered device. Do not request a new certificate for every app or assume that an explicit provisioning-profile identifier means every app must replace Hey Conversation.

Give each separate app its own stable `CFBundleIdentifier`, matching CodeDirectory identifier, and profile-authorized keychain group. Keep those identities for updates. Reusing another app's bundle ID can replace it. The existing Hey Conversation script uses `zsign -b` for its own identity. Do not copy that rewrite into another app's publisher. For the saved Flarestore workflow, retain the profile-authorized `application-identifier` entitlement while preserving the new app's bundle ID. Do not alter the Apple-signed profile or invent entitlements. Changed identities may lose push notifications and shared logins.

Use the app's publisher. The separate-app example is `/Users/kjopek/Workspace/personal-podcasts/native/PersonalPodcasts/publish.sh`. It signs locally, verifies the archived bundle ID, signature, certificate membership, expiry and entitlements, then publishes to Modal. These checks do not prove physical installation. Verify installation, launch and coexistence on the registered iPhone before claiming those work. Provider guidance is not a general rule for every Apple provisioning profile.

Delete signing scratch before deployment. Upload only the signed IPA and install-page files, never private keys or passwords. Use the user's requested HTTPS host, including Modal. Verify the hosted manifest, IPA hash and download. Disable automatic source-directory uploads.

For Hey Conversation itself, run `packages/hey-conversation/publish.sh` from current main. Its local Wi-Fi hosting requires the Mac awake, the iPhone on the same Wi-Fi and the local certificate trusted. After installation, use `hey-boss chat web --pair-app` and share only the one-time pairing link. Existing pairing survives updates.
