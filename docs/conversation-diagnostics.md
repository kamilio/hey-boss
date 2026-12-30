# Local iPhone diagnostics

```text
iPhone → HTTPS :4785 /diagnostics → state/conversation-web/diagnostics/iphone.jsonl
```

The existing private-network HTTPS listener accepts `POST /diagnostics` without the tunnel or daemon. Send the enrolled device's `Authorization: Bearer …` and an `Origin` matching the backend HTTPS origin or configured bridge's HTTPS website origin (including its port). Pairing cookies alone are insufficient; revoked tokens fail immediately. Host must match the listener's configured host and port. No CORS permissions are added.

Send one JSON object, at most 4096 bytes:

- Required: `session` (hyphenated UUID), `build` (numeric dot-separated components, ≤32 bytes), `stage`, `time_ms` and `elapsed_ms` (unsigned 64-bit integers).
- Stages: `connect`, `websocket_open`, `websocket_receive`, `websocket_send`, `websocket_complete`, `wireguard_ready`, `request_start`, `request_complete`, `request_failed`, `network_changed`, `close`.
- Optional: `error_domain`, `underlying_domain` (the fixed domain list below), `error_code`, `underlying_code` (signed 64-bit integers), `status` (unsigned 16-bit integer), `route` (`wifi`, `cellular`, `wired`, `other`, `unavailable`).

Unknown fields and unsafe values reject the entire event. Never send messages, URLs, headers, tokens, keys, SSIDs, or request/response contents. Accepted events gain `received_at_ms` and `source: "ios"`; HTTP headers are never recorded.

Responses: `204` accepted, `400` invalid event, `403` unauthorized, `413` too large or missing Content-Length, `429` rate limited. The whole collector accepts up to 600 events per minute. Files use mode `0600`, the diagnostics directory `0700`. Rotation before exceeding 5 MiB retains only `iphone.jsonl` and `iphone.previous.jsonl`; other diagnostics files are untouched.

Allowed error domains: `NSURLErrorDomain`, `NSPOSIXErrorDomain`, `NSOSStatusErrorDomain`, `NSCocoaErrorDomain`, `kCFErrorDomainCFNetwork`, `kCFErrorDomainSystemConfiguration`, `kCFErrorDomainNetDB`, `kCFErrorDomainMach`, `HeyConversation.ConversationError`. Omit unrecognized domains; custom strings reject the event.
