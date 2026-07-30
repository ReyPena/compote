# Compote icon & brand assets

**Mark — "Merge":** two rounded forms fusing into one — a **portrait phone** in deeper
teal (`#0E7C8C`→`#0B5F6C`) whose lower corner **sinks into** a **bare landscape Mac
screen** (no stand) in lighter cyan-teal (`#46D2E2`→`#17A7BA`) with a subtle screen
inset; the forms **interpenetrate** (~28% horizontal / ~90% vertical overlap of the
Mac's left) rather than sit side-by-side, and a **tight ~8px light knockout seam** keeps
the overlap reading as two devices. Dropping the Mac's stand stops it reading as an
external monitor. A small camera cue on the phone and a single soft gloss at large sizes.
Frosted-neutral squircle tile (`#F1F5F6`→`#E0E7E9`). Reads at 1024px (store) down to the
launcher grid.

**Menu-bar template:** the Merge silhouette blobs into an ambiguous L at real 16px
(the negative-space seam knockout falls below one pixel), so the menu bar ships the
**Bridge "C" (link) glyph** instead — a clean open arc with two device nodes that stays
legible at 16px. macOS strips its color and tints it per connection state. The rejected
16px Merge silhouette is kept as `menubar-merge-16-rejected.png` for the record.

## Sources (vector, offline)
- `concepts/merge-app.svg` — the Merge app mark (geometry reference).
- `concepts/merge-menubar.svg` — Merge menu-bar silhouette (rejected at 16px).
- `concepts/bridge-app.svg` — the Bridge concept (shipped menu-bar glyph).
- `scripts/render.swift` — CoreGraphics renderer (source of truth for geometry).
  No network, no SVG-rasterizer dependency.

## Regenerate all PNGs
```sh
# menubar = merge | bridge  (bridge is what ships; see above)
swift docs/superpowers/designs/icon/scripts/render.swift /tmp/compote-icons bridge
```
Then copy:
- `macos/appicon/*.png` → `macos/Compote/Compote/Assets.xcassets/AppIcon.appiconset/`
- `macos/menubar/*` → `macos/Compote/Compote/Assets.xcassets/MenuBarIcon.imageset/`
- `android/mipmap-*/*` → `android/app/src/main/res/mipmap-*/`

The renderer also emits `android-paths.txt` (108-viewport rounded-rect paths). The Android
adaptive layers are the vector drawables in
`android/app/src/main/res/drawable/ic_launcher_{background,foreground,monochrome}.xml`
(same geometry, mark centered in the 66dp safe zone; background = frosted-neutral tile,
foreground = the teal Merge forms, monochrome = solid phone + outlined display).
`AppIcon.icns` is built from the appicon PNGs via `iconutil -c icns` (offline).

## Previews
- `compote-merge-512.png` — 512px app-icon preview (store size).
- `compote-merge-128.png` / `compote-merge-64.png` — mid-size legibility checks.
- `menubar-bridge-16.png` / `menubar-bridge-44.png` — shipped menu-bar glyph at size.
