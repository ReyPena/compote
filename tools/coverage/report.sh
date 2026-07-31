#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Compote code-coverage baseline harness.
#
# Runs BOTH codebases' unit-test coverage and prints per-module LINE coverage %:
#   Android (JaCoCo) : :core:protocol, :core:transport, :core:session, :app + aggregate
#   macOS   (llvm-cov): CompoteProtocol (hand-written) + CompoteTransport SPM modules
#
# Generated protobuf code (**/gen/**, *.pb.swift, Generated/) is excluded from the
# denominator on both sides so the numbers reflect hand-written prod code the
# 80%-coverage effort will actually target.
#
# Usage:   tools/coverage/report.sh [--android-only|--swift-only]
# Requires: JDK 25 (Temurin), Xcode 26 / Swift 6, python3.
# -----------------------------------------------------------------------------
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ANDROID="$ROOT/android"
SPM="$ROOT/macos/CompoteProtocol"
MODE="${1:-all}"

# Pin the JDK the Gradle toolchain (jvmToolchain(25)) expects, if present.
if [ -z "${JAVA_HOME:-}" ] && [ -x /usr/libexec/java_home ]; then
    JAVA_HOME="$(/usr/libexec/java_home -v 25 2>/dev/null || true)"
    export JAVA_HOME
fi

bar() { printf '%s\n' "------------------------------------------------------------"; }

# --- parse a JaCoCo XML report -> LINE % (missed/covered from the root <report>)
jacoco_pct() { # $1 = xml path  $2 = label
    python3 - "$1" "$2" <<'PY'
import sys, xml.etree.ElementTree as ET
path, label = sys.argv[1], sys.argv[2]
try:
    root = ET.parse(path).getroot()
except Exception as e:
    print(f"  {label:<26} (no report: {e})"); sys.exit(0)
m=c=0
for ctr in root.findall('counter'):
    if ctr.get('type')=='LINE':
        m=int(ctr.get('missed')); c=int(ctr.get('covered'))
tot=m+c
pct=(100.0*c/tot) if tot else 0.0
print(f"  {label:<26} {pct:5.1f}%   ({c}/{tot} lines)")
PY
}

run_android() {
    echo "== Android / JaCoCo =="
    ( cd "$ANDROID" && ./gradlew --console=plain \
        :core:protocol:jacocoTestReport \
        :core:transport:jacocoTestReport \
        :core:session:jacocoTestReport \
        :app:jacocoTestReport \
        jacocoAggregateReport >/dev/null )
    bar
    jacoco_pct "$ANDROID/core/protocol/build/reports/jacoco/test/jacocoTestReport.xml"  ":core:protocol"
    jacoco_pct "$ANDROID/core/transport/build/reports/jacoco/test/jacocoTestReport.xml" ":core:transport"
    jacoco_pct "$ANDROID/core/session/build/reports/jacoco/test/jacocoTestReport.xml"   ":core:session"
    jacoco_pct "$ANDROID/app/build/reports/jacoco/jacocoTestReport/jacocoTestReport.xml" ":app (fullDebug)"
    jacoco_pct "$ANDROID/build/reports/jacoco/aggregate/aggregate.xml"                   "AGGREGATE"
    bar
}

run_swift() {
    echo "== macOS / llvm-cov (SPM: CompoteProtocol) =="
    ( cd "$SPM" && swift test --enable-code-coverage >/dev/null 2>&1 )
    local BIN PROF
    BIN="$(find "$SPM/.build" -name 'CompoteProtocolPackageTests.xctest' -type d | head -1)/Contents/MacOS/CompoteProtocolPackageTests"
    PROF="$(find "$SPM/.build" -name 'default.profdata' | head -1)"
    bar
    # CompoteTransport module: exclude tests, build tree, and everything under Sources/CompoteProtocol.
    printf "  %-26s " ":CompoteTransport"
    xcrun llvm-cov report "$BIN" -instr-profile "$PROF" \
        -ignore-filename-regex="\.build|Tests|Sources/CompoteProtocol" 2>/dev/null \
        | awk '/^TOTAL/{printf "%s   (%d/%d lines)\n", $10, $8-$9, $8}'
    # CompoteProtocol hand-written (FrameCodec): exclude tests, build tree, generated pb, and transport.
    printf "  %-26s " ":CompoteProtocol (hand)"
    xcrun llvm-cov report "$BIN" -instr-profile "$PROF" \
        -ignore-filename-regex="\.build|Tests|Generated|Sources/CompoteTransport" 2>/dev/null \
        | awk '/^TOTAL/{printf "%s   (%d/%d lines)\n", $10, $8-$9, $8}'
    bar
    echo "  NOTE: the Compote app target (Xcode) has NO XCTest bundle — its tests are"
    echo "        CLI --*-selftest runners, so 'xcodebuild test -enableCodeCoverage YES'"
    echo "        fails ('scheme not configured for the test action'). Not measured here."
    echo "        See docs/superpowers/coverage-baseline.md for the remediation proposal."
}

case "$MODE" in
    --android-only) run_android ;;
    --swift-only)   run_swift ;;
    all|"")         run_android; echo; run_swift ;;
    *) echo "usage: $0 [--android-only|--swift-only]" >&2; exit 2 ;;
esac
