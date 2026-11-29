# hey-code

Native macOS conversation components. SwiftUI composes the window; AppKit owns the project outline, selectable transcript text, and reusable rows. Rust owns the SQLite catalog, full-text search, and history paging. There is no web implementation or webview.

The package exports `HeyCodeWindow`, `HeyCodeWorkspace`, `ProjectSidebar`, `ProjectSelector`, `CommandPalette`, `ModelPicker`, `ConversationView`, and `SubagentList`. The `hey-code` executable opens an indexed database; `--fixture` explicitly supplies a synthetic host for local checks.

Typography follows T3's macOS system-font stack: 14-point primary text, 12-point secondary labels, and 11-point hints. Control and provider icons are cached native PDF templates, including T3's send arrow, with 16-point sidebar controls and aligned project/conversation labels. Upstream notices are in `LUCIDE-LICENSE` and `T3-LICENSE`.

Project icons use a host-supplied `iconPath`, a local repository icon, then a stable colored monogram. They appear in the sidebar, selected-project button, project selector, and Cmd+K project results. Absolute and project-relative image paths work, including native SVG, PNG, ICO, and ICNS. Discovery follows T3's ordered file candidates, including Next.js `app/icon` files, `assets/icon` and `assets/logo`, and Mac `AppIcon.icns`. Previously supported favicon locations remain as fallbacks, followed by `web/favicon.png`. Discovery does not parse source files or `t3.json`, or query an external favicon service.

Assistant text uses native Markdown blocks with 10.4-point paragraph gaps, tighter list spacing, and preserved code whitespace. Rendering stays cached within the retained transcript window. The native split view keeps the sidebar width while the window resizes; selection and hover use rounded, subtle fills in both appearances.

User messages align to the transcript's right edge, shrink to fit short replies, and wrap at 80% of its width. Their 12-point padding and 16-point corners follow T3. CoreText measures intrinsic width once per visible excerpt and reuses it during resizing; offscreen rows retain estimated heights.

The sidebar Search field searches titles, project metadata, and saved message text, including subagents. Results load 80 at a time and respect the selected project. Surrounding whitespace is ignored without rewriting the input; padding edits preserve loaded pages, selection, and scroll position, and whitespace-only input keeps the project list visible. Up/Down wraps through results; choosing one clears search, restores the catalog, and focuses the chat input. Input-method composition keeps arrows, Return, and Escape in the native editor, and survives unrelated view updates. Escape or the clear button restores the browsed project list and its scroll position. The open chat keeps its fill when another result is highlighted, and search rows omit the catalog's light-mode selection border. Typing does not reload project groups; current-chat highlighting updates only visible rows.

Pointer movement highlights search results without moving typing focus or scrolling; arrows continue from that result. Rows appearing beneath a stationary pointer do not change the keyboard target. Settled-chat project icons use 40% opacity and grayscale until hovered, highlighted, or current. Grayscale thumbnails share the bounded icon cache and are prepared off the UI executor; changing highlight only switches the visible icon.

The project button opens a 288-point native panel below its left edge, with a four-point gap and no arrow. It follows the window and flips or shifts at screen edges. Return, Space, or Up/Down opens search; Escape and keyboard selection restore button focus, while an outside click focuses the clicked input. Switching scope preserves the active chat, draft, and thread-search query. Search ignores surrounding spaces, arrows wrap through results, and composition keeps Return, arrows, and Escape. Project and Cmd+K search preserve unfinished text and the caret as results arrive; refocusing an active input leaves its composition intact. Failed searches or pages retry inside the bounded list. Project search resets on reopening; Cmd+K remains available inside the panel.

Cmd+K opens commands and search across the complete saved history, including message bodies and subagents. Cmd+N opens its project-choice submenu when multiple projects exist; a single project starts directly. The submenu pins the current project, loads 80 projects per page, and searches the full catalog. Up/Down wraps, Return chooses, and empty Backspace returns to commands. Escape ends composition before closing, preserving the draft. Cmd+Shift+N uses the active chat's project, or the first global project if no chat is open. The toolbar uses an explicit project filter directly; Shift-click uses the active chat. Nonempty searches debounce for 100 ms and reject stale results.

