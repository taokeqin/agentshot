This is a Blood package (`package.blood` + `.blood` files) implementing `agentshot`, an
agent-first macOS screenshot CLI with deterministic annotations, an interactive frozen-screen
region picker (`pick`), and a menu bar agent with a global hotkey (`menubar`).

Run `blood guide` for syntax/laws, `blood guide std` for typed stdlib signatures, and
`blood guide list` for all topics. Run `blood check`, `blood test`, and `blood lint` after edits
(auto-sync disk; should pass before any change is considered done).

Architecture:
- `src/main.blood`: argument dispatch, command handlers, JSON stdout, exit codes.
- `src/parse.blood`: pure parsers/filters/annotation lists; keep it free of macOS calls so it is
  unit-testable.
- `src/model.blood`: stable JSON wire structs (`@derive(std.Json)`) and error/exit mapping.
- `src/mac.blood`: `extern service Mac` declarations, raw `@repr(C)` structs, and wrappers around
  opaque image handles (`std.ffi.MutPtr<()>`). Extern functions returning pointers MUST return
  `Option<std.ffi.MutPtr<()>>`; a bare pointer return traps on NULL in Blood.
- `src/mac/agentshot_mac.m`: Objective-C bridge (AppKit, CoreGraphics, CoreText, ImageIO,
  ScreenCaptureKit, Carbon). Raw struct layouts MUST stay byte-for-byte identical to the
  `@repr(C)` structs in `src/mac.blood`. Also contains the AppKit picker overlay, the annotation
  editor, and the menu bar / Carbon global hotkey controller.
- `src/agentshot_tests.blood`: pure tests; macOS capture/annotation is exercised by running the
  binary (see README).

Image/annotation pipeline:
- Capture and `annotate` produce an opaque `shot_image` handle (CGImage + lazily created RGBA
  bitmap context). Annotations are applied in memory, then `shot_image_deliver` encodes PNG once
  for the file and/or clipboard. Always `defer free_image(handle)`.
- Annotation coordinates are IMAGE PIXELS with a top-left origin by default (or transformed via
  `--annotate-space screen/points` before applying), matching capture width/height.
- Deterministic order in `apply_annotations`: boxes, arrows, text, redactions LAST. Redactions are
  opaque solid (`--redact-style solid`) or opaque decorative patterns (`stripes`/`dots`) derived
  from `--redact-color`; every pixel in the pixel-aligned rect is overwritten with opaque colors,
  no underlying pixels are read, and redaction must never be blurred/mosaicked or drawn under
  other annotations. CLI defaults remain solid black; the interactive editor defaults to Stripes
  with the current palette color and exposes a Pattern cycle button.
- Colors/line widths: accent red (255,59,47), box stroke 4 px, arrow stroke 6 px, text default 32 px.

Interactive UI invariants (learned the hard way):
- `pick` freezes the display with `shot_capture_display_frozen`, shows a borderless overlay at
  `NSScreenSaverWindowLevel`, and runs a MANUAL event loop (`nextEventMatchingMask:` +
  `sendEvent:`) until `AgentshotPickerView.finished` is set. Do NOT use `runModalForWindow:`: it
  resets the window level to `NSModalPanelWindowLevel` (8), below the menu bar, so clicking the
  menu bar or Dock escapes the overlay.
- Do NOT call `[window close]` on the overlay under ARC: AppKit releases a closed NSWindow and the
  local strong reference over-releases on scope exit (SIGSEGV after the picker returns). Use
  `orderOut:` only and let ARC release the window/view.
- Picker supports two gestures: (1) drag >=3pt selects a region from the frozen image; release
  crops it and enters `shot_edit_annotations`; (2) a click without dragging picks the topmost
  normal window (layer 0, front-to-back from CGWindowList, display-local rects in
  `candidateWindows`) under the pointer. Hover (`mouseMoved` tracking area) highlights the
  candidate and draws `App — Title`. Window selection captures fresh via
  `shot_capture_window_image` (not a crop of the frozen display), fills `shot_pick_result`
  `target_kind=1/window_id/app/title`, and runs the same annotator. Esc in either stage returns
  `cancelled` (exit 6) and writes no output. Region coordinates are top-left image pixels;
  `target` is global screen points. `shot_pick_result` / `PickOutcome` layouts must stay in sync.
- The annotation editor (`AgentshotAnnotatorView`) previews shapes in the same grouped order as
  `apply_annotations` (box -> arrow -> text -> redact) and applies them through the same
  `shot_image_*` C functions on save, so preview and output agree. Undo removes the last created
  shape across all kinds.
