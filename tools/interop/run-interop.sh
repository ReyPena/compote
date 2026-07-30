#!/usr/bin/env bash
#
# JVM <-> Swift cross-language interop harness — the M1 acceptance gate.
#
# Proves the independently-built Kotlin (:core:transport) and Swift (CompoteTransport) stacks
# genuinely interoperate over 127.0.0.1, from the raw mutual-TLS handshake all the way up the stack
# through the full pairing + session sequence:
#
#   Phase A  raw mutual-TLS 1.3 + Identity exchange + pinned==on-wire DER parity (both directions).
#   Phase B  discover -> SAS pair (live commit-then-reveal, cross-language SAS parity) -> reconnect
#            (no re-pairing) -> capability exchange + ping/battery round-trip.
#   Phase C  QR-token pairing: fingerprint match -> pin directly, no SAS shown.
#
# Direction: JVM plays the mutual-TLS SERVER (Phase B/C: pairing responder / QR displayer); the real
# Swift stack plays the CLIENT (Phase B/C: pairing initiator / QR scanner).
#
# Coordination is entirely file-based in a per-phase temp workdir, written via temp-file + atomic
# rename; readiness is signalled by the JVM writing its endpoint file LAST (once listening + pinned
# / beacon-proven). See each gated test for the per-file contract.
#
# Exit 0 = PASS (ALL phases green), non-zero = FAIL.

set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ANDROID_DIR="$REPO_ROOT/android"
SWIFT_DIR="$REPO_ROOT/macos/CompoteProtocol"

JVM_PIDS=()
cleanup() {
    for pid in "${JVM_PIDS[@]:-}"; do
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
    done
}
trap cleanup EXIT

echo "== Compote JVM<->Swift interop harness (M1 acceptance gate) =="
echo

FAILED=0

# fail_phase <phase> <message> <jvm-log> <swift-log>
fail_phase() {
    echo
    echo "RESULT: FAIL [$1] - $2"
    echo "--- JVM log (tail) ---";   tail -40 "$3" 2>/dev/null
    echo "--- Swift log (tail) ---"; tail -60 "$4" 2>/dev/null
    FAILED=1
}

# run_scenario <workdir> <jvm-gradle-test> <swift-filter> <jvm-log> <swift-log>
# Launches the JVM gated test in the background, runs the Swift gated test in the foreground, then
# waits for the JVM side. Sets SCENARIO_JVM_RC and SCENARIO_SWIFT_RC.
run_scenario() {
    local workdir="$1" jvm_test="$2" swift_filter="$3" jvm_log="$4" swift_log="$5"
    (
        cd "$ANDROID_DIR" && \
        COMPOTE_INTEROP_DIR="$workdir" ./gradlew --console=plain --rerun-tasks \
            :core:transport:test --tests "$jvm_test"
    ) >"$jvm_log" 2>&1 &
    local jvm_pid=$!
    JVM_PIDS+=("$jvm_pid")

    (
        cd "$SWIFT_DIR" && \
        COMPOTE_INTEROP_DIR="$workdir" swift test --filter "$swift_filter"
    ) >"$swift_log" 2>&1
    SCENARIO_SWIFT_RC=$?

    wait "$jvm_pid"
    SCENARIO_JVM_RC=$?
}

# =================================================================================================
# Phase A — raw mutual TLS 1.3 + Identity + DER parity (the original harness assertions, unchanged).
# =================================================================================================
A_DIR="$(mktemp -d "${TMPDIR:-/tmp}/compote-interop-tls.XXXXXX")"
A_JVM_LOG="$A_DIR/jvm.log"; A_SWIFT_LOG="$A_DIR/swift.log"
echo "[Phase A] raw mutual-TLS + Identity + DER parity ..."
echo "  workdir: $A_DIR"
run_scenario "$A_DIR" \
    "app.compote.transport.InteropServerTest" \
    "InteropClientTests.testSwiftClientCompletesMutualTlsWithJvmServer" \
    "$A_JVM_LOG" "$A_SWIFT_LOG"

