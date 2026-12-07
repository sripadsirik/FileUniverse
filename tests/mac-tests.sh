#!/bin/bash
# Builds and runs the Mac app's tests (file tree, live updates, file changes) against a scratch folder.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
xcrun swiftc -swift-version 5 -parse-as-library -D TESTING -target "$(uname -m)-apple-macos13.0" \
  -o "$OUT/mac-tests" FileUniverse.swift tests/MacTests.swift
"$OUT/mac-tests"
