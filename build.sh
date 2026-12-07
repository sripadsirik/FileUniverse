#!/bin/bash
# Builds FileUniverse.app. Needs only Apple's free Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple's free Command Line Tools aren't installed yet."
  echo "A window will pop up: click Install, wait for it to finish, then run ./build.sh again."
  xcode-select --install || true
  exit 1
fi

# Load the page in a headless browser first and stop if anything throws or it never finishes loading.
if [ "${SKIP_CHECK:-}" != "1" ] && command -v node >/dev/null 2>&1 && [ -d tests/node_modules ]; then
  echo "Checking the page..."
  (cd tests && node check.mjs --quick) || { echo; echo "The page check failed, so the app wasn't built."; exit 1; }
else
  echo "(Skipping the page check. Turn it on once with: cd tests && npm install)"
fi

APP="FileUniverse.app"
echo "Building ${APP}..."
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
xcrun swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos13.0" -o "${APP}/Contents/MacOS/FileUniverse" FileUniverse.swift
cp Info.plist "${APP}/Contents/Info.plist"
cp -R web "${APP}/Contents/Resources/web"
codesign --force --deep --sign - "${APP}" >/dev/null 2>&1 || true

echo
echo "Done. Start it with:   open ${APP}"
echo "Look for the ✦ in your menu bar to refresh, pick a folder, or quit."
