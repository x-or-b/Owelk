# PDF annotations

## Use

- Select text to show icons beside the selection endpoint: Highlight, Comment, Gloss and Ask AI. Hover for descriptions. The toolbar stays inside the reader and does not shift PDF layout.
- Highlight offers Blue, Yellow, Green, Pink and Purple. Line geometry follows the selection; marking the same character range again changes its color without duplicating the highlight or removing its comment.
- Comment opens an explicit Save/Cancel editor, preserving the original quote separately. Click a comment marker to reopen it. Unsaved changes require confirmation before discarding.
- Right-click the page or selected text for actions about that spot: Copy, Select All on Page, Add Comment, Highlight, AI (Gloss, Ask) and Mark Region. Paper-wide actions (Find, Print, Export, Mark as Read, Paper Details) are in the toolbar ⋯. Menus are as wide as their longest label.
- The 32px PDF toolbar centers zoom controls. On the right: annotation tools in the order Draw, Highlight (the two inks, each with its color bar), Comment, Text Box (writing), Image (inserting), Region (marking a figure, table or equation), then Notes, then ⋯ (Find, Print, Export, Mark as Read, Paper Details). Panes narrower than 600px move the annotation tools into ⋯. AI is in the AI panel, the selection icons and the right-click menu, not the toolbar.
- Highlight and Draw have separate colors, shown as a bar under each icon and remembered across restarts. Click the icon to use the current color (with a selection, Highlight applies it at once); right-click it to pick another color. Right-clicking a tool always shows its options. Comments and text boxes use the highlight color.
- Region marks a figure, table or equation: drag around it. It is kept at once as an outline in its ink; the nearest `Figure N`/`Table N` caption is stored with it (search finds it). Words inside stay selectable: a region is picked up, moved and resized by its edge, and its comment is written from a double click on the edge or right-click → Edit / Comment…. Right-click → Ask AI about This Region attaches its picture to the AI conversation. Upgrading turns old Captures into annotations: text excerpts into highlights, regions into region annotations (their notes become comments), web clips into notes with their picture.
- For page comments, text boxes and images, activate a tool then click or drag on the page. Images are copied into app storage; position and size can be edited as page percentages. Image editing applies only to app-added images, not embedded PDF content. Draw by dragging; Esc leaves the active tool.
- Right-click an existing annotation to edit its comment/text, replace an added image, change color or remove it. Drawing geometry cannot yet be reshaped. Color is chosen by right-clicking Highlight or Draw, or from an existing annotation's context menu.
- Change Color opens beside the clicked annotation, clamped inside the reader, even after text selection has cleared. The pointer is an I-beam over selectable text and an arrow in blank page space; placement modes and the AI region keep their crosshair.
- Home/Cmd+K Everything search includes highlighted quotes, comments and text-box contents (up to 20 matching annotations). Results verify the original file before navigating. The Notes filter finds annotations and notes together.

## Storage and safety

- Original PDFs are never modified. The local SQLite `highlights` table stores annotation kind, color, body, normalized rectangles, drawing points and image reference alongside source URL, SHA-256, page and quoted text. Existing databases receive additive columns with defaults.
- Saving selected text re-extracts and verifies its quote. Page annotations verify the reader's source fingerprint before saving. Loading verifies the current source off the UI thread; changed/missing PDFs do not receive stale annotations. Same-file relinking updates annotation paths transactionally.
- Added images are copied as PNG (at most 2048 pixels per side); decoding is limited to 25 megapixels. Comments/text are limited to 10,000 characters and strokes to 5,000 points. Replaced image assets are retained locally; automatic pruning is not implemented.
- HEIC/HEIF is accepted, including uppercase extensions. macOS uses ImageIO for bounded, orientation-aware decoding in both asynchronous previews and saved PNGs. On Windows/Linux, HEIC requires an installed Qt-compatible decoder; otherwise a conversion message is shown. Original image files are kept unchanged.
- Removal is soft deletion. An annotation trash UI remains future work.

## The Annotations list

- The Document panel's Annotations view lists every mark on the paper (pen, highlights, comments, text boxes, pictures, regions), by page or by kind; the choice is remembered. Above it are the notes about the paper (notes linking to it or its annotations) with + for a new one beside the paper and Unlink from This Paper. The toolbar's Annotations button opens and closes this view.
- A note is linked to a selection (its quote is shown with the ink) or to a spot on the page (+, then click the page). While the list is open, adding a comment or clicking a comment marker on the page writes it in the list instead of a dialog. Cmd+Return saves, Esc cancels, leaving the field saves. Another paper in front drops a half-written note.
- Hovering an entry outlines its place on the page; clicking scrolls there. While reading, the list follows the current page. Right-click an entry for Go to, Edit, Copy Text and Delete.
- They are the same annotations as on the page: search, export (Markdown, annotated PDF), print markers and undo all include them.

## AI reading guide