phase_a() {
    [ "$SCENARIO_SWIFT_RC" -eq 0 ] || { fail_phase A "Swift client test exited non-zero ($SCENARIO_SWIFT_RC)" "$A_JVM_LOG" "$A_SWIFT_LOG"; return; }
    [ "$SCENARIO_JVM_RC"   -eq 0 ] || { fail_phase A "JVM server test exited non-zero ($SCENARIO_JVM_RC)" "$A_JVM_LOG" "$A_SWIFT_LOG"; return; }
    local f
    for f in jvm-result.txt swift-result.txt jvm-cert.der swift-cert.der jvm-saw-swift.der swift-saw-jvm.der; do
        [ -s "$A_DIR/$f" ] || { fail_phase A "missing/empty coordination file: $f" "$A_JVM_LOG" "$A_SWIFT_LOG"; return; }
    done
    grep -q "^trust=TRUSTED"  "$A_DIR/jvm-result.txt"   || { fail_phase A "JVM did not report TRUSTED" "$A_JVM_LOG" "$A_SWIFT_LOG"; return; }
    grep -q "^trust=trusted"  "$A_DIR/swift-result.txt" || { fail_phase A "Swift did not report trusted" "$A_JVM_LOG" "$A_SWIFT_LOG"; return; }
    cmp -s "$A_DIR/jvm-cert.der" "$A_DIR/swift-saw-jvm.der" \
        || { fail_phase A "DER parity broken: JVM cert != cert Swift saw" "$A_JVM_LOG" "$A_SWIFT_LOG"; return; }
    cmp -s "$A_DIR/swift-cert.der" "$A_DIR/jvm-saw-swift.der" \
        || { fail_phase A "DER parity broken: Swift cert != cert JVM saw" "$A_JVM_LOG" "$A_SWIFT_LOG"; return; }
    echo "  A1 TLS 1.3 mutual handshake across runtimes ............... PASS"
    echo "  A2 Identity envelopes exchanged (peer id + caps) ......... PASS"
    echo "  A3 both sides evaluated the peer TRUSTED ................. PASS"
    echo "  A4 pinned DER == on-wire DER (both directions) ........... PASS"
}
phase_a
echo

# =================================================================================================
# Phase B — discover -> SAS pair -> reconnect -> capability exchange + ping/battery.
# =================================================================================================
B_DIR="$(mktemp -d "${TMPDIR:-/tmp}/compote-interop-sas.XXXXXX")"
B_JVM_LOG="$B_DIR/jvm.log"; B_SWIFT_LOG="$B_DIR/swift.log"
echo "[Phase B] discover -> SAS pair -> reconnect -> cap+ping/battery ..."
echo "  workdir: $B_DIR"
run_scenario "$B_DIR" \
    "app.compote.transport.InteropPairingServerTest" \
    "InteropPairingClientTests" \
    "$B_JVM_LOG" "$B_SWIFT_LOG"

