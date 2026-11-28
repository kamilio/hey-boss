# hey-code

Native macOS conversation components. SwiftUI composes the window; AppKit owns the project outline, selectable transcript text, and reusable rows. Rust owns the SQLite catalog, full-text search, and history paging. There is no web implementation or webview.

The package exports `HeyCodeWindow`, `HeyCodeWorkspace`, `ProjectSidebar`, `ProjectSelector`, and `ConversationView`. The `hey-code` executable opens an indexed database; `--fixture` explicitly supplies a synthetic host for local checks.

```sh
packages/hey-code/build.sh
packages/hey-code/.build/debug/hey-code --database /absolute/path/history.db
```

Use `--fixture /absolute/path/new-fixture.db --screenshots /absolute/path/output` to capture the native window and selector in light/dark appearances. Captures rasterize the app’s own AppKit window frame; no desktop capture permission or browser is involved.

## Host integration

Create a `HistoryStore`, `NavigationModel`, and `ConversationModel`, then pass the models to `HeyCodeWindow`. Set `conversation.actions` to the orchestrator’s send, stop, goal, and new-thread handlers. Each action receives the exact conversation/project ID. Send delivery is `send`, `steer`, or `queue`; Claude active replies queue. Controls do not start providers themselves.

`HistoryStore.write` accepts native JSON-shaped `projects`, `threads`, and `messages` arrays. Projects have `id/title/path/environment`; threads have `id/projectId/title/provider/status/updatedAt`, optional `goal`, and optional `parentId` for subagents. Messages have `threadId/id/kind/text/status`; kinds are `user`, `assistant`, `tool`, or `reasoning`. Writes are transactional and message IDs are idempotent per thread. Stream by updating the same message ID, then call `conversation.refreshLatest()`. Refresh navigation only when its metadata changes.

Rust’s C ABI is four functions (`hc_open`, `hc_call`, `hc_free`, `hc_close`), serialized by the Swift actor. It owns every allocation it returns. Errors cross the boundary as JSON, never as panics. The host still owns provider execution, importing native session files, approvals, and automatic goal continuation.

## Performance boundaries

- Indexed sequence cursors page through history without loading or skipping prior transcript text.
- Queries return 80 rows by default, with a hard maximum of 200. Swift retains at most 160 transcript rows.
- Transcript pages carry an 8,192-character excerpt per item. Full text stays in SQLite; the core’s `item` operation retrieves up to 1 MiB for a focused detail view. The current UI marks excerpts explicitly.
- Project and conversation lists load in pages. AppKit reuses visible cells. Transcripts never enter navigation state.
- Rust queries and decoding run through a serial actor off the main UI actor. Markdown conversion is cached only for the bounded transcript window.
- Search uses SQLite FTS5; database files are created with owner-only permissions.

The first native version has host-controlled replies/goals/subagents and preserves drafts across conversation switches. Draft persistence across app restarts and raw provider-file ingestion are not connected yet.

## Checks

```sh
cargo test --locked -p hey-code-core
packages/hey-code/build.sh
swift test --package-path packages/hey-code
cargo run --locked --release -p hey-code-core --example benchmark -- "$PWD/out/hey-code-stress.db"
```

The benchmark requires a new path. It writes a disk-backed fixture with 1,000 projects, 50,000 conversations, and 100,000 messages in one conversation; reports 100 warm-query samples including JSON encoding. It measures core query latency, not end-to-end UI frame time. Remove the fixture after inspecting results.

Layout reference: [T3 Code](https://github.com/pingdotgg/t3code). Its MIT notice is retained in [T3-LICENSE](T3-LICENSE).