Opening a conversation by click, Return in the sidebar, or a search result focuses its editable input. New threads are ready to type into. Sidebar arrows move focus through projects and chats without opening them. Right expands a project or enters its children; Left collapses it or focuses the parent. Home/End reach the first/last visible row. Return/Space toggles a header or opens a chat. The active chat keeps its fill while keyboard focus has a separate ring. Background updates preserve focused row IDs, scroll position, and composer selection.

The native composer uses T3's 22.75-point line boxes, starts with room for two lines, and grows to a 200-point viewport before scrolling internally. Return sends; Shift/Option+Return inserts a line; Cmd+Return uses the alternate Codex follow-up action without changing the preferred action. Holding Return or Cmd+Return sends at most once. Input-method composition keeps Return for confirming candidates. The primary button stops an active run when the draft is empty and sends when there is text. A requested Stop stays to the right of Send while you type, keeps its square icon, and enables retry after ten seconds without confirmation. Confirmed completion briefly ignores mouse submits for 500 ms while Return stays available. Drafts and undo stay isolated between conversations. Shift+Cmd+M opens model search; Shift+Cmd+E focuses reasoning effort in the same popup. Attachments and voice controls are not connected yet.

The input keeps the same text origin after clearing a long draft, and two lines fit before it grows. Home/End move to the current visual line's boundaries; Shift extends selection while preserving its original anchor, including when direction reverses. Plain Up from an empty input recalls user prompts from the loaded conversation page; Up/Down browse at the first/last visual line, and Down past the newest restores empty text. Adjacent duplicate prompts and empty prompts are skipped. Editing ends recall mode. Truncated prompts load their full text only when selected; messages beyond the full-text limit are not inserted partially. The primary action uses T3's send, steer, and queue icons, with a subdued disabled surface and hover/pressed feedback. Reduce Motion disables its hover scaling.

Native colors follow T3's default light/dark canvas, text, message, and input surfaces. The input has a light-mode shadow and a subtle dark-mode highlight. Its glass color is precomposited over the canvas, avoiding live background blur; the shadow belongs only to the rounded shape. Appearance changes update existing message layers without replacing rows or text selections.

With an empty selection, Tab/Shift+Tab indent or outdent a Markdown list item using T3's nesting and ordered-number rules. Shift/Option+Return continues the list, resets new task items to unchecked, and renumbers following ordered siblings. An empty item moves to its parent's level or exits a top-level list. The text and caret undo together. Otherwise, Tab moves from the draft through the combined model/effort control and the primary action; Shift+Tab moves back. Space or Return activates the focused control. Option+Tab inserts a literal tab, and input-method composition keeps its own Tab handling. During a Codex run, holding Command or Control previews the alternate queue/steer action; modifier-click submits it. The host's `conversation.delivery` preference defaults to `steer` and survives chat switches. Keyboard navigation and modifier changes preserve the draft and its selection. Clicking the primary action returns focus to the input.

The model popup places reasoning effort beside the searchable model list. Model and effort choices apply without closing it. A successful model selection moves focus to its effort options unless you have resumed searching; Right enters that column and Left returns to search. Escape returns to the draft; clicking outside keeps focus on the clicked control. Models without reasoning options keep the search field focused. Model search trims whitespace, matches words across names, providers, and identifiers, and ranks exact names before partial or fuzzy matches while preserving catalog order for ties. In the effort pane, a letter cycles through matching options without applying them; Return or Space applies the highlighted option.

Project and subagent pickers support Up/Down and Return while searching. In all three pickers, Return on “More” loads the next page and selects its first new result without opening it. Navigation during loading keeps the newer selection. Keyboard selection scrolls into view; hovering does not request a scroll, and pending searches cannot open results from the previous query.

The sidebar uses 32-point project headers with trailing native disclosures, 36-point conversations, one-point row gaps, and eight-point spacing between projects. Icons start 18 points from the window edge; project and conversation titles align at 44. Clicking a project title toggles its group. Selection uses T3's white light surface and translucent dark surface, with borders only in light appearance.

The project picker follows T3's compact 288-point dropdown: search first, 32-point rows, 16-point icons, and a selected-icon badge. It shrinks for short results; large lists scroll. Paths and environments remain searchable and appear in native tooltips and accessibility hints. Command and subagent pickers retain their 12-point detail lines.

