#!/bin/zsh
# Builds LidAwake.app and installs it to /Applications.
set -euo pipefail
cd "${0:A:h}"

APP=build/LidAwake.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O -swift-version 5 \
  -target arm64-apple-macos13.0 \
  -framework AppKit -framework IOKit -framework ServiceManagement \
  Sources/main.swift -o "$APP/Contents/MacOS/LidAwake"

codesign --force --sign - "$APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x LidAwake 2>/dev/null || true
  sleep 1
  rm -rf /Applications/LidAwake.app
  cp -R "$APP" /Applications/
  open /Applications/LidAwake.app
  echo "Installed to /Applications/LidAwake.app"
fi
