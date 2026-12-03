# Focused artifact and Markdown editor

Desktop **Edit** opens a native macOS writing window. **Edit in browser** remains in the document’s More actions menu. The web reader refreshes after native saves without replacing a browser draft.

On **Skills**, **Edit** opens the native editor; **Edit in browser** keeps editing on the page. Native autosave and browser **Save & sync everywhere** replace the skill's Codex, Agents, Claude and saved-library copies across the fleet. The native editor retries unavailable machines and keeps unsent text through restarts. It reports **Synced everywhere** only after the destinations acknowledge the save. Timestamped previous copies remain under `~/.hey-boss/skill-backups` on each destination, including overwritten changes and renamed folders. Copy a previous Markdown file into the editor to restore it and sync it again.

`hey-boss artifact open` opens the library; `open --new` starts a note; `edit ID` opens an artifact; `open --file notes.md` edits a local UTF-8 Markdown or HTML file (`.html` and `.htm` work too). Artifact commands with text capture revision guards automatically.

The library opens to a responsive gallery with document excerpts and updated dates. Choose a project above search, open a card, or start with **New document**. **All documents** returns to the gallery and refreshes it; search matches titles and document text. **Load more documents** reaches older pages. Project switching preserves the current document’s draft and keeps new documents in the selected project.

The editor starts in focus mode with a native Liquid Glass window toolbar, an editable document name, and a writing surface that follows the window width. Window size is remembered. The app appears in the Dock and ⌘Tab; ⌘` cycles document windows. The library uses a system sidebar; outline, formatting, and reading controls stay in the toolbar. ⌘P opens the library, ⌘⇧F toggles focus, and ⌘E switches writing/reading. ⌘N creates a note, ⌘O opens Markdown, ⌘⇧S exports a copy, and ⌘W closes. Standard selection, clipboard, undo/redo and Find shortcuts use AppKit. The Format menu lists bold (⌘B), italic (⌘I), links (⌘K), code (⌘⇧C), headings (⌘1–6), lists and tasks.

⌘K opens a native link popup with text and URL fields; placing the caret inside a link lets you edit or remove it. Return confirms and Escape cancels. Drop image files into the editor or paste copied images with ⌘V. Imports run in the background and insert at the drop position even while you type. Artifacts store images as attachments; local Markdown keeps a sibling `.assets` folder. Images render in Read view. Each image must fit within 10 MiB; TIFF and HEIC images are converted to PNG.

⌘⇧X toggles strikethrough (`~~text~~`) and shows the strike while editing. ⌘⇧L turns selected lines into a checklist. Tab indents bullets, numbered items and checklists by two spaces; Shift+Tab removes one indentation level. Both work on selected lines. Click a checkbox in Edit or Read view, or use ⌘Return on the item, to check or uncheck it. Return continues a checklist with an unchecked item; Return on an empty item ends the list. Completion supports undo and saves automatically.

Changes save automatically after a brief typing pause and when the window loses focus or closes. The editor journals pending text and a stable request ID before sending a revision-checked write through the Rust artifact API. Closed notes continue syncing; unsent drafts reopen after an app restart. A conflicting external edit is preserved: export a copy or reload the saved version. Reload keeps the old draft in the private recovery directory.

Artifact Markdown is limited to 1 MiB; local files support 64 MiB. Editing uses one native text storage with noncontiguous layout and visible-range syntax coloring. Preview parsing runs off the UI thread through the shared Rust Markdown renderer.

Read mode uses the shared HTML renderer when a document contains HTML. Complete
HTML pages and `html render` blocks expand to their content height without a
nested scrollbar. Find, local images and Markdown checkboxes remain available;
the editing surface and saved source stay native. See [HTML support](artifacts.md).