The project picker pins the current project above the unfiltered catalog, even when it is beyond the first page. Rust fetches that one project by its indexed ID; catalog paging keeps its original cursor and excludes the pinned duplicate. Search results still contain only matches.

Pending project searches preserve the displayed rows until their results arrive. Each completed query resets the native list's row-height cache; paging within that query reuses the list and its visible rows. The search field keeps focus throughout.

Sidebar paging rows are native buttons with accessibility press actions. With the outline focused, Return or Space loads the selected paging row; Down continues into the newly loaded conversations without changing the open chat during paging.

Tool and reasoning rows use native disclosure buttons. Space toggles a focused disclosure; expanded output keeps its collapse control. Visible cells update in place, preserving keyboard focus and the reader's position during live updates.

```sh
packages/hey-code/build.sh
packages/hey-code/.build/debug/hey-code --database /absolute/path/history.db
```

Use `--fixture /absolute/path/new-fixture.db --screenshots /absolute/path/output` to capture the native window and selector in light/dark appearances. Captures rasterize the app’s own AppKit window frame; no desktop capture permission or browser is involved.
The fixture also creates a sibling `.db.icons` directory with example custom and favicon images; remove it with the disposable database.

## Host integration

Open the store with `try await HistoryStore(path: path)`, create `NavigationModel` and `ConversationModel`, then pass the models to `HeyCodeWindow`. Set `conversation.actions` to the orchestrator’s send, stop, goal, and new-thread handlers. Each action receives the exact conversation/project ID. Send delivery is `send`, `steer`, or `queue`; Claude active replies queue. Controls do not start providers themselves.

Stop callbacks request interruption; returning from the callback is only acknowledgement. Publish an inactive thread status and call `conversation.refreshLatest()` to confirm completion. Retries can overlap a delayed callback, so hosts should make interruption idempotent; older callbacks cannot clear a newer request or overwrite its error. The current thread metadata does not carry a run ID, so hosts must publish the inactive transition before starting a replacement run in the same conversation.

Drafts save per conversation in SQLite, with input coalesced for 250 ms on the store actor. Hosts must await `conversation.flushDrafts()` before shutdown; the standalone app does this and cancels normal exit if saving fails. Failed saves retain the text for retry. Successful sends clear only the draft revision they sent, preserving edits made during the request.

Supply the host's available `ChatModel` entries through `conversation.models` and set `actions.configureModel(threadID, modelID, effort)`. That handler configures the provider for the next request and persists `model` and `effort` before returning; `nil` effort means the provider default. The picker stays within the conversation's provider. Unsupported efforts reset to default when changing models. Sending is disabled during pending model changes; failed changes preserve the previous selection and draft. Settings refresh reads only metadata. Without a handler/catalog, the composer displays the recorded model without editable controls.

`ProjectSidebar` reports new-chat intent with an optional project ID: project rows, filtered toolbar actions, and the new-thread picker supply an exact ID; current-project shortcuts supply `nil`. Pass the displayed conversation's project as `currentProjectID` to mark it in the picker. `NavigationModel.createThread(projectID:using:)` prioritizes an explicit ID, then the selected conversation's project (including subagents), and finally the first global project. Successful creation refreshes the loaded target group without discarding browsed project pages; it supersedes any older pending thread-page request. Duplicate creation is blocked while pending; stale project resolution cannot call the host, and a late result does not replace newer navigation.

`HistoryStore.write` accepts native JSON-shaped `projects`, `threads`, and `messages` arrays. Projects have `id/title/path/environment`; threads have `id/projectId/title/provider/status/updatedAt`, optional `goal`, and optional `parentId` for subagents. Messages have `threadId/id/kind/text/status`; kinds are `user`, `assistant`, `tool`, or `reasoning`. Writes are transactional and message IDs are idempotent per thread. Stream by updating the same message ID, then call `conversation.refreshLatest()`. Refresh navigation only when its metadata changes.