- The editor has a clickable toolbar (Select / Box / Arrow / Redact / Text | Undo / Save /
  Cancel) drawn at the BOTTOM of the screen by `drawToolbar` and hit-tested at the top of
  `AgentshotAnnotatorView mouseDown:` BEFORE image drawing. Bottom placement keeps it clear of
  the MacBook notch/camera and menu bar; the picker hint is also bottom-centered and the editor
  keeps a 44pt top safe margin for the image. `toolbarButtons` computes label widths and rects;
  keep its layout in sync with hit-testing and cursor rects. Keyboard shortcuts remain optional.
- `Select` (`AgentshotToolSelect=4`, shortcut V): click selects the topmost shape by visual
  stacking (redact > text > arrow > box, later-created above earlier), drag moves it in image
  pixels clamped to the image; selected highlight is view-only and never exported. Handles are
  hit BEFORE shape selection: Box/Redact 4 corner handles 0=TL,1=TR,2=BL,3=BR resize anchored at
  the opposite corner (min 4px, clamped to image); Arrow handles 10=tail(p1),11=head(p2) drag one
  endpoint to rotate/scale (other endpoint fixed, clamped to image); Text has no resize handles.
  `handleAtViewPoint` and `drawSelectionHighlight` must keep matching handle positions. Delete
  removes the selected shape. Cursor rects use `pointingHandCursor` over the image in Select
  mode, `crosshairCursor` for draw tools / while resizing, and `closedHandCursor` while dragging
  a selected shape; invalidate cursor rects on tool/selection changes.
- Undo is snapshot-based: `historyStack` stores deep-cloned shape arrays (`cloneShape` /
  `snapshotShapes`) pushed by `recordUndoSnapshot` before create/delete/move/resize/recolor/
  pattern-cycle/text-edit mutations; `undoLast` restores a fresh clone and clears selection.
  For drag/resize, push only on the first actual delta via `gestureSnapshotRecorded`. No redo.
- Colors: `AgentshotShape.colorRGB` (default 0xFF3B30) is used by box/arrow/text preview and by
  the internal `shot_image_*_rgb` drawing helpers; redact ignores color. The bottom palette
  (`colorSwatches`: 7 colors) sets `currentColorRGB` for new shapes and recolors the selected
  non-redact shape. Choosing a color while `editingText` is active must NOT commit the input: for
  new text it just changes `currentColorRGB` (applied on commit), for existing text it recolors
  `editingTextShape` immediately and keeps typing. Exported `shot_image_box/arrow/text` wrappers
  stay fixed at the red accent for the non-interactive CLI; editor calls the `_rgb` helpers.
  Text is solid color fill only (no outline, regular system font weight) in both preview and
  export: `shot_image_text_rgb` uses kCGTextFill with the chosen RGB, and preview draws with
  NSForegroundColorAttributeName only. Earlier outline/two-pass code was intentionally removed.
- Save button label: `AgentshotAnnotatorView.saveCopies` switches the toolbar title between
  `Save` and `Save & Copy`. `shot_pick_region(..., int32_t save_copies)` forwards it from Blood's
  `want_clipboard`; menubar passes 1. In both cases the actual clipboard copy is still done by
  `shot_image_deliver` flags in Blood (pick) or `deliverHandle:` (menubar).
- Double-click a text shape in Select mode opens `beginEditingExistingText:`: it pre-fills
  `textBuffer`, remembers `editingTextShape` (preview hides that shape while editing), and on
  Enter updates the existing shape's text; Esc (`cancelTextEditing`) restores without changes.
- Text input is a custom in-view single-line editor conforming to `NSTextInputClient`,
  NOT NSTextField. Reason: inside the picker's manual event loop when NSApp is already running
  (menubar path), NSTextField's field editor misbehaves; a custom view works in both CLI and
  menubar paths. In editing mode `keyDown` routes events through `interpretKeyEvents:` so the
  system input context handles standard layouts and IME composition: `insertText:` appends to
  `textBuffer`, `setMarkedText:` stores `markedText` (previewed with orange/yellow underline),
  `unmarkText` / commit flushes marked text. When `markedText` is empty, Return/Enter commits,
  Esc cancels and Delete/forward-delete removes a composed character directly in `keyDown`
  (do not depend on the input context synthesizing `doCommandBySelector:` in the manual event
  loop); with active marked text those keys route through `interpretKeyEvents:` so the IME can
  select/convert/cancel composition, and `doCommandBySelector:` is the fallback mapping. Cmd+V
  paste is handled before interpretKeyEvents. `firstRectForCharacterRange:` returns the caret rect in screen coordinates
  for candidate-window placement. Text editing shows an inline pill at the anchor and a hint
  line under the toolbar.
