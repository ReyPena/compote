#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROTO="$ROOT/proto/compote.proto"
SRC="$ROOT/proto/fixtures/src"
VALID="$ROOT/proto/fixtures/valid"
INVALID="$ROOT/proto/fixtures/invalid"
mkdir -p "$VALID" "$INVALID"
rm -f "$VALID"/*.bin
for f in "$SRC"/*.txtpb; do
  name="$(basename "$f" .txtpb)"
  msg="$(mktemp)"
  protoc --encode=compote.v1.Envelope -I "$ROOT/proto" "$PROTO" < "$f" > "$msg"
  python3 "$ROOT/tools/frame.py" "$msg" "$VALID/$name.bin"
  rm -f "$msg"
done
python3 "$ROOT/tools/gen-invalid.py" "$INVALID"
echo "valid: $(ls "$VALID"/*.bin | wc -l | tr -d ' '), invalid: $(ls "$INVALID"/*.bin | wc -l | tr -d ' ')"