Hey Boss can set an icon through a project write such as `{"id":"core","title":"Orchestrator","iconPath":"branding/icon.svg"}`. Omitted `iconPath` preserves the saved choice; `null` restores automatic discovery. Imports preserve it. Refresh navigation after changing it, including `navigation.refresh(project: navigation.selectedProject)` when a project is selected. Paths refer to files available on the Mac displaying the UI; hosts with remote repositories can supply a local cached icon.

`drafts` writes contain `threadId/text`; an empty string deletes the saved draft. Read with `{"op":"draft","threadId":"…"}`. Drafts do not enter search indexes, change activity order, or become transcript messages.

On existing projects, omitted `path` and `environment` are preserved; on existing threads, omitted `status`, `updatedAt`, `goal`, `parentId`, `model`, and `effort` are preserved. Explicit values replace them, including empty project strings, `idle`, timestamp `0`, or `null` for goal/parent/model/effort. A goal or model edit therefore keeps the execution state and sidebar activity order. Changing a thread's provider clears any omitted model/effort so the old provider's settings cannot carry over.

Rust’s C ABI is four functions (`hc_open`, `hc_call`, `hc_free`, `hc_close`), serialized by the Swift actor. It owns every allocation it returns. Errors cross the boundary as JSON, never as panics. The host still owns provider execution, approvals, and automatic goal continuation.

## Saved Codex and Claude conversations

The build also produces a Rust importer. Pass specific files or provider session directories; source files stay read-only. Repeat the command to index newly appended records.

```sh
packages/hey-code/.build/rust/release/hey-code-import /absolute/path/history.db codex "$HOME/.codex/sessions"
packages/hey-code/.build/rust/release/hey-code-import /absolute/path/history.db claude "$HOME/.claude/projects"
packages/hey-code/.build/debug/hey-code --database /absolute/path/history.db
```

The importer groups sessions by working directory and keeps subagent transcripts separate. It reads public messages, tools, and reasoning; encrypted reasoning and binary attachments are not copied. Saved logs do not prove live execution, so imported sessions start idle. Existing host-owned status and goals survive imports.

Newly read Codex turn-context records and Claude assistant records supply their model and effort. The importer publishes the latest settings once per batch and ignores forwarded child/synthetic model metadata. An explicit host model/effort write takes ownership of both settings, preventing later imports from undoing the user's choice. Existing indexed files gain this metadata when new records arrive; unchanged logs are not rescanned by the schema migration.

Hosts can import one bounded batch through `HistoryStore.call(["op": "import", "provider": "codex", "path": sourcePath], as: ImportProgress.self)`. Continue while `hasMore`, yielding between calls, then refresh the affected conversation/navigation. Each batch processes at most 128 records and stops after 8 MiB; a single record may reach 16 MiB. Cursor and messages commit together. Incomplete trailing records wait for a later append, unchanged files require no transcript reads, and native message IDs prevent replay duplicates. Malformed/oversized records roll back their batch with an explicit error.

Logs must be append-only. Detected truncation, replacement, or changes at the saved cursor are rejected without deleting indexed history; import replacement logs into a new database. The cursor check is bounded, not a full-file integrity scan. Importing alone does not connect sending, execution, or background file watching.

## Performance boundaries

