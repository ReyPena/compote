#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/macos/CompoteProtocol/Sources/CompoteProtocol/Generated"
mkdir -p "$OUT"
protoc -I "$ROOT/proto" --swift_out=Visibility=Public:"$OUT" "$ROOT/proto/compote.proto"
echo "generated Swift into $OUT"
