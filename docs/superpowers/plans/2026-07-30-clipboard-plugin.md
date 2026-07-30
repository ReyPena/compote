# Plan: Clipboard sharing (bidirectional, text MVP)

**Branch:** `feat/clipboard` (off `main`). Gated by the `clipboard` capability toggle.

## Reality / constraint (document it)
macOS `NSPasteboard` is freely readable/writable. **Android 10+ restricts clipboard**: only a
foreground app (or the active IME) may READ or MODIFY the clipboard. So Android→Mac clipboard is
best-effort: sent when Compote is in the foreground and on a "Send clipboard" affordance; Mac→Android
`setPrimaryClip` works when the app is foreground (else queued/applied on next foreground). Ship text-only
MVP; document the limitation honestly in the UI ("Clipboard syncs while Compote is open on your phone").

## Task 1 — Protocol (additive)
`Clipboard { string text = 1; int64 at_ms = 2 }` in the Envelope oneof (next free number), bidirectional.
Document `clipboard` capability gating + the text-only MVP + a size cap (e.g. skip > ~100 KB). Regen Java+Swift; `:core:protocol:compileKotlin` green.

## Task 2 — macOS (TDD/self-test)
`ClipboardSync`: while connected + `clipboard` capability active, poll `NSPasteboard.general.changeCount`
on a timer (or on app-active) → on change send `Clipboard{text, at_ms}` (skip if it equals the last
received, to avoid loops; skip oversize/non-text). On inbound `Clipboard` → set `NSPasteboard` (record it
as last-set so the poller doesn't echo it back). Loop-prevention via last-value/at_ms. A subtle
"Clipboard shared" toast/indicator. Gated on capability; no persistence beyond the live pasteboard.

## Task 3 — Android (TDD)
`ClipboardPlugin`: inbound `Clipboard` → `ClipboardManager.setPrimaryClip` (best-effort; if not
foreground-allowed, stash + apply on next foreground). Outbound: on app foreground + clipboard change
(ClipboardManager primary-clip listener, which only fires foreground) send `Clipboard{text}`; plus a
visible **"Send clipboard to Mac"** action for the manual path. Gated by `clipboard` capability. Echo/loop
prevention (don't re-send what we just set). No plaintext persistence; don't log clipboard text.

## Task 4 — architect review + whole-branch review + merge
Oversight: gated on capability (no clipboard flow when off); loop/echo prevention correct (no infinite
sync); size cap; Android foreground-limitation handled honestly (no silent failures — UI communicates
it); no plaintext persistence / no PII logs; content rides the encrypted session. Interop `Clipboard`
round-trip + self-tests. Merge `--no-ff`. Feed clipboard content handling into the security-review pass.

## Out of scope
Rich types (images/files) on the clipboard; the other plugins; USB.