- Indexed sequence cursors page through history without loading or skipping prior transcript text. A covering SQLite index stores each excerpt with its row metadata, so paging never reads the full bodies of large tool outputs. Existing databases build it transactionally on opening; it adds up to 8,192 cached characters per message on disk.
- Queries return 80 rows by default, with a hard maximum of 200. Swift retains at most 160 transcript rows.
- Transcript pages carry an 8,192-character excerpt per item. Full text stays in SQLite; the core’s `item` operation retrieves up to 1 MiB for a focused detail view. The current UI marks excerpts explicitly.
- Project and conversation lists load in pages. AppKit reuses visible cells. Transcripts never enter navigation state.
- Cancelled tasks waiting for the store actor are rejected before Rust executes their requests, so obsolete searches do not delay the current query. Navigation keeps its previous results and can retry silently. Already-running queries and transactions finish normally.
- Icon discovery and decoding run on a separate serial actor. Images are reduced to 48 pixels, files are limited to 2 MiB, and the cache retains at most 512 successes or misses. New rows read cached thumbnails immediately, avoiding a monogram flash; a short lock protects only cache access, never file reads or decoding. Repeated requests share cached work; reused rows discard stale results. File changes are rechecked on the next configuration after 60 seconds, while a changed `iconPath` takes effect immediately.
- A project switch updates its scope before disk reads, so delayed searches cannot restore the previous scope. A selected project queries its conversations directly without searching the full project catalog.
- Initial conversation pages publish with their project groups in one update, avoiding a full native outline rebuild after every project query. Additional groups load only when expanded.
- Refreshing or paging a project's conversations reloads only that native outline group. Other projects keep their existing rows and expansion state.
- The sidebar anchors a visible project or conversation by ID while rows above it change, including same-scope refreshes when the row remains loaded. Search has its own native results list; clearing it restores the catalog position. New project scopes start at the top.
- Repeating an unchanged search preserves browsed pages, including while the next page loads or the sidebar mounts again. Hosts use `refresh` when catalog data changes.
- Sidebar search builds its ID-to-row index once when results change. Paging, the native table, and keyboard navigation share that index; arrow presses do not scan or copy the loaded catalog.
- Catalog paging merges repeated project and conversation IDs while retaining their loaded position. Cursors follow the fetched page, so renames or activity changes cannot duplicate rows or stall a page containing only existing items. A refresh reapplies the current sort order.
- Parent metadata fetches two subagent previews. The searchable native subagent picker loads 80 children per page; indexed creation-order cursors stay stable when children change status. AppKit reuses visible rows, and keyboard navigation shares a cached child index instead of scanning loaded pages. Arrows clamp at either end; a stationary pointer cannot replace keyboard selection during scrolling. Nested conversations link back to their parent.
- Swift uses CoreText to measure visible transcript rows and estimates offscreen heights. Text/height caches and expanded-tool state stay within the current history window; deferred measurements preserve the reader’s scroll anchor.
- Live replies follow the bottom, including the end of a message taller than the viewport. Composer and window resizing preserve bottom-following or the reader's older position; a scroll gesture can interrupt a pending layout restoration. Scrolling upward or paging into older history pins the current window while status, goals, subagents, and visible message edits keep updating. “Latest” resumes following. Metadata-only updates do not reload transcript rows, and pending refreshes cannot overwrite a newly selected conversation or an in-flight history page.
- Refreshes send the retained message revisions to Rust. SQLite returns page order and only changed excerpts; Swift reuses the other messages. Both host writes and imported edits advance revisions. Existing databases migrate transactionally without replacing history.
- Store initialization is asynchronous, keeping Rust schema upgrades and SQLite lock waits off the UI executor. Rust queries and decoding run through the serial store actor. Markdown conversion is cached only for the bounded transcript window.
- Search uses SQLite FTS5 across the full catalog, including projects not loaded in the sidebar. Conversation search intersects the title with an exact project token in the index, avoiding global title-match lists for each project. Existing search indexes migrate transactionally. Database files are created with owner-only permissions.
- Cmd+K indexes full message text in Rust without copying bodies into Swift. Existing databases build missing search indexes transactionally; text edits update FTS, while status-only updates leave it alone. Search matches internal row IDs, uses a compact message-owner index, and deduplicates and pages before loading display metadata. Project-scoped full-text search intersects title matches with the exact project token, filters project matches before expanding their chats, and filters deduplicated message owners before merging matches. Activity cursors preserve ordering. Broad message queries still process global matching postings, including when a project is selected. The UI executor remains free, but other operations on that store wait for the query.

The native components have host-controlled replies/goals/subagents. Swift retains only the current, unsaved, and in-flight send drafts; other drafts recover from Rust storage when opened.

## Checks

```sh
cargo test --locked -p hey-code-core
packages/hey-code/build.sh
swift test --package-path packages/hey-code
swift test --package-path packages/hey-code -c release --filter NativePerformanceTests
cargo run --locked --release -p hey-code-core --example benchmark -- "$PWD/out/hey-code-stress.db"
cargo run --locked --release -p hey-code-core --example import_benchmark -- "$PWD/out/hey-code-import-stress"
```

