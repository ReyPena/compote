#!/usr/bin/env bash
#
# JVM <-> Swift cross-language mutual-TLS 1.3 interop harness.
#
# Proves the independently-built Kotlin (:core:transport) and Swift (CompoteTransport) stacks
# genuinely interoperate: a JVM `Tls` mutual-TLS server and a Swift `TlsEndpoint`/`NetworkConnection`
# client complete a TLS 1.3 handshake over 127.0.0.1, exchange `Identity` envelopes, and each
# reaches a TRUSTED `Session` with byte-identical (pinned == on-wire) certificate DER.
#
# Direction proven: JVM server  <->  Swift client.
#
# Coordination is entirely file-based in a temp workdir (see below); startup is coordinated by a
# readiness signal (the JVM writes jvm-port.txt ONLY once it is listening and has pinned the peer
# cert; the Swift side polls for it with a timeout).
#
# Coordination files (all written via temp-file + atomic rename):
#   swift-cert.der    Swift client's own cert DER          (written by Swift, pinned by JVM)
#   jvm-cert.der      JVM server's own cert DER            (written by JVM, pinned by Swift)
#   jvm-port.txt      JVM bound port + readiness signal    (written by JVM, last)
#   jvm-saw-swift.der client cert DER the JVM saw on wire  (written by JVM)  -> == swift-cert.der
#   swift-saw-jvm.der server cert DER Swift saw on wire    (written by Swift) -> == jvm-cert.der
#   jvm-result.txt    JVM trust verdict / negotiated caps
#   swift-result.txt  Swift trust verdict / negotiated caps
#
# Exit 0 = PASS (both sides TRUSTED + DER parity in both directions), non-zero = FAIL.

set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ANDROID_DIR="$REPO_ROOT/android"
SWIFT_DIR="$REPO_ROOT/macos/CompoteProtocol"

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/compote-interop.XXXXXX")"
JVM_LOG="$WORKDIR/jvm.log"
SWIFT_LOG="$WORKDIR/swift.log"

echo "== Compote JVM<->Swift mutual-TLS interop harness =="
echo "workdir: $WORKDIR"
echo

cleanup() {
    [ -n "${JVM_PID:-}" ] && kill "$JVM_PID" 2>/dev/null
    wait "${JVM_PID:-}" 2>/dev/null
}
trap cleanup EXIT

fail() {
    echo
    echo "RESULT: FAIL - $1"
    echo "--- JVM log (tail) ---";   tail -40 "$JVM_LOG"   2>/dev/null
    echo "--- Swift log (tail) ---"; tail -60 "$SWIFT_LOG" 2>/dev/null
    exit 1
}

# --- Launch the JVM mutual-TLS server (gated interop test) in the background --------------------
echo "[1/3] starting JVM :core:transport interop server ..."
(
    cd "$ANDROID_DIR" && \
    COMPOTE_INTEROP_DIR="$WORKDIR" ./gradlew --console=plain --rerun-tasks \
        :core:transport:test --tests "app.compote.transport.InteropServerTest"
) >"$JVM_LOG" 2>&1 &
JVM_PID=$!

# --- Run the Swift mutual-TLS client (gated interop test) --------------------------------------
echo "[2/3] running Swift CompoteTransport interop client ..."
(
    cd "$SWIFT_DIR" && \
    COMPOTE_INTEROP_DIR="$WORKDIR" swift test \
        --filter "InteropClientTests.testSwiftClientCompletesMutualTlsWithJvmServer"
) >"$SWIFT_LOG" 2>&1
SWIFT_RC=$?

# Let the JVM side finish writing its result files and exit.
wait "$JVM_PID"
JVM_RC=$?

# --- Verify ------------------------------------------------------------------------------------
echo "[3/3] verifying both sides reported TRUSTED and DER parity holds ..."
echo

[ "$SWIFT_RC" -eq 0 ] || fail "Swift client test exited non-zero ($SWIFT_RC)"
[ "$JVM_RC"   -eq 0 ] || fail "JVM server test exited non-zero ($JVM_RC)"

for f in jvm-result.txt swift-result.txt jvm-cert.der swift-cert.der jvm-saw-swift.der swift-saw-jvm.der; do
    [ -s "$WORKDIR/$f" ] || fail "missing/empty coordination file: $f"
done

echo "--- jvm-result.txt ---";   cat "$WORKDIR/jvm-result.txt"
echo "--- swift-result.txt ---"; cat "$WORKDIR/swift-result.txt"
echo

grep -q "^trust=TRUSTED"  "$WORKDIR/jvm-result.txt"   || fail "JVM did not report TRUSTED"
grep -q "^trust=trusted"  "$WORKDIR/swift-result.txt" || fail "Swift did not report trusted"

# Assertion 4, forward: the JVM server DER Swift pinned == what Swift saw on the wire == jvm-cert.der
cmp -s "$WORKDIR/jvm-cert.der" "$WORKDIR/swift-saw-jvm.der" \
    || fail "DER parity broken: JVM's own cert != cert Swift saw on the wire"
# Assertion 4, reverse: the Swift client DER JVM pinned == what JVM saw on the wire == swift-cert.der
cmp -s "$WORKDIR/swift-cert.der" "$WORKDIR/jvm-saw-swift.der" \
    || fail "DER parity broken: Swift's own cert != cert JVM saw on the wire"

JVM_CERT_SHA=$(shasum -a 256 "$WORKDIR/jvm-cert.der"   | awk '{print $1}')
SWIFT_CERT_SHA=$(shasum -a 256 "$WORKDIR/swift-cert.der" | awk '{print $1}')

echo "assertion 1 - TLS 1.3 mutual handshake completed across runtimes ...... PASS"
echo "assertion 2 - Identity envelopes exchanged (peer id + caps negotiated) . PASS"
echo "assertion 3 - both sides evaluated the peer TRUSTED .................... PASS"
echo "assertion 4 - pinned DER == on-wire DER (both directions) .............. PASS"
echo "              jvm   cert sha256: $JVM_CERT_SHA"
echo "              swift cert sha256: $SWIFT_CERT_SHA"
echo
echo "RESULT: PASS (JVM server <-> Swift client)"
exit 0