- **Reading Guide** (a new chat's button in the AI panel, or the command palette's *AI: Reading Guide for This Paper*) asks for an overview of the paper, the background it assumes and the order to read it in, with marks for its key passages and a short note of the big picture. Asking in any chat about one paper to highlight, mark or annotate it does the same.
- The marks come as a card under the answer: each with its page, its kind of passage (Claim yellow, Term blue, Method purple, Result green) and a comment. The AI chooses how each shows, as it helps: a highlight on the words (the usual one), a comment outlining the words, a short label in the margin beside them (a text box in dark ink; a comment when neither margin has room), or a whole figure or table outlined by its label ("Figure 3", found the way the Figures tab finds it). Pictures and pen strokes are not something it makes. Settings › AI › Reading guide: Detailed (about one mark a page, at least 8 and at most 30, through every section, comments that explain terms) or Concise (about one mark every three pages, 5 to 12, one-sentence comments). Click a row to see the place on the page; untick the ones not wanted. Nothing is on the paper before **Add to Paper**.
- Add keeps the ticked marks as highlights with comments, together: one Cmd+Z (or the card's **Remove**) takes them all off, and redo or undo brings them back. A mark is kept only where its whole quote is found exactly once on its page (or the page before or after); spacing, case, punctuation, line-end hyphens and ligatures do not matter. Marks over a passage already marked are skipped, so the reader's own highlights never change color. The card says which were not found or already marked.
- Each AI mark remembers the answer it came from (`ai_origin` "thread/message", schema 23). The card reads its state from the paper, so a chat opened later or on another computer shows the marks as added. The Annotations list tags them **AI** and, on a paper the AI marked, can show All, Mine or AI; right-click → Delete All Marks from This Guide.
- **Ask AI about This** (right-click a highlight or comment, on the page or in the list) attaches its words and comment to a question. A guide's mark goes to the chat that made it, which has the guide; if that chat is gone or in the Trash, to the open chat or a new one.
- A comment's card (pointer on its marker) and the Annotations list draw a comment with math (`$...$`) as Markdown, keeping its line breaks; one without math shows exactly as written. The AI writes math in its comments that way.
- The whole paper is sent when it fits what the chosen AI reads at once (Claude: about 1.8 million characters; OpenAI, ChatGPT and Codex: about 600,000; Ollama: 30,000, less the conversation so far). A paper longer than that keeps its leading pages, so its last pages may get no marks.

## Undo and redo

- Cmd+Z / Cmd+Shift+Z (Ctrl+Z / Ctrl+Y or Ctrl+Shift+Z on Linux and Windows) undo and redo, per paper, the last changes of this session: new highlights, drawings, comments, text boxes and images, color and note edits, moves and resizes, and removals. A focused text field keeps its own text undo.
- Annotations are never erased by undo: they are soft-deleted, so redo brings back the same annotation.

## Printing

- Print (⋯ or the command palette) first asks which annotations to print: all, none, or any of Highlights, Pen, Comments, Text and Pictures (only the kinds this paper has; the choice is remembered). A paper without any goes straight on. Regions are never printed. Leaving out Comments also leaves out the markers of highlight notes.
- Then the native dialog opens and the PDF prints with the chosen annotations. When no printer is set up, Qt cannot show the macOS print panel, so Owelk asks where to save a printable PDF instead (same pages and annotations). Rendering is page-by-page in a worker; cancellation and source fingerprint checks are supported. Finish/cancel printing before closing the app.
- Output is rasterized at the printer resolution, capped at 300 dpi; for editable annotations use Export Annotated PDF. Comments print as markers, not their full note text. Choose a different output file when saving as PDF; the app rejects the original source path and its symlink aliases.
- Offscreen tests cover the print dialog (or, without a printer, the save dialog: cancel, save all pages, refuse the original), plus the annotation compositor. Native macOS dialogs and actual printer output still require manual testing. PDF source switches refresh fingerprint verification even when loading completes synchronously. Already-open print dialogs, unavailable source verification and an outdated non-widget app now have distinct messages; fully quit and reopen the rebuilt app before testing.

## Checks

Automated targeted checks: colored annotation persistence, comments preserving source quotes, text-box edits, image copying, drawings, invalid geometry/color rejection, search, source verification/relinking, unchanged original bytes, print compositing, selection toolbar position, context-menu Copy, comment editing, zoom/reopen/removal and the existing excerpt workflow.

Manual checklist:

1. Select several lines near each viewport edge. Check nearby icons, tooltips, five colors and right-click Copy.
2. Save a selected-text comment, reopen its marker, edit/cancel, then restart the app and verify preservation.
3. Add a text box, image and drawing. Zoom and split the same PDF; check alignment, right-click editing/color/removal, and image replacement/size fields.
4. Narrow a split: check centered zoom and overflow tools. Verify dark inactive panel labels and centered empty-outline text.
5. Open Print, turn some annotation kinds off, Continue, cancel once, then print a small page range or save to a new PDF. Check placement and the documented marker-only comments. Never use the source PDF as the output target.
