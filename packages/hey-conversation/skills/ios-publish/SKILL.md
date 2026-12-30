---
name: ios-publish
description: Build and sign Hey Conversation locally, then serve its iPhone install page through Hey Boss Wi-Fi HTTPS.
---

Run `packages/hey-conversation/publish.sh` from a clean checkout of current main. It retrieves the saved certificate from Hey Boss secrets, signs locally with minimal entitlements, and prints the local install link. The Mac must stay awake and the iPhone must be on its Wi-Fi with the Hey Boss Wi-Fi certificate trusted. Never upload signing credentials or use an external signer or host.
