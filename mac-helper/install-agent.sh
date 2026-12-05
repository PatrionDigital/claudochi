#!/usr/bin/env bash
# Runs `claudochi-alert watch <folders>` at login via launchd.
#   ./install-agent.sh ~/Projects/MEIDAIMAE/.claudochi [more folders...]
# Logs: ~/Library/Logs/claudochi-alert.log
# Remove: launchctl bootout gui/$(id -u)/com.patriondigital.claudochi-alert
set -euo pipefail
cd "$(dirname "$0")"
[ $# -ge 1 ] || { echo "usage: $0 <folder> [folder...]"; exit 2; }
[ -x bin/claudochi-alert ] || ./build.sh
BIN="$(pwd)/bin/claudochi-alert"
LABEL=com.patriondigital.claudochi-alert
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
ARGS="<string>$BIN</string><string>watch</string>"
for f in "$@"; do ARGS="$ARGS<string>$(cd "$f" 2>/dev/null && pwd || echo "$f")</string>"; done
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key><array>$ARGS</array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardErrorPath</key><string>$HOME/Library/Logs/claudochi-alert.log</string>
</dict>
</plist>
PL
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed $PLIST"