The benchmark requires a new path. It writes a disk-backed fixture with 1,000 projects, 50,000 conversations (10,000 in one project), 10,000 subagents, 100,000 messages in one conversation, and 80 one-MiB tool outputs in another; reports the first query and percentiles over 100 samples including JSON encoding. It covers common, rare, and missing title matches plus global and project-scoped title, project, message, missing, and deep-page queries. The rare scoped message is at the end of the 100,000-message conversation. These are core query measurements, not end-to-end UI frame time; the freshly imported fixture is not a cold OS-cache test. Rust regression tests bound SQLite work when adding 20,000 unrelated title/project matches, and separately evict SQLite's cache to bound file-page reads for large Unicode messages in both paging directions. Remove the fixture after inspecting results.

The import benchmark requires a new directory. It measures importing a 100,000-message JSONL file, repeated unchanged checks, and a one-record append. Remove that fixture directory after inspecting results.

The native performance test opens real AppKit windows with 2,080 saved messages alternating between 8,000-character user text and maximum-length assistant excerpts, then measures 20 streaming updates, resizes, scrolls, and conversation switches. Its `NATIVE_PERFORMANCE` JSON measures layout/display completion, not GPU presentation. Refresh timing includes the 16 ms coalescing delay; the initial measurement includes first-window construction. It also compares full-page and changed-message reads, including Swift decoding, and checks row reuse and text fit. Native regression tests verify paging/resize anchors and the full-text control when a streaming message first exceeds the excerpt limit.

The native catalog test indexes 1,000 projects and 50,000 chats, then measures 20 switches between all projects and one project with the unfiltered project catalog. `NATIVE_CATALOG_PERFORMANCE` includes query and native outline layout/display completion. Model timing includes main-actor scheduling and any interleaved UI work; layout timing covers the remaining display work after refresh returns. It verifies bounded loaded metadata and reuse of visible rows. `NATIVE_SEARCH_PERFORMANCE` measures full-text search through native result layout on the same catalog, with 80 loaded matches.

`NATIVE_SEARCH_KEYBOARD_PERFORMANCE` compares 100 arrow presses near the end of 80 and 10,000 loaded results on that catalog. It measures native key-event dispatch and direct text-field commands separately, then follows each through native layout/display completion, excluding GPU presentation. The direct path isolates search-handler work from AppKit event dispatch. It verifies that typing focus, result revisions, and bounded native row counts stay intact.

`ProjectSelectorPerformanceTests` seeds 12,000 projects and compares 80 versus 10,000 loaded projects. `NATIVE_PROJECT_PICKER_PERFORMANCE` measures 100 direct search-field commands and native layout/display, including a 1 ms render yield and excluding GPU presentation. It pages through 124 batches, checks the pinned current project, jumps 40 rows beyond the viewport, and verifies focus and native row reuse. Project rows use an AppKit table; keyboard navigation and activation use a shared project index instead of scanning the catalog.

`CommandPalettePerformanceTests` seeds 12,000 conversations, pages through 124 batches, and compares 100 direct field commands at 80 and 10,000 loaded results. `NATIVE_COMMAND_PALETTE_PERFORMANCE` includes a 1 ms render yield in command-to-layout timing and excludes GPU presentation. It verifies rapid scrolling, activation, typing focus, and native row reuse. Cmd+K uses AppKit rows and cached project/conversation indices; mixed-result tests cover shared IDs, nonselectable headings, and independent final pages.

`SubagentPerformanceTests` seeds 12,000 children and pages to 10,000 loaded rows. `NATIVE_SUBAGENT_PERFORMANCE` measures 100 native arrow presses at 80 and 10,000 loaded children through layout/display completion, including a 1 ms render yield and excluding GPU presentation. It verifies row reuse, rapid scrolling, pointer/keyboard selection, stale-result rejection, accessibility activation, and input-method composition.

The extended-browsing test loads all 1,000 projects and 50,000 conversation summaries before opening the native window. `NATIVE_BROWSED_CATALOG_PERFORMANCE` measures project updates with 51,000 outline rows and verifies native row reuse, selection, and collapsed groups.

Layout reference: [T3 Code](https://github.com/pingdotgg/t3code). Its MIT notice is retained in [T3-LICENSE](T3-LICENSE).
