# Plan: Photos plugin (phone gallery → Mac: browse + download)

**Branch:** `feat/photos` (off `main`). Gated by the `photos` capability toggle (`READ_MEDIA_IMAGES`/`READ_MEDIA_VIDEO`).
Reuses the **file-transfer engine** (`feat/files`) for full-resolution bytes — this plugin adds *enumeration + thumbnails + a gallery UI* on top, it does NOT reinvent chunking/verify/resume.

## Reality / constraint
Phone → Mac only (MVP): the Mac browses the phone's photo library and downloads originals. No Mac → phone push (that's the files plugin's share path). Android 13+ needs `READ_MEDIA_IMAGES`/`READ_MEDIA_VIDEO` (or the Photo Picker for user-chosen subsets — consider for a privacy-first mode). Thumbnails must be small (frame-size budget) — downscaled JPEG, not originals.

## Task 1 — Protocol (additive) + thumbnail budget
`proto/compote.proto` + `PROTOCOL.md`, new Envelope oneof bodies (next free numbers after files' 28-32):
- `PhotoLibraryRequest { int32 limit; int64 before_ms; string cursor }` — Mac → phone, paged newest-first.
- `PhotoListing { repeated PhotoItem items; string next_cursor }` with
  `PhotoItem { string id; string name; int64 taken_at_ms; int64 size; string mime; int32 width; int32 height; bool is_video; int64 duration_ms }`.
- `PhotoThumbnail { string id; bytes jpeg; int32 width; int32 height }` — phone → Mac, downscaled (≤ ~256px long edge, ≤ ~32 KB); requested via `PhotoThumbnailRequest { repeated string ids }`.
- Full-resolution download **reuses `FileOffer`/`FileChunk`/…** keyed by a `PhotoDownloadRequest { string id }` → the phone answers with a `FileOffer` (name/size/sha256) and streams via the existing engine. No new transfer path.
Document: `photos` gating, thumbnail size cap, that originals ride the file engine (verified/resumable), privacy (library listing is sensitive — encrypted session + capability only, no plaintext cache of the listing). Regen Java+Swift; `:core:protocol:compileKotlin` green.

## Task 2 — Android: enumerate + thumbnail + serve originals (TDD)
`PhotoPlugin` (gated on `photos` enabled + granted + connected):
- On `PhotoLibraryRequest` → query MediaStore Images+Video (paged, newest-first, cursor) → `PhotoListing`. No file bytes yet.
- On `PhotoThumbnailRequest` → `ContentResolver.loadThumbnail`/`MediaStore.Images.Thumbnails` → downscale to the budget → `PhotoThumbnail`. Batch, throttle.
- On `PhotoDownloadRequest{id}` → resolve the content URI → build a `FileOffer` + stream via `FileSender` (the files engine). Respect the same size caps.
- Live toggle: stop serving when `photos` off / permission revoked. Pure MediaStore-mapping + paging logic unit-tested (fake resolver). Don't log photo names/paths/EXIF.

## Task 3 — macOS: gallery browser + download (TDD/self-test)
- A **Photos** panel/screen (from the Connected screen): request `PhotoLibraryRequest`, render a thumbnail grid (lazy, paged, infinite-scroll via `next_cursor`), request `PhotoThumbnailRequest` for visible cells only. Neutral-glass styling; a video badge + duration.
- Tapping an item → `PhotoDownloadRequest` → receive the `FileOffer` via the existing `FileTransferService` receiver → save to ~/Downloads (or Quick Look preview). Progress + cancel reuse the files UI.
- Gated on the `photos` capability (never render if the phone hasn't confirmed it). Don't persist the listing/thumbnails to disk (in-memory cache only). Self-test: listing→grid, thumbnail decode, download reuses the verified engine.
- Screenshot the gallery (light/dark) → `docs/superpowers/designs/photos-macos-{light,dark}.png`.

## Task 4 — architect review + whole-branch review + merge
Oversight: gated on capability+permission (no listing/thumbnail/original leaks when off); listing + thumbnails are sensitive → encrypted session, no plaintext at-rest cache; thumbnail size budget enforced (no frame blowups / OOM); originals ride the **verified** file engine (path-traversal sanitize still applies to the received name); paging can't be abused to exfiltrate unbounded data silently (Mac-driven, capability-gated); no PII/EXIF in logs; builds/tests + interop (PhotoListing/Thumbnail round-trip + a photo download reusing Phase D) + a self-test/Maestro. Merge `--no-ff`. Feed listing/thumbnail at-rest handling into the security-review pass.

## Out of scope
Mac → phone photo push (files plugin); albums/faces/edits/live-photos/burst; deletion from the Mac; the remaining plugins (SMS/contacts); USB.
