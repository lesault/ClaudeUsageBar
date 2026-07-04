#!/bin/bash
# Compiles and runs the pure-logic tests (Core.swift + Tests.swift) with swiftc.
# No SwiftPM, no XCTest — Apple toolchain only. TZ=UTC pins timezone-dependent
# formatting (Fmt.clock) so the date assertions are deterministic.
set -euo pipefail
cd "$(dirname "$0")"

BIN="$(mktemp -d)/cub-tests"
echo "› Compiling tests…"
swiftc -O Core.swift Tests.swift -o "$BIN"
echo "› Running (TZ=UTC)…"
TZ=UTC "$BIN"
