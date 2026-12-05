#!/usr/bin/env bash
# Builds mac-helper/bin/claudochi-alert. The Info.plist is linked into the
# binary so macOS can ask for Bluetooth permission (a CLI without one is
# killed by TCC the first time it touches CoreBluetooth).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p bin
swiftc -O ClaudochiAlert.swift -o bin/claudochi-alert \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
codesign --force --sign - bin/claudochi-alert
echo "built $(pwd)/bin/claudochi-alert"
