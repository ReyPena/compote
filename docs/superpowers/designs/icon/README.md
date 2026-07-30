# Compote icon & brand assets

**Mark:** two overlapping frosted rounded squares on a slate glass tile — two forms
preserved into one — whose overlap brightens into a single luminous seam (the one
accent). Neutral / frosted-glass identity; reads at 16px and 1024px.

## Sources (vector, offline)
- `compote-icon.svg` — full app tile + mark (macOS/legacy-Android look).
- `compote-mark-mono.svg` — single-color silhouette (menu-bar template / Android monochrome).
- `scripts/render.swift` — CoreGraphics renderer (source of truth for geometry;
  the SVGs mirror it). No network, no SVG-rasterizer dependency.

## Regenerate all PNGs
```sh
swift docs/superpowers/designs/icon/scripts/render.swift /tmp/compote-icons
```
Then copy:
- `macos/appicon/*.png` → `macos/Compote/Compote/Assets.xcassets/AppIcon.appiconset/`
- `macos/menubar/*` → `macos/Compote/Compote/Assets.xcassets/MenuBarIcon.imageset/`
- `android/mipmap-*/*` → `android/app/src/main/res/mipmap-*/`

Android adaptive layers are the hand-authored vector drawables in
`android/app/src/main/res/drawable/ic_launcher_{background,foreground,monochrome}.xml`
(same geometry, 108 viewport, mark centered in the 66dp safe zone).