- ScreenCaptureKit semaphore waits use `shot_wait_semaphore` with a 10s timeout; never restore
  unbounded `DISPATCH_TIME_FOREVER` waits.
- The Carbon `kEventHotKeyPressed` callback must `dispatch_async` to the main queue before
  starting `captureRegion:`, and `captureRegion:` guards against re-entry with `capturing`.
- Menu bar items save timestamped PNGs into `--dir` (default `~/Pictures/agentshot`), copy the PNG
  to the clipboard, and update `Reveal Last Screenshot`.

Agent ergonomics:
- `capture` accepts `--window-title`, `--frontmost-window`, and `--app` (alone => frontmost window
  of that app; with target => filter). Window queries scan `windows()` front-to-back and take the
  first on-screen layer-0 window (positive size/alpha) matching case-insensitive substrings.
- `--annotate-space screen` transforms annotation coords/font from global screen points into
  output pixels via `transform_annotations` using target origin and image/target size (or
  `image_info(handle)`); `annotate --annotate-space points --scale N` uses image-relative points.
  `--font-size` is pixels by default (32); points in screen/points space (default 16pt). Target
  x/y/width/height in capture JSON are global points; output width/height are pixels.
- `--color RRGGBB|#RRGGBB` (default FF3B30) colors box/arrow/text for CLI via exported
  `shot_image_*_color` functions. Redaction uses `--redact-style` (solid/stripes/dots) and
  `--redact-color` via exported `shot_image_redact_ex`; `shot_image_redact` stays the solid-black
  convenience wrapper. Preview `drawRedactionInRect` uses the same `shot_redact_palette` formulas.
  Editor palette also recolors redactions; Pattern button cycles styles for new/selected redacts.
- `shot_image_meta_get` exposes image width/height/scale to Blood (`image_info`).
- `agentshot help --json` returns `HelpResponse` (commands, targets, annotation options,
  coordinate spaces, exit codes, notes, examples); keep it in sync with parser/HELP docs.

Conventions:
- stdout is always exactly one JSON object for data commands; never log to stdout.
- Keep exit codes stable: 0 ok, 2 usage, 3 permission_denied, 4 not_found, 5 capture_failed,
  6 cancelled, 1 internal.
- Geometry in `displays`/`windows`/`--rect` is points, top-left origin; capture `width`/`height` and
  all annotation coordinates are pixels.
- Preserve the stable JSON field names; only add fields in a backward-compatible way.
- No interactive prompts in data commands; `doctor --request` is the only opt-in system prompt.
- Build: `blood build agentshot.main -o agentshot`. Binary at repo root is gitignored.
- Platform: currently macOS 15.2+ Apple Silicon (arm64) only (AppKit/ScreenCaptureKit/Carbon +
  Blood's prebuilt macOS arm64 toolchain). Keep this limitation accurate in README/help.
- Agent discovery: `install-skill` writes the bundled `SKILL_MD` constant (frontmatter `name:
  agentshot`) to agent skill directories. Default `--target auto` uses existing standard roots
  (`~/.agents/skills`, `~/.claude/skills`, `~/.codex/skills`, `~/.config/opencode/skills`) and
  falls back to `~/.agents/skills`; explicit targets: `all`, `agents`, `claude`, `codex`,
  `opencode`; `--dir PATH` writes `PATH/SKILL.md` directly and cannot combine with `--target`.
  Re-running reports `installed` / `updated` / `unchanged` JSON. Keep `SKILL_MD`, `HELP`, and
  `help_response` in sync when CLI behavior changes.
- CI/CD: `.github/workflows/ci.yml` runs Blood check/test/lint/build on `macos-15` (arm64) for
  `main` and PRs; `.github/workflows/release.yml` triggers on `v*` tags, validates the tag equals
  `package.blood` version and `src/model.blood` `VERSION_TRIPLE`, builds, packages
  `agentshot-macos-arm64.tar.gz` + `SHA256SUMS.txt`, and publishes a GitHub Release with
  `install.sh` using `GITHUB_TOKEN` (`contents: write`). Blood toolchain pinned to 0.0.22 via
  Blood's install.sh in both workflows.
- `install.sh` is a POSIX curl installer: checks Darwin/arm64/macOS 15.2+, downloads the asset
  and `SHA256SUMS.txt` from `/releases/latest/download` or pinned `/releases/download/vX.Y.Z`,
  verifies SHA-256 and archive members, installs atomically to `${AGENTSHOT_INSTALL_DIR:-$HOME/.local/bin}`,
  and runs `agentshot version` as a smoke check. Keep asset name `agentshot-macos-arm64.tar.gz`
  stable and update version examples in both READMEs when cutting releases.
