# Plan: File transfer (bidirectional, resumable, verified)

**Branch:** `feat/files` (off `main`). Gated by the `files` capability. Spec §5.6/§7.5.

## Approach
Front-load the transfer ENGINE + prove it cross-language in the interop rig BEFORE UI. Chunks flow over
the established session (MVP; a separate payload side-channel socket is a documented follow-up). Every
transfer: SHA-256-verified end-to-end, chunked, **offset-resumable**, received into a temp file then
**atomic rename** on success. Resume valid only if source (size unchanged) — carried in the offer.

## Task 1 — Protocol + transfer engine + interop rig (the crux; TDD + rig)
Protocol (additive): `FileOffer{transfer_id, name, size, mime, sha256}`, `FileAccept{transfer_id, resume_offset}`,
`FileChunk{transfer_id, offset, bytes}`, `FileComplete{transfer_id}`, `FileCancel{transfer_id, reason}`.
Build a shared transfer engine in BOTH stacks (JVM `:core:transport`/`:core:session`, Swift
`CompoteTransport`): sender (offer→stream chunks from resume_offset, ~64KB) + receiver (temp file, write
at offset, verify running/final SHA-256, atomic rename to the destination, cancel/cleanup). Interop rig
(new phase): JVM sends a multi-chunk file → Swift receives + hash-verifies + atomic-renames; assert bytes
+ hash match; AND a **resume** case: interrupt mid-transfer, reconnect, `FileAccept{resume_offset}`, finish,
verify. TDD the chunker/verifier/resume/atomic-rename; regen gencode.

## Task 2 — Android integration + UI (TDD)
Receive: incoming FileOffer (when `files` enabled) → save via MediaStore/Downloads (scoped storage; request
`READ_MEDIA_*`/no legacy WRITE on 10+) with progress + accept/decline. Send: a share-target (`ACTION_SEND`)
+ a "Send to Mac" picker → offer+stream. Progress UI; cancel. Gated by `files` capability + storage perms
(wired to the toggle). No path traversal (sanitize name); size/type sane.

## Task 3 — macOS integration + UI (TDD/self-test)
Receive: incoming offer → save to ~/Downloads (or a chosen folder) with progress; the drop-zone/"Send
file…" (§7.5) → offer+stream a dropped/picked file to the phone. Progress + cancel on the Connected
screen; a Finder-drop zone. Gated by `files` capability. Atomic rename; sanitize names.

## Task 4 — architect review + whole-branch review + merge
Oversight: hash-verify enforced (reject on mismatch, no partial file left), atomic rename (no torn
files), **path-traversal/sanitization** on the received name (SECURITY), resume correctness (offset +
unchanged-source), size caps / disk-space checks, gated on capability + storage perm, cancel cleans up
temp files, no leak, rides the encrypted session. Interop rig file + resume round-trip green. Merge
`--no-ff`. Feed path-traversal + at-rest into the security-review pass.

## Out of scope
Separate payload side-channel socket (follow-up); folder transfers; the remaining plugins (photos/SMS/contacts).
