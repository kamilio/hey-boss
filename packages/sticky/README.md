# Sticky

A native floating Mac note with Liquid Glass on macOS 26. **Hyper+N**
(Control+Command+Option+Shift+N) shows or hides
all notes without switching away from your current app. Sticky starts at login.

One **Daily Focus** note is created by default. The first Markdown H1 becomes
the window title; the rest renders as the document. Drag the header to move,
resize from the bottom-right corner, and click **×** to hide. The note floats
above other windows like the dictation pill. Reading never takes
keyboard focus, and stays out of Command-Tab and the Dock. Clicking a link opens
its destination app. Closing or hiding never deletes text. Positions and sizes persist
separately for each display. Disconnecting a display uses the laptop position;
reconnecting restores the preferred display. New positions start near the top-right.

Click the **Edit** pencil or run `sticky edit` to edit the rendered document inside
the note. Headings, bold, italic, strikethrough, lists, and tables stay formatted
while you type. Links show their labels; **⌘K** edits the text and destination in
a small popup. **⌘click** opens a link. Notes remain Markdown files.
Changes save automatically after a brief typing pause. **Escape** or **⌘W**
saves immediately and returns to the rendered note. Hiding or quitting also saves.
There is no Save button or saving indicator. Editing is the only action that
activates Sticky; undo history survives leaving and reentering editing mode.

The **Format** menu lists shortcuts. **⌘Z / ⇧⌘Z** undo/redo; **⌘B** bold,
**⌘I** italic, **⇧⌘X** strikethrough, **⌘E** inline code, **⌘K** link,
**⇧⌘H** heading, **⇧⌘8 / ⇧⌘7** bulleted/numbered list, **⇧⌘L** checklist,
**⌘Return** (also **⇧⌘U**) check/uncheck, and **⇧⌘9** quote. **⌘1–6** sets
heading levels. Click a task box to toggle it; Return continues a list and Tab
indents an item. Formatting acts on the selection or where you are typing.

```sh
packages/sticky/install.sh
sticky set daily-focus.md
sticky set - < daily-focus.md
sticky show
sticky edit
sticky preview daily-focus.md --output preview.png
sticky export --output focus.png --appearance dark
sticky new another-note.md
sticky list
sticky --help
```

`set` replaces the default `focus` note; `--id` selects another note. `new`
returns the new ID. Updates refuse to replace a note while it is being edited.
Notes are private UTF-8 Markdown files under
`~/Library/Application Support/Sticky/Notes/`. Use `sticky set` for live updates;
`sticky get` returns the saved source. The CLI uses a user-only local socket.
No account, network service, or AI prompt is involved.

Daily versions are kept in the private `Notes/history.sqlite3` database under the
same Sticky folder. The `note_versions` table stores `note_id`, `day` (`YYYY-MM-DD`,
local time), and `markdown`. Each save updates that day's version; older days are
retained indefinitely. Days without saves create no extra rows. On the first update,
an existing note is also preserved under its last-modified day.

Markdown includes lists, task lists, tables, quotes, code, images, footnotes,
and clickable links. Mermaid fences render charts and diagrams from a bundled
renderer, offline. Raw HTML displays as text. Remote images load from their URLs;
links open in the default app. Relative links and local images are not supported;
use absolute links and HTTPS image URLs.

`preview` renders a file without changing saved notes; `export` renders a saved
note. Both produce a 2× PNG using the same WebKit renderer and typography as the
window, wait for images/charts, and report failures with a nonzero exit code.
PNG exports have a stable warm glass backing, transparent rounded corners, and
the complete document, without capturing desktop content. The live window uses
native Liquid Glass. `--width` accepts 300–1200 points; maximum export height is
8192 content points. macOS with a logged-in desktop session is required.

Build requires Swift 6.2+, Rust, and Node/npm. Rust handles Markdown parsing;
AppKit owns windows, persistence, global shortcuts, and PNG export. The bundled
ProseMirror editor runs locally in WebKit, is prepared before editing opens, and
keeps its document and undo history between sessions. Opening and closing without
changes preserves the original Markdown exactly; edits preserve untouched blocks.
Metadata and footnote/reference definitions stay as source blocks so editing prose
does not discard them. No remote scripts or editor services are used.
Build output is local to this package. Installation only updates Sticky.

```sh
cargo test --manifest-path packages/sticky/renderer/Cargo.toml
# After build.sh has built the Rust library and diagram bundle:
(cd packages/sticky && swift test)
(cd packages/sticky/web && npm test)
packages/sticky/test-integration.sh
```