phase_b() {
    [ "$SCENARIO_SWIFT_RC" -eq 0 ] || { fail_phase B "Swift pairing test exited non-zero ($SCENARIO_SWIFT_RC)" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    [ "$SCENARIO_JVM_RC"   -eq 0 ] || { fail_phase B "JVM pairing test exited non-zero ($SCENARIO_JVM_RC)" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    local f
    for f in discovery.txt jvm-sas.txt swift-sas.txt jvm-result.txt swift-result.txt; do
        [ -s "$B_DIR/$f" ] || { fail_phase B "missing/empty coordination file: $f" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    done

    # discover
    grep -q "^jvm-pair-server:127.0.0.1:" "$B_DIR/discovery.txt" \
        || { fail_phase B "discovery endpoint malformed" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    echo "  B1 discover (UdpBeacon round-trip + endpoint handoff) .... PASS"

    # SAS parity — THE interop proof.
    local jvm_sas swift_sas
    jvm_sas="$(tr -d '[:space:]' < "$B_DIR/jvm-sas.txt")"
    swift_sas="$(tr -d '[:space:]' < "$B_DIR/swift-sas.txt")"
    if [ "$jvm_sas" != "$swift_sas" ]; then
        fail_phase B "SAS MISMATCH: jvm='$jvm_sas' swift='$swift_sas'" "$B_JVM_LOG" "$B_SWIFT_LOG"; return
    fi
    grep -q "^sas-pair=PINNED"  "$B_DIR/jvm-result.txt"   || { fail_phase B "JVM did not PIN via SAS" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^sas-pair=pinned"  "$B_DIR/swift-result.txt" || { fail_phase B "Swift did not PIN via SAS" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    echo "  B2 SAS pair — JVM-derived SAS == Swift-derived SAS ...... PASS  ('$jvm_sas' both sides)"
    echo "     both sides confirmed and PINNED the peer"

    # reconnect
    grep -q "^reconnect-trust=TRUSTED" "$B_DIR/jvm-result.txt"   || { fail_phase B "JVM reconnect not TRUSTED" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^reconnect-trust=trusted" "$B_DIR/swift-result.txt" || { fail_phase B "Swift reconnect not trusted" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    echo "  B3 reconnect over pinned certs — Ready/TRUSTED, no pair .. PASS"

    # capability exchange + ping/battery
    grep -q "^negotiated=battery,ping" "$B_DIR/jvm-result.txt"   || { fail_phase B "JVM capability set wrong" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^negotiated=battery,ping" "$B_DIR/swift-result.txt" || { fail_phase B "Swift capability set wrong" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^ping-recv=compote-interop-ping" "$B_DIR/jvm-result.txt" || { fail_phase B "JVM did not receive the Ping" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    # Battery{level,charging,low} sent JVM->Swift over the ESTABLISHED session, all three exact.
    grep -q "^battery-recv=77/true/true"      "$B_DIR/swift-result.txt" || { fail_phase B "Swift did not receive Battery 77/charging/low" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    echo "  B4 capability exchange + ping/battery{level,charging,low} PASS"

    # Device metadata round-trip (§4): each side must have received the OTHER's display-only
    # Identity metadata byte-exact. The JVM result carries what JVM saw from Swift, and vice-versa,
    # so grepping the literal strings on the opposite files is the cross-language cross-check.
    grep -q "^peer-display=Rey's Pixel 8"   "$B_DIR/jvm-result.txt"   || { fail_phase B "JVM did not receive Swift display_name" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^peer-manufacturer=Google"     "$B_DIR/jvm-result.txt"   || { fail_phase B "JVM did not receive Swift manufacturer" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^peer-model=Pixel 8"           "$B_DIR/jvm-result.txt"   || { fail_phase B "JVM did not receive Swift model" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^peer-display=Rey's Mac Studio" "$B_DIR/swift-result.txt" || { fail_phase B "Swift did not receive JVM display_name" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^peer-manufacturer=Apple"       "$B_DIR/swift-result.txt" || { fail_phase B "Swift did not receive JVM manufacturer" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^peer-model=Mac14,13"           "$B_DIR/swift-result.txt" || { fail_phase B "Swift did not receive JVM model" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    echo "  B5 Identity device-metadata round-trip (display/mfr/model) PASS"

    # Notification mirroring (§8.5): JVM (phone role) sent a Notification + NotificationRemoved with
    # known values; the Swift receiver recorded the parsed fields byte-exact into swift-result.txt.
    # Swift then sent a NotificationAction{key, ACTION_DISMISS}; the JVM recorded the received DISMISS
    # (+ matching key) into jvm-result.txt. Grepping literals on the opposite side proves the round-trip.
    grep -q "^notif-recv=notif-key-42/Messages/com.google.android.apps.messaging/Mom/Dinner at 7pm/1722355200000/true/msg" \
        "$B_DIR/swift-result.txt" || { fail_phase B "Swift did not parse the mirrored Notification byte-exact" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^notif-removed=notif-key-7" "$B_DIR/swift-result.txt" \
        || { fail_phase B "Swift did not receive NotificationRemoved{notif-key-7}" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^notif-dismiss=notif-key-42/ACTION_DISMISS" "$B_DIR/jvm-result.txt" \
        || { fail_phase B "JVM did not receive NotificationAction DISMISS for notif-key-42" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    echo "  B6 notification mirror round-trip (Notification/Removed + DISMISS) PASS"

    # Clipboard round-trip (§8.6): JVM (phone role) sent a Clipboard{text, at_ms} with known values
    # which the Swift receiver recorded byte-exact into swift-result.txt; Swift then sent its own
    # Clipboard back which the JVM recorded byte-exact into jvm-result.txt. Grepping the literals on
    # the OPPOSITE result file proves the cross-language round-trip in each direction.
    grep -q "^clip-recv=copy from phone ✂️/1722355260000" "$B_DIR/swift-result.txt" \
        || { fail_phase B "Swift did not receive JVM Clipboard{text,at_ms} byte-exact" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    grep -q "^clip-recv=copy from mac/1722355320000" "$B_DIR/jvm-result.txt" \
        || { fail_phase B "JVM did not receive Swift Clipboard{text,at_ms} byte-exact" "$B_JVM_LOG" "$B_SWIFT_LOG"; return; }
    echo "  B7 clipboard round-trip (Clipboard{text,at_ms} both directions) . PASS"
    echo "     JVM->Swift clip-recv=copy from phone ✂️/1722355260000"
    echo "     Swift->JVM clip-recv=copy from mac/1722355320000"
    B_SAS="$jvm_sas"
}
phase_b
echo

# =================================================================================================
# Phase C — QR-token pairing (fingerprint match -> pin, no SAS).
# =================================================================================================
C_DIR="$(mktemp -d "${TMPDIR:-/tmp}/compote-interop-qr.XXXXXX")"
C_JVM_LOG="$C_DIR/jvm.log"; C_SWIFT_LOG="$C_DIR/swift.log"
echo "[Phase C] QR-token pairing (fingerprint match -> pin, no SAS) ..."
echo "  workdir: $C_DIR"
run_scenario "$C_DIR" \
    "app.compote.transport.InteropQrServerTest" \
    "InteropQrClientTests" \
    "$C_JVM_LOG" "$C_SWIFT_LOG"

phase_c() {
    [ "$SCENARIO_SWIFT_RC" -eq 0 ] || { fail_phase C "Swift QR test exited non-zero ($SCENARIO_SWIFT_RC)" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    [ "$SCENARIO_JVM_RC"   -eq 0 ] || { fail_phase C "JVM QR test exited non-zero ($SCENARIO_JVM_RC)" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    local f
    for f in qr.txt jvm-result.txt swift-result.txt; do
        [ -s "$C_DIR/$f" ] || { fail_phase C "missing/empty coordination file: $f" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    done
    grep -q "^compote://pair?" "$C_DIR/qr.txt" || { fail_phase C "QR URI malformed" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    grep -q "^qr-pair=PINNED" "$C_DIR/jvm-result.txt"   || { fail_phase C "JVM did not PIN via QR" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    grep -q "^qr-pair=pinned" "$C_DIR/swift-result.txt" || { fail_phase C "Swift did not PIN via QR" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    grep -q "^sas-shown=none" "$C_DIR/jvm-result.txt"   || { fail_phase C "JVM showed a SAS on the QR path" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    grep -q "^sas-shown=none" "$C_DIR/swift-result.txt" || { fail_phase C "Swift showed a SAS on the QR path" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    # Both sides pinned the SAME peer cert -> fingerprints on both result files must match.
    local jvm_fp swift_fp
    jvm_fp="$(grep '^fingerprint=' "$C_DIR/jvm-result.txt" | head -1)"
    swift_fp="$(grep '^fingerprint=' "$C_DIR/swift-result.txt" | head -1)"
    [ -n "$jvm_fp" ] && [ "$jvm_fp" = "$swift_fp" ] \
        || { fail_phase C "QR fingerprint mismatch: '$jvm_fp' vs '$swift_fp'" "$C_JVM_LOG" "$C_SWIFT_LOG"; return; }
    echo "  C1 QR fingerprint match -> both pinned, no SAS shown ..... PASS"
}
phase_c
echo

# =================================================================================================
# Phase D — file transfer engine: round-trip (both directions) + interrupt/resume (§8.7).
# =================================================================================================
D_DIR="$(mktemp -d "${TMPDIR:-/tmp}/compote-interop-files.XXXXXX")"
D_JVM_LOG="$D_DIR/jvm.log"; D_SWIFT_LOG="$D_DIR/swift.log"
echo "[Phase D] file transfer — round-trip + resume over encrypted TLS ..."
echo "  workdir: $D_DIR"
run_scenario "$D_DIR" \
    "app.compote.transport.InteropFilesServerTest" \
    "InteropFilesClientTests" \
    "$D_JVM_LOG" "$D_SWIFT_LOG"

phase_d() {
    [ "$SCENARIO_SWIFT_RC" -eq 0 ] || { fail_phase D "Swift files test exited non-zero ($SCENARIO_SWIFT_RC)" "$D_JVM_LOG" "$D_SWIFT_LOG"; return; }
    [ "$SCENARIO_JVM_RC"   -eq 0 ] || { fail_phase D "JVM files test exited non-zero ($SCENARIO_JVM_RC)" "$D_JVM_LOG" "$D_SWIFT_LOG"; return; }
    local f
    for f in jvm-files-result.txt swift-files-result.txt; do
        [ -s "$D_DIR/$f" ] || { fail_phase D "missing/empty coordination file: $f" "$D_JVM_LOG" "$D_SWIFT_LOG"; return; }
    done

    # Round-trip JVM->Swift: the SHA-256 Swift received must equal the SHA-256 the JVM sent, and the
    # received bytes must equal the regenerated source (rt-bytes-ok=true) — byte-exact interop.
    local jvm_rt_sha swift_rt_sha
    jvm_rt_sha="$(grep '^rt-sent=' "$D_DIR/jvm-files-result.txt" | head -1 | cut -d= -f2 | cut -d/ -f1)"
    swift_rt_sha="$(grep '^rt-recv=' "$D_DIR/swift-files-result.txt" | head -1 | cut -d= -f2 | cut -d/ -f1)"
    if [ -z "$jvm_rt_sha" ] || [ "$jvm_rt_sha" != "$swift_rt_sha" ]; then
        fail_phase D "round-trip SHA mismatch: jvm-sent='$jvm_rt_sha' swift-recv='$swift_rt_sha'" "$D_JVM_LOG" "$D_SWIFT_LOG"; return
    fi
    grep -q "^rt-bytes-ok=true" "$D_DIR/swift-files-result.txt" || { fail_phase D "Swift did not verify rt.bin bytes" "$D_JVM_LOG" "$D_SWIFT_LOG"; return; }
    echo "  D1 round-trip JVM->Swift (256 KiB) — hash + bytes verified .. PASS  (sha=${jvm_rt_sha:0:12}…)"

    # Reverse direction Swift->JVM: the JVM received + verified rev.bin byte-exact.
    grep -q "^rev-bytes-ok=true" "$D_DIR/jvm-files-result.txt" || { fail_phase D "JVM did not verify rev.bin bytes (reverse direction)" "$D_JVM_LOG" "$D_SWIFT_LOG"; return; }
    echo "  D2 reverse Swift->JVM (192 KiB) — hash + bytes verified .... PASS"

    # Resume: after a mid-transfer interrupt, the Swift receiver replied FileAccept{resume_offset=
    # 131072} and the final file verified byte-exact — the already-received 128 KiB prefix was skipped.
    grep -q "^res-resume-offset=131072" "$D_DIR/swift-files-result.txt" || { fail_phase D "resume_offset was not 131072 (prefix not skipped)" "$D_JVM_LOG" "$D_SWIFT_LOG"; return; }
    grep -q "^res-bytes-ok=true" "$D_DIR/swift-files-result.txt" || { fail_phase D "resumed res.bin did not verify byte-exact" "$D_JVM_LOG" "$D_SWIFT_LOG"; return; }
    echo "  D3 resume — interrupt@128KiB, resume_offset=131072, verified PASS"
}
phase_d
echo

# =================================================================================================
# Phase E — photos: browse (listing + thumbnails) + download over the encrypted session (§8.8).
# =================================================================================================
E_DIR="$(mktemp -d "${TMPDIR:-/tmp}/compote-interop-photos.XXXXXX")"
E_JVM_LOG="$E_DIR/jvm.log"; E_SWIFT_LOG="$E_DIR/swift.log"
echo "[Phase E] photos — browse (listing+thumbnails) + download over encrypted TLS ..."
echo "  workdir: $E_DIR"
run_scenario "$E_DIR" \
    "app.compote.transport.InteropPhotosServerTest" \
    "InteropPhotosClientTests" \
    "$E_JVM_LOG" "$E_SWIFT_LOG"

phase_e() {
    [ "$SCENARIO_SWIFT_RC" -eq 0 ] || { fail_phase E "Swift photos test exited non-zero ($SCENARIO_SWIFT_RC)" "$E_JVM_LOG" "$E_SWIFT_LOG"; return; }
    [ "$SCENARIO_JVM_RC"   -eq 0 ] || { fail_phase E "JVM photos test exited non-zero ($SCENARIO_JVM_RC)" "$E_JVM_LOG" "$E_SWIFT_LOG"; return; }
    local f
    for f in jvm-photos-result.txt swift-photos-result.txt; do
        [ -s "$E_DIR/$f" ] || { fail_phase E "missing/empty coordination file: $f" "$E_JVM_LOG" "$E_SWIFT_LOG"; return; }
    done

    # E1 listing: the ids the JVM served must equal the ids Swift received, newest-first, with a cursor.
    local jvm_ids swift_ids jvm_cursor swift_cursor
    jvm_ids="$(grep '^listed-ids=' "$E_DIR/jvm-photos-result.txt" | head -1 | cut -d= -f2)"
    swift_ids="$(grep '^listing-ids=' "$E_DIR/swift-photos-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_ids" ] || [ "$jvm_ids" != "$swift_ids" ]; then
        fail_phase E "listing id mismatch: jvm='$jvm_ids' swift='$swift_ids'" "$E_JVM_LOG" "$E_SWIFT_LOG"; return
    fi
    [ "$jvm_ids" = "ph-1001,ph-1000,vid-0999" ] || { fail_phase E "listing not newest-first (got '$jvm_ids')" "$E_JVM_LOG" "$E_SWIFT_LOG"; return; }
    grep -q "^newest-first=true" "$E_DIR/swift-photos-result.txt" || { fail_phase E "Swift did not assert newest-first order" "$E_JVM_LOG" "$E_SWIFT_LOG"; return; }
    jvm_cursor="$(grep '^next-cursor=' "$E_DIR/jvm-photos-result.txt" | head -1 | cut -d= -f2)"
    swift_cursor="$(grep '^next-cursor=' "$E_DIR/swift-photos-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_cursor" ] || [ "$jvm_cursor" != "$swift_cursor" ]; then
        fail_phase E "next_cursor mismatch: jvm='$jvm_cursor' swift='$swift_cursor'" "$E_JVM_LOG" "$E_SWIFT_LOG"; return
    fi
    # The video item + its duration must have survived the round-trip.
    grep -q "^video=vid-0999/12345" "$E_DIR/swift-photos-result.txt" || { fail_phase E "video item / duration_ms not received" "$E_JVM_LOG" "$E_SWIFT_LOG"; return; }
    echo "  E1 listing — 3 items newest-first + next_cursor, video+duration . PASS  (cursor=$jvm_cursor)"

    # E2 thumbnails: Swift decoded every JPEG within the <= 32 KiB budget.
    grep -q "^thumbs-ok=true" "$E_DIR/swift-photos-result.txt" || { fail_phase E "Swift did not decode all thumbnails within budget" "$E_JVM_LOG" "$E_SWIFT_LOG"; return; }
    echo "  E2 thumbnails — each id decoded as JPEG, all <= 32 KiB ......... PASS"

    # E3 download: the SHA-256 Swift received must equal the SHA the JVM sent, bytes byte-exact.
    local jvm_dl_sha swift_dl_sha
    jvm_dl_sha="$(grep '^download-sha=' "$E_DIR/jvm-photos-result.txt" | head -1 | cut -d= -f2 | cut -d/ -f1)"
    swift_dl_sha="$(grep '^download-recv=' "$E_DIR/swift-photos-result.txt" | head -1 | cut -d= -f2 | cut -d/ -f1)"
    if [ -z "$jvm_dl_sha" ] || [ "$jvm_dl_sha" != "$swift_dl_sha" ]; then
        fail_phase E "download SHA mismatch: jvm-sent='$jvm_dl_sha' swift-recv='$swift_dl_sha'" "$E_JVM_LOG" "$E_SWIFT_LOG"; return
    fi
    grep -q "^download-bytes-ok=true" "$E_DIR/swift-photos-result.txt" || { fail_phase E "Swift did not verify the downloaded original bytes" "$E_JVM_LOG" "$E_SWIFT_LOG"; return; }
    echo "  E3 download — original via §8.7 engine, hash + bytes verified .. PASS  (sha=${jvm_dl_sha:0:12}…)"
}
phase_e
echo

# =================================================================================================
# Phase F — SMS: conversations + thread + send (client_ref echo, incl empty id) + incoming push.
# =================================================================================================
F_DIR="$(mktemp -d "${TMPDIR:-/tmp}/compote-interop-sms.XXXXXX")"
F_JVM_LOG="$F_DIR/jvm.log"; F_SWIFT_LOG="$F_DIR/swift.log"
echo "[Phase F] sms — conversations + thread + send + incoming over encrypted TLS ..."
echo "  workdir: $F_DIR"
run_scenario "$F_DIR" \
    "app.compote.transport.InteropSmsServerTest" \
    "InteropSmsClientTests" \
    "$F_JVM_LOG" "$F_SWIFT_LOG"

phase_f() {
    [ "$SCENARIO_SWIFT_RC" -eq 0 ] || { fail_phase F "Swift sms test exited non-zero ($SCENARIO_SWIFT_RC)" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    [ "$SCENARIO_JVM_RC"   -eq 0 ] || { fail_phase F "JVM sms test exited non-zero ($SCENARIO_JVM_RC)" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    local f
    for f in jvm-sms-result.txt swift-sms-result.txt; do
        [ -s "$F_DIR/$f" ] || { fail_phase F "missing/empty coordination file: $f" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    done

    # F1 conversations: the thread ids the JVM served must equal the ids Swift received, most-recent-
    # first, with a matching next_cursor.
    local jvm_conv swift_conv jvm_cursor swift_cursor
    jvm_conv="$(grep '^conv-ids=' "$F_DIR/jvm-sms-result.txt" | head -1 | cut -d= -f2)"
    swift_conv="$(grep '^conv-ids=' "$F_DIR/swift-sms-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_conv" ] || [ "$jvm_conv" != "$swift_conv" ]; then
        fail_phase F "conversation id mismatch: jvm='$jvm_conv' swift='$swift_conv'" "$F_JVM_LOG" "$F_SWIFT_LOG"; return
    fi
    [ "$jvm_conv" = "t-100,t-200" ] || { fail_phase F "conversations not most-recent-first (got '$jvm_conv')" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    grep -q "^conv-order-ok=true" "$F_DIR/swift-sms-result.txt" || { fail_phase F "Swift did not assert most-recent-first order" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    jvm_cursor="$(grep '^conv-next-cursor=' "$F_DIR/jvm-sms-result.txt" | head -1 | cut -d= -f2)"
    swift_cursor="$(grep '^conv-next-cursor=' "$F_DIR/swift-sms-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_cursor" ] || [ "$jvm_cursor" != "$swift_cursor" ]; then
        fail_phase F "conv next_cursor mismatch: jvm='$jvm_cursor' swift='$swift_cursor'" "$F_JVM_LOG" "$F_SWIFT_LOG"; return
    fi
    echo "  F1 conversations — 2 most-recent-first + next_cursor, fields byte-exact . PASS  (cursor=$jvm_cursor)"

    # F2 thread: the thread_id + message ids the JVM served must equal what Swift received, in order.
    local jvm_tid swift_tid jvm_mids swift_mids
    jvm_tid="$(grep '^thread-id=' "$F_DIR/jvm-sms-result.txt" | head -1 | cut -d= -f2)"
    swift_tid="$(grep '^thread-id=' "$F_DIR/swift-sms-result.txt" | head -1 | cut -d= -f2)"
    [ -n "$jvm_tid" ] && [ "$jvm_tid" = "$swift_tid" ] && [ "$jvm_tid" = "t-100" ] \
        || { fail_phase F "thread_id mismatch: jvm='$jvm_tid' swift='$swift_tid'" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    jvm_mids="$(grep '^thread-msg-ids=' "$F_DIR/jvm-sms-result.txt" | head -1 | cut -d= -f2)"
    swift_mids="$(grep '^thread-msg-ids=' "$F_DIR/swift-sms-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_mids" ] || [ "$jvm_mids" != "$swift_mids" ]; then
        fail_phase F "thread message id mismatch: jvm='$jvm_mids' swift='$swift_mids'" "$F_JVM_LOG" "$F_SWIFT_LOG"; return
    fi
    grep -q "^thread-order-ok=true" "$F_DIR/swift-sms-result.txt" || { fail_phase F "Swift did not assert thread most-recent-first + inbound/outbound mix" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    echo "  F2 thread — thread_id echo + 3 msgs (inbound/outbound mix), ordered ..... PASS"

    # F3 send: both client_refs the Mac minted must be echoed ok=true; cref-A1 with a real id, cref-A2
    # with an EMPTY id (the Mac correlates purely by client_ref).
    grep -q "^send-A1=cref-A1/m-sent-9001/true" "$F_DIR/swift-sms-result.txt" || { fail_phase F "Swift did not correlate cref-A1 -> SmsSendResult{id,ok}" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    grep -q "^send-A2-empty-id=cref-A2//true" "$F_DIR/swift-sms-result.txt" || { fail_phase F "Swift did not accept the empty-id SmsSendResult for cref-A2" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    grep -q "^send-results=cref-A1:m-sent-9001:true,cref-A2::true" "$F_DIR/jvm-sms-result.txt" || { fail_phase F "JVM did not echo both client_refs (incl empty id)" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    echo "  F3 send — client_ref echoed ok (cref-A1 real id, cref-A2 EMPTY id) ...... PASS"

    # F4 incoming: the pushed SmsIncoming message id + fields Swift decoded must match what JVM sent.
    local jvm_inc
    jvm_inc="$(grep '^incoming-id=' "$F_DIR/jvm-sms-result.txt" | head -1 | cut -d= -f2)"
    [ -n "$jvm_inc" ] || { fail_phase F "JVM did not record the pushed incoming id" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    grep -q "^incoming=$jvm_inc/On my way 🚗/true/0" "$F_DIR/swift-sms-result.txt" || { fail_phase F "Swift did not decode the SmsIncoming push byte-exact" "$F_JVM_LOG" "$F_SWIFT_LOG"; return; }
    echo "  F4 incoming — SmsIncoming{message} push decoded byte-exact ............... PASS  (id=$jvm_inc)"
}
phase_f
echo

# =================================================================================================
# Phase G — contacts: list (alphabetical) + search (filtered) + detail (fields + avatar <= 16 KiB).
# =================================================================================================
G_DIR="$(mktemp -d "${TMPDIR:-/tmp}/compote-interop-contacts.XXXXXX")"
G_JVM_LOG="$G_DIR/jvm.log"; G_SWIFT_LOG="$G_DIR/swift.log"
echo "[Phase G] contacts — list + search + detail over encrypted TLS ..."
echo "  workdir: $G_DIR"
run_scenario "$G_DIR" \
    "app.compote.transport.InteropContactsServerTest" \
    "InteropContactsClientTests" \
    "$G_JVM_LOG" "$G_SWIFT_LOG"

phase_g() {
    [ "$SCENARIO_SWIFT_RC" -eq 0 ] || { fail_phase G "Swift contacts test exited non-zero ($SCENARIO_SWIFT_RC)" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    [ "$SCENARIO_JVM_RC"   -eq 0 ] || { fail_phase G "JVM contacts test exited non-zero ($SCENARIO_JVM_RC)" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    local f
    for f in jvm-contacts-result.txt swift-contacts-result.txt; do
        [ -s "$G_DIR/$f" ] || { fail_phase G "missing/empty coordination file: $f" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    done

    # G1 list: the contact ids the JVM served must equal the ids Swift received, alphabetical by
    # display_name, with a matching non-empty next_cursor.
    local jvm_ids swift_ids jvm_cursor swift_cursor
    jvm_ids="$(grep '^list-ids=' "$G_DIR/jvm-contacts-result.txt" | head -1 | cut -d= -f2)"
    swift_ids="$(grep '^list-ids=' "$G_DIR/swift-contacts-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_ids" ] || [ "$jvm_ids" != "$swift_ids" ]; then
        fail_phase G "list id mismatch: jvm='$jvm_ids' swift='$swift_ids'" "$G_JVM_LOG" "$G_SWIFT_LOG"; return
    fi
    [ "$jvm_ids" = "c-1,c-2,c-3" ] || { fail_phase G "contacts not alphabetical (got '$jvm_ids')" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    grep -q "^list-order-ok=true" "$G_DIR/swift-contacts-result.txt" || { fail_phase G "Swift did not assert alphabetical order" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    jvm_cursor="$(grep '^list-next-cursor=' "$G_DIR/jvm-contacts-result.txt" | head -1 | cut -d= -f2)"
    swift_cursor="$(grep '^list-next-cursor=' "$G_DIR/swift-contacts-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_cursor" ] || [ "$jvm_cursor" != "$swift_cursor" ]; then
        fail_phase G "list next_cursor mismatch: jvm='$jvm_cursor' swift='$swift_cursor'" "$G_JVM_LOG" "$G_SWIFT_LOG"; return
    fi
    echo "  G1 list — 3 contacts alphabetical + next_cursor, fields byte-exact ...... PASS  (cursor=$jvm_cursor)"

    # G2 search: the JVM-filtered ids must equal what Swift received, be a proper subset, and Swift
    # must have verified every returned contact matches the query.
    local jvm_sids swift_sids
    jvm_sids="$(grep '^search-ids=' "$G_DIR/jvm-contacts-result.txt" | head -1 | cut -d= -f2)"
    swift_sids="$(grep '^search-ids=' "$G_DIR/swift-contacts-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_sids" ] || [ "$jvm_sids" != "$swift_sids" ]; then
        fail_phase G "search id mismatch: jvm='$jvm_sids' swift='$swift_sids'" "$G_JVM_LOG" "$G_SWIFT_LOG"; return
    fi
    [ "$jvm_sids" = "c-3" ] || { fail_phase G "search returned wrong subset (got '$jvm_sids', expected c-3)" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    grep -q "^search-only-matching=true" "$G_DIR/swift-contacts-result.txt" || { fail_phase G "Swift did not assert only-matching contacts returned" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    echo "  G2 search — query 'clark' -> filtered subset (c-3 only), matches asserted PASS"

    # G3 detail: the requested id must echo, all phones/emails/org survive, and the avatar_thumb must
    # be identical size on both sides, within the <= 16 KiB budget, and have decoded on the Mac.
    local jvm_did swift_did jvm_av swift_av
    jvm_did="$(grep '^detail-id=' "$G_DIR/jvm-contacts-result.txt" | head -1 | cut -d= -f2)"
    swift_did="$(grep '^detail-id=' "$G_DIR/swift-contacts-result.txt" | head -1 | cut -d= -f2)"
    [ -n "$jvm_did" ] && [ "$jvm_did" = "$swift_did" ] && [ "$jvm_did" = "c-1" ] \
        || { fail_phase G "detail id mismatch: jvm='$jvm_did' swift='$swift_did'" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    grep -q "^detail-phones=2" "$G_DIR/swift-contacts-result.txt" || { fail_phase G "Swift did not receive both phones" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    grep -q "^detail-emails=1" "$G_DIR/swift-contacts-result.txt" || { fail_phase G "Swift did not receive the email" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    grep -q "^detail-org=Acme Corp" "$G_DIR/swift-contacts-result.txt" || { fail_phase G "Swift did not receive the org" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    jvm_av="$(grep '^avatar-bytes=' "$G_DIR/jvm-contacts-result.txt" | head -1 | cut -d= -f2)"
    swift_av="$(grep '^avatar-bytes=' "$G_DIR/swift-contacts-result.txt" | head -1 | cut -d= -f2)"
    if [ -z "$jvm_av" ] || [ "$jvm_av" != "$swift_av" ]; then
        fail_phase G "avatar_thumb size mismatch: jvm='$jvm_av' swift='$swift_av'" "$G_JVM_LOG" "$G_SWIFT_LOG"; return
    fi
    if [ "$jvm_av" -le 0 ] || [ "$jvm_av" -gt 16384 ]; then
        fail_phase G "avatar_thumb outside budget (0, 16384]: $jvm_av bytes" "$G_JVM_LOG" "$G_SWIFT_LOG"; return
    fi
    grep -q "^avatar-ok=true" "$G_DIR/swift-contacts-result.txt" || { fail_phase G "Swift did not decode the avatar_thumb JPEG" "$G_JVM_LOG" "$G_SWIFT_LOG"; return; }
    echo "  G3 detail — all phones/emails/org + avatar JPEG decoded <= 16 KiB ....... PASS  (avatar=${jvm_av}B)"
}
phase_g
echo

# =================================================================================================
# Summary
# =================================================================================================
echo "== summary =="
if [ "$FAILED" -eq 0 ]; then
    echo "Phase A (raw mutual TLS + DER parity) .................. PASS"
    echo "Phase B (discover / SAS pair / reconnect / session) ... PASS"
    echo "         live SAS (byte-identical both stacks): ${B_SAS:-?}"
    echo "Phase C (QR-token pairing) ............................ PASS"
    echo "Phase D (file transfer: round-trip + resume, §8.7) ... PASS"
    echo "Phase E (photos: listing + thumbnails + download, §8.8) PASS"
    echo "Phase F (sms: conversations + thread + send + incoming) . PASS"
    echo "Phase G (contacts: list + search + detail, §8.10) ..... PASS"
    echo
    echo "RESULT: PASS — JVM <-> Swift complete the full M1 sequence over localhost"
    exit 0
else
    echo
    echo "RESULT: FAIL — see phase failures above"
    exit 1
fi
