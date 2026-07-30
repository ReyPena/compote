# Plan: Contacts plugin (phone → Mac read-only mirror + search)

**Branch:** `feat/contacts` (off `main`). Gated by the `contacts` capability toggle (`READ_CONTACTS`).
Phone → Mac, read-only MVP: the Mac browses/searches the phone's contacts (also enriches SMS/notifications
with names). No editing/creating contacts from the Mac (deferred). No write permission ever.

## Task 1 — Protocol (additive)
`proto/compote.proto` + `PROTOCOL.md` (next free numbers after SMS's 38-44):
- `Contact { string id; string display_name; repeated ContactField phones; repeated ContactField emails; string org; bytes avatar_thumb }` with `ContactField { string label; string value }` (avatar optional, small downscaled JPEG ≤ ~16 KB, or omit for MVP and defer avatars).
- `ContactsRequest { int32 limit; string cursor; string query }` — Mac → phone (paged; optional search query).
- `ContactsList { repeated Contact contacts; string next_cursor }` — phone → Mac.
- `ContactRequest { string id }` / `ContactDetail { Contact contact }` — Mac → phone → Mac (full detail incl. all fields) if the list carries a summary only.
Document: `contacts` gating, phone→Mac read-only, paging/search, avatar size budget (or deferred), and the
PRIVACY note (the contact book is sensitive PII → encrypted session only, no plaintext at-rest cache, no
names/numbers/emails in logs). Regen Java+Swift; `:core:protocol:compileKotlin` green.

## Task 2 — Android: enumerate + search + serve (TDD)
`ContactsPlugin` (gated on `contacts` enabled + `READ_CONTACTS` granted + connected):
- On `ContactsRequest` → query `ContactsContract` (Data/Contacts), paged, alphabetical by display name, optional
  `query` filter (name/number/email `LIKE`) → `ContactsList`. Aggregate phones/emails/org per contact.
- On `ContactRequest{id}` → full `ContactDetail`.
- Avatars (if in scope) → downscaled JPEG within budget; else omit.
- Live toggle: stop serving when off / permission revoked; re-check on resume. Pure query/paging/search-mapping
  logic unit-tested (fake resolver). Don't log names/numbers/emails; no plaintext cache.
- This also becomes the name-resolution source the SMS/notification plugins already optionally call (keep that
  seam working — SMS resolves names via the contacts provider only when `contacts` granted).

## Task 3 — macOS: contacts browser + search (TDD/self-test)
- A **Contacts** screen from the Connected screen: a searchable, alphabetically-sectioned list (name, primary
  number/email, avatar or monogram); tap → detail (all phones/emails/org). Search box → `ContactsRequest{query}`
  (debounced); infinite-scroll via `next_cursor`. Neutral-glass styling.
- Optional: a phone number in the SMS composer / a notification can resolve to a contact name via this cache.
- Gated on the `contacts` capability (never render if unconfirmed). In-memory only; no plaintext persistence.
  Self-test: list→sections, search filters, detail, gated-off inert.
- Screenshot (light/dark) → `docs/superpowers/designs/contacts-macos-{light,dark}.png`.

## Task 4 — architect review + whole-branch review + merge
Oversight: capability+permission gated (no contact data when off/denied); contact PII is sensitive → encrypted
session, no plaintext at-rest, no names/numbers/emails in logs; read-only (no write path / no CONTACTS write
perm); avatar budget enforced if present; search/paging Mac-driven + bounded (no unbounded exfil); builds/tests
+ interop (ContactsList/Detail round-trip, Phase G) + self-test/Maestro. Merge `--no-ff`. Feed contact at-rest
into the security-review pass. **After this merge, all six feature plugins are done → next is USB tethering,
then the architect security-review pass, then release-prep, then the manual test plan.**

## Out of scope
Editing/creating/deleting contacts from the Mac; contact groups/labels beyond basic fields; sync/write-back; USB.
