# agentshot

English | [简体中文](README.zh-CN.md)

An **agent-first macOS screenshot CLI** written in [Blood](https://github.com/anomalyco/blood), with system capabilities provided by a thin Objective-C / ScreenCaptureKit bridge.

Design goal: non-interactive by default. Every command outputs one JSON object with stable exit codes, an absolute path, pixel dimensions, scale, and SHA-256, so an agent can go from **enumerate → select precisely → capture → annotate/redact → verify** in one flow.

## Samples

The interactive annotation editor (`agentshot pick`, demoed on the [anomalyco/blood](https://github.com/anomalyco/blood) page):

![agentshot annotation editor](assets/sample-editor.png)

Exported result: colored Box / Arrow / Text annotations plus the three opaque Redact styles Solid / Stripes / Dots:

![agentshot annotated output](assets/sample-output.png)

## Installation

Currently **macOS 15.2+ on Apple Silicon (arm64) only** — the AppKit / ScreenCaptureKit / Carbon bridge and Blood's pre-built macOS toolchain are arm64-only; Linux and Windows are not supported.

Install the latest pre-built binary with curl:

```sh
curl -fsSL https://raw.githubusercontent.com/taokeqin/agentshot/main/install.sh | sh
```

Pin a release version or choose an install directory:

```sh
curl -fsSL https://raw.githubusercontent.com/taokeqin/agentshot/main/install.sh | sh -s -- --version 0.4.0
curl -fsSL https://raw.githubusercontent.com/taokeqin/agentshot/main/install.sh | sh -s -- --dir "$HOME/.local/bin"
```

`install.sh` downloads `agentshot-macos-arm64.tar.gz` and `SHA256SUMS.txt` from GitHub Releases, verifies SHA-256, installs to `~/.local/bin/agentshot` by default, and checks that the binary runs. Add `~/.local/bin` to `PATH` if needed, then run `agentshot doctor --json` and grant Screen Recording permission to the terminal/app hosting the agent.

Pre-built archives, checksums, and release notes are on the [Releases](https://github.com/taokeqin/agentshot/releases) page. Every `v*` tag runs `.github/workflows/release.yml` on `macos-15` (arm64) to check, test, lint, build, package, and publish the binary; `.github/workflows/ci.yml` runs the same checks on `main` and pull requests.

## Agent Discovery (Skill)

`agentshot` ships with a bundled agent `SKILL.md`. Coding agents discover installed skills from their skills directory; install it into the standard agent locations with:

```sh
agentshot install-skill --target all --json
```

The default `--target auto` installs into every existing standard skill root (`~/.agents/skills`, `~/.claude/skills`, `~/.codex/skills`, `~/.config/opencode/skills`) and falls back to `~/.agents/skills` when none exist. Use `--target agents|claude|codex|opencode` for one location, or `--dir PATH` to write `SKILL.md` directly into `PATH`. Re-running the command updates stale copies and reports each target, path, and status (`installed`, `updated`, or `unchanged`) as JSON. Agents can also discover the CLI at runtime through `agentshot help --json` and `agentshot doctor --json`.

Current status: **M0–M3 complete**

- [x] `doctor`: OS, architecture, signing and permission self-check
- [x] `displays`: enumerate displays (points, pixel size, scale, rotation, main display)
- [x] `windows`: enumerate on-screen windows (id, app, title, bounds, layer), with `--app` / `--title` / `--all-layers`
- [x] `capture`: main display / specific display / specific window / screen rect → PNG and/or clipboard, with deterministic annotations
- [x] Annotations: `--redact` (opaque redaction), `--box` (outline), `--arrow` (arrow), `--text` (text)
- [x] `annotate`: apply the same annotations to an existing image
- [x] `pick`: freeze the current display; drag a region or click a window (hover highlights it), then go straight into the annotation editor
- [x] Manual annotation editor: box / arrow / opaque redaction / text, with undo and enlarged preview; annotations are applied on save
- [x] `menubar`: menu bar agent; global hotkey `⌘⇧2` opens the picker; full-screen capture; both paths open the annotation editor and then save PNG / clipboard
- [x] Unified JSON responses and error format, stable exit codes

## Build & Test

Requires macOS 15.2+ (`--rect` relies on `SCScreenshotManager captureImageInRect:`), Blood 0.0.22+, and Xcode Command Line Tools.

```sh
cd ~/Code/opensource/agentshot
blood check
blood test
blood lint
blood build agentshot.main -o agentshot

# Optional: add to PATH
ln -sf "$PWD/agentshot" ~/.local/bin/agentshot
```

## Usage

```sh
agentshot doctor --json                     # permissions, OS version, executable path
agentshot displays --json                   # display list
agentshot windows --json                    # visible windows, front-to-back (layer 0 by default)
agentshot windows --app Safari --json       # case-insensitive substring filter
agentshot windows --title order --json
agentshot windows --all-layers --json       # include menu bar, Dock, and other layers

# Capture targets (choose one; main display by default)
agentshot capture --full --out /tmp/a.png --json
agentshot capture --display 1 --out /tmp/a.png --json
agentshot capture --window 4231 --out /tmp/a.png --json
agentshot capture --window-title "Pricing" --app Chrome --out /tmp/a.png --json
agentshot capture --app Safari --out /tmp/a.png --json          # frontmost window of that app
agentshot capture --frontmost-window --out /tmp/a.png --json
agentshot capture --rect 100,80,900,600 --out /tmp/a.png --json

# Annotate directly in screen coordinates (no manual pixel math; matches points from windows/displays/--rect)
agentshot capture --frontmost-window --out /tmp/a.png --json \
  --annotate-space screen --redact 100,80,200,60 --box 100,220,300,120 \
  --arrow 400,300,700,200 --text 420,230,"Check this" --color "#0A84FF"

# Annotate an existing image with image-relative points (scale = pixels per point)
agentshot annotate /tmp/a.png --annotate-space points --scale 2 \
  --box 10,10,100,40 --color 00A6FF --out /tmp/b.png --json

# Machine-readable command/option schema for agents
agentshot help --json

# Output and extra options
agentshot capture --full --clipboard --json                    # clipboard only
agentshot capture --full --out /tmp/a.png --clipboard --json   # write file and copy to clipboard
agentshot capture --rect 0,0,400,200 --cursor --out /tmp/a.png --json

# Annotate during capture (annotation coordinates are output image pixels)
agentshot capture --window 4231 --out /tmp/a.png --json \
  --redact 40,40,300,80 \
  --box 400,40,300,180 \
  --arrow 80,500,420,400 \
  --text 420,280,"Check order #1024, total" --font-size 30

# Annotate an existing image (input supports any ImageIO-decodable format; output is always PNG)
agentshot annotate /tmp/a.png \
  --redact 600,500,200,100 \
  --text 20,700,"中文标注：请检查" --font-size 40 \
  --out /tmp/b.png --json

agentshot annotate /tmp/a.png --box 10,10,100,100 --clipboard --json

# Interactive picker: freeze screen → drag region or click window → annotation editor → Save / Cancel
agentshot pick --out /tmp/picked.png --json
agentshot pick --display 1 --clipboard --json

# Menu bar agent (foreground process; quit with Ctrl+C or the menu's Quit item)
agentshot menubar --dir ~/Pictures/agentshot

# Install the bundled agent skill for Claude Code / Codex / OpenCode / generic agents
agentshot install-skill --target all --json
```

All commands accept `--json` (a no-op: stdout is always JSON). `help` / `--help` and `version` / `--version` print plain text.

### Interactive Picker `pick`

- Shows the overlay only on the selected display (main display by default); the screen is frozen before interaction, so what you see is what you get.
- **Drag a region**: releasing the mouse opens the annotation editor (see below); a selection smaller than 2×2 points is ignored with a beep.
- **Click a window**: hovering over a normal window highlights its border and shows `App — Title`; clicking captures that window (via ScreenCaptureKit single-window capture, ignoring shadows and capturing only that window's content), then opens the same annotation editor. A click that does not hit a window only beeps and is never treated as a region selection.
- Pressing `Esc` during region selection, or `Esc` in the editor, cancels the whole capture (`error.code = "cancelled"`, exit `6`, no file written).
- The output JSON matches `capture`, except `command` is `"pick"`: for a region selection `target.kind = "rect"` with global points; for a window click `target.kind = "window"` with `window_id` / `app` / `title`. `width`/`height` are the final annotated PNG pixel dimensions.
- The same result can always be produced with non-interactive commands: `agentshot capture --rect X,Y,W,H --out ...` or `agentshot capture --window ID --out ...` (then `annotate`, or pass `--redact` etc. directly).

### Manual Annotation Editor

`pick` and the `Capture Area…` / `Capture Full Screen` entries in `menubar` open a full-screen annotation editor after capture: the screenshot is centered on a dark background (small images at 1:1 pixels, large images scaled proportionally), and all annotations are drawn live in the preview first.

The clickable toolbar sits at the **bottom** of the screen (away from the MacBook camera/notch; the active tool is highlighted red, `Save` is highlighted white, and `Undo` is dimmed when there is nothing to undo):

| Toolbar button | Shortcut (optional) | Action |
|---|---|---|
| `Select` | `V` | Select/move tool (hand cursor): click an annotation to select it; drag to move; drag the four corner handles of `Box`/`Redact` to resize; drag either endpoint of `Arrow` to rotate/scale; double-click text to edit its wording; `Delete` removes the selected item (text resize is not supported yet) |
| `Box` | `B` | Rectangle outline tool (red 4 px stroke) |
| `Arrow` | `A` | Arrow tool (click-drag: press at the tail, release at the arrowhead) |
| `Redact` | `R` | Opaque redaction tool (defaults to `Stripes` + current color; click the `Pattern: ...` button to cycle Solid / Stripes / Dots; always drawn last) |
| `Text` | `T` | Text tool: click to place → type one line of text → `Enter` adds it |
| `Undo` | `⌫` / `Delete` / `⌘Z` | Undo the previous action (snapshot-based: create, delete, move, resize, rotate, recolor, pattern change, and text edits are all undoable; no Redo) |
| `Save` / `Save & Copy` | `Enter` / keypad `Enter` | Save the final PNG with all annotations. In the menu bar flow and with `pick --clipboard`, the button reads `Save & Copy`: write the file and copy it to the clipboard |
| `Cancel` | `Esc` | Cancel the whole capture without writing a file |

- **Color selection**: above the toolbar is a `Color` palette (red / orange / yellow / green / blue / purple / white; the active color has a white ring). New `Box`, `Arrow`, and `Text` annotations use the current color; selecting an existing annotation (including text) and clicking a swatch recolors it directly; clicking a swatch while typing does not interrupt input, but immediately changes the final color of the text being typed; `Redact` also accepts palette colors (defaults to Stripes + current color instead of forcing black); when Redact is selected or an existing redaction is selected, a `Pattern: Stripes` button appears to the right of the palette and cycles Solid / Stripes / Dots. Solid fills with a flat color; Stripes/Dots derive a dark base + accent pattern from the selected color; all three styles overwrite every pixel opaquely and never read the underlying image, and blur/mosaic are intentionally not offered. Text is **solid color with no outline** (system regular weight), and the preview matches the exported PNG.
- **Editing text content**: in `Select` mode, double-click existing text to edit its wording (the input pill is pre-filled with the original text; `Enter` confirms, `Esc` cancels and keeps the original). With text selected, the hint line below shows this action.
- In `Select` mode, the mouse pointer over the image is a **hand** (closed hand while dragging); other drawing tools use a crosshair.
- A hint line sits above the color palette (by default it prompts you to pick a tool and drag; in `Select` it shows select/drag/recolor hints; while typing it shows `Enter` adds / `Esc` cancels / `⌘V` paste / `⌫` delete).
- The header, color palette, hint, and toolbar are all placed at the bottom of the screen, avoiding the top notch/camera and the system menu bar; the screenshot preview keeps a 44 pt top safe margin.
- Drawn boxes/arrows/redactions are redrawn in the internal grouping order so the **preview and final output match** (`box → arrow → text → redact`).
- Annotation coordinates are converted internally to **image pixels**; saving reuses the exact same C drawing functions as non-interactive `annotate`, so stroke widths, colors, text styling, and redaction semantics are identical.
- Text uses a custom single-line editor inside the view backed by the macOS input context (`NSTextInputClient`): standard keyboard layouts and system input methods (e.g. WeType, Chime Pinyin, system Pinyin/Japanese/Korean, etc.) are supported, and the candidate window follows the caret. Uncommitted composition (marked text) is previewed with a yellow underline in the input pill and enters the text once committed; `⌫` deletes, and `⌘V` pastes arbitrary Unicode. Newlines/multiline, caret movement, and selection are not supported yet.
- **Transformations**: select a `Box`/`Redact` and drag any corner handle to resize (the opposite corner stays anchored, minimum 4 px, clamped to the image); select an `Arrow` and drag either endpoint to rotate or change its length (the arrow direction follows automatically); `Text` can currently only be moved, recolored, or edited by double-click, not resized — delete and re-add it if needed.
- Closing the editor (save or cancel) destroys the window; cropping/mosaic and reopening saved images for editing are not supported yet.

### Menu Bar `menubar`

- Adds an `agentshot` icon to the menu bar and registers the global hotkey `⌘⇧2`. The process keeps running in the foreground until Quit / Ctrl+C.
- Menu items:
  - `Capture Area…   ⌘⇧2`: opens the `pick` overlay; after selecting a region, confirm in the annotation editor with `Save & Copy` to save the PNG and copy it to the clipboard
  - `Capture Full Screen`: captures the main display and opens the annotation editor; `Save & Copy` saves the PNG and copies it to the clipboard
  - `Reveal Last Screenshot`: reveals the most recently saved file in Finder
  - `Quit agentshot`
- Files are saved to `--dir` (default `~/Pictures/agentshot/`) as `agentshot-YYYYMMDD-HHMMSS.png`; collisions within the same second get a `-2` and so on suffix.
- `Capture Area…` also supports dragging a region or clicking a window; after clicking a window, the editor edits that window's capture.
- A successful save plays the system `Tink` sound; failures use `NSBeep` and write the reason to stderr; pressing `Esc` in the editor cancels without an error.
- The screenshot is frozen before entering the editor; the editor never changes screen contents — annotations are only drawn into the output image.
- Requires Screen Recording permission for the host process; when launched from a terminal it reuses the terminal's (or hosting agent app's) permission.

## Annotation Semantics

Annotation options are identical in `capture` and `annotate`, and may be repeated:

| Option | Meaning |
|---|---|
| `--redact X,Y,W,H` | **Opaque** rectangle redaction; style is controlled by `--redact-style` / `--redact-color` (the CLI still defaults to pure black solid for backward compatibility). Blur/mosaic are not offered (blur/pixelation may still be recoverable). Coordinates expand outward to whole pixels so edge pixels are fully opaque too |
| `--box X,Y,W,H` | Red outline rectangle (4 px stroke) |
| `--arrow X1,Y1,X2,Y2` | Red arrow from `(X1,Y1)` pointing at `(X2,Y2)` (6 px stroke + solid arrowhead); endpoints must differ |
| `--text X,Y,TEXT` | Solid color text (default red, system regular weight, **no outline**); `(X,Y)` is the top-left corner of the text bounding box. Content after the second comma is preserved verbatim (may include commas and spaces); newlines are not supported |
| `--font-size N` | Text size in pixels, range `(0, 512]`, default `32` |
| `--redact-style solid\|stripes\|dots` | Redaction style: `solid` (default), `stripes` opaque diagonal stripes, `dots` opaque dots |
| `--redact-color RRGGBB\|#RRGGBB` | Redaction color; CLI default `000000`; stripes/dots derive a dark base + accent color from it |

- Default coordinates are **image pixels** with the origin at the top-left of the image, matching capture's `width`/`height`.
- `capture --annotate-space screen`: annotation coordinates match `windows`/`displays`/`--rect` and use **global screen points**; they are converted to pixels using the target origin and actual `scale` (`--font-size` is also interpreted in points, default 16 pt; the default pixel mode remains 32 px).
- `annotate --annotate-space points --scale N`: coordinates are relative to the top-left of the input image in points; `--scale` is pixels per point (required).
- `--color RRGGBB|#RRGGBB` applies to `box`/`arrow`/`text` (default `FF3B30`); redaction uses the separate `--redact-style` / `--redact-color` flags (CLI default `solid` + `000000`; interactive editor default `stripes` + current color). Text is solid color with no outline.
- `--window-title TEXT` / `--frontmost-window` / `--app TEXT` pick the first matching on-screen layer-0 window in CGWindowList front-to-back order; `--app` can be used alone (frontmost window of that app) or combined with `--window-title` as a filter.
- Every capture response's `target` now includes `x`/`y`/`width`/`height` (global screen points), which can be converted directly with `scale`; output `width`/`height` remain image pixels.
- Rendering order is fixed: `--box` → `--arrow` → `--text` → `--redact`. **Redaction is always drawn last** and cannot be covered or exposed by any other annotation.
- `annotate` requires at least one annotation option; the input is read-only and never modified; the output path may equal the input path (atomic write).
- Stroke widths and the font are currently fixed; `--text` uses the system font with CJK fallback. In the interactive editor, Box/Arrow/Text colors are selectable; text is solid color with no outline.

## Output Format

Successful `capture` (with annotations, an additional `annotations` object appears):

```json
{
  "ok": true,
  "command": "capture",
  "target": {
    "kind": "window",
    "window_id": 4231,
    "app": "Safari",
    "title": "Order #1024"
  },
  "path": "/tmp/a.png",
  "width": 2880,
  "height": 1800,
  "scale": 2.0,
  "format": "png",
  "clipboard": false,
  "sha256": "…",
  "annotations": { "redact": 1, "box": 1, "arrow": 1, "text": 1 }
}
```

Successful `annotate`:

```json
{
  "ok": true,
  "command": "annotate",
  "input": "/tmp/a.png",
  "path": "/tmp/b.png",
  "width": 2880,
  "height": 1800,
  "format": "png",
  "clipboard": false,
  "sha256": "…",
  "annotations": { "redact": 1, "box": 0, "arrow": 0, "text": 1 }
}
```

- `target.kind`: `display` | `window` | `rect`; unused fields are omitted.
- `width` / `height`: **image pixels**; coordinates/dimensions in `target` and `--rect` are **points** (consistent with `windows`/`displays` output).
- `scale`: image pixels / points width of the captured region (normally 2.0 on Retina).
- `path`: absolute path; omitted (along with `sha256`) when only `--clipboard` is used.
- `sha256`: digest of the PNG bytes written to the file, for later verification.
- `annotations`: number of annotations actually applied; omitted for `capture` without annotations.

Successful `pick` (for region selection `target` contains global screen points; for window click `target` has `kind: "window"` with `window_id` / `app` / `title`):

```json
{
  "ok": true,
  "command": "pick",
  "target": { "kind": "rect", "x": 120.0, "y": 140.0, "width": 300.0, "height": 220.0 },
  "path": "/tmp/picked.png",
  "width": 600,
  "height": 440,
  "scale": 2.0,
  "format": "png",
  "clipboard": false,
  "sha256": "…"
}
```

Cancelled `pick` (no file written):

```json
{
  "ok": false,
  "command": "pick",
  "error": { "code": "cancelled", "message": "selection cancelled by user" }
}
```

Failure (another example):

```json
{
  "ok": false,
  "command": "annotate",
  "error": {
    "code": "not_found",
    "message": "input image not found: /tmp/missing.png"
  }
}
```

Exit codes:

| exit | `error.code` | Meaning |
|---|---|---|
| 0 | — | Success |
| 2 | `usage` | Invalid arguments/usage |
| 3 | `permission_denied` | Missing Screen Recording permission |
| 4 | `not_found` | Target display/window/input image not found |
| 5 | `capture_failed` | Capture, decode, encode, file write, or clipboard failure |
| 6 | `cancelled` | `pick` selection cancelled by the user |
| 1 | `internal_error` | Other internal error |

## Coordinates and Units

- Window and display enumeration use CoreGraphics global screen coordinates (points), with the **origin at the top-left and y increasing downward**.
- `--rect X,Y,W,H` (capture target) uses the same coordinate system and supports decimals and negative coordinates; regions spanning displays are handled by ScreenCaptureKit's `captureImageInRect:` (requires macOS 15.2+).
- Window capture ignores shadows by default; `windows` lists only `layer == 0` windows by default and filters out windows with non-positive width, height, or alpha.
- **Annotation options** (`--redact` / `--box` / `--arrow` / `--text`) use output image pixel coordinates, directly compatible with the `width`/`height` returned by capture.

## Permissions

Screen Recording permission is granted by macOS TCC to the host process:

- When launched from a terminal, the terminal (or the app hosting the agent) needs **Screen Recording** permission.
- Use `agentshot doctor --json` to inspect `screen_recording` and `hint`; `agentshot doctor --request --json` triggers the system permission prompt (if previously denied, enable it manually in "System Settings → Privacy & Security → Screen Recording").
- `annotate` only processes local image files and does not need Screen Recording permission.
- `pick` and `menubar` capture also need Screen Recording permission; the `menubar` `⌘⇧2` hotkey is registered through Carbon `RegisterEventHotKey` and does not need Accessibility permission.
- When shipping a bundled `.app` in the future, permission is tied to code signing; a local self-signed certificate can avoid re-authorizing after every rebuild.

## Repository Layout

```
agentshot/
├── package.blood                # Blood package and macOS FFI framework links
├── install.sh                   # curl installer: verifies SHA-256 and installs latest/pinned release
├── .github/workflows/
│   ├── ci.yml                   # check/test/lint/build on main and pull requests
│   └── release.yml              # v* tags: build and publish binary, checksums, install.sh
├── src/
│   ├── main.blood               # CLI dispatch, command handlers, annotation order, JSON output
│   ├── parse.blood              # Pure argument parsing and filtering (unit-testable)
│   ├── model.blood              # JSON response/error structs and exit code mapping
│   ├── mac.blood                # C ABI types + extern service + image handle wrappers
│   ├── agentshot_tests.blood    # Pure function and JSON unit tests
│   └── mac/
│       └── agentshot_mac.m      # AppKit / CoreGraphics / CoreText / ScreenCaptureKit / Carbon bridge
│                                # includes frozen-screen picker overlay, menu bar agent, and hotkey
├── assets/
│   ├── sample-editor.png        # README sample: annotation editor UI
│   └── sample-output.png        # README sample: exported annotated result
├── README.md                    # English README (default)
└── README.zh-CN.md              # Chinese README
```

## Roadmap

- **M4**: screen recording, OCR (Vision), MCP wrapper.
- Optional: `launchd` login autostart, configurable hotkey, cropping, text caret movement/selection.
