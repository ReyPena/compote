#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/android/core/protocol/src/main/java"
mkdir -p "$OUT"
protoc -I "$ROOT/proto" --java_out=lite:"$OUT" "$ROOT/proto/compote.proto"
echo "generated Java-lite into $OUT"
