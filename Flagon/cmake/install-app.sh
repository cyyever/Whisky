#!/bin/bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <app-bundle-path>" >&2
    exit 1
fi

APP_BUNDLE="$1"

if pgrep -f '/Applications/Flagon.app/Contents/MacOS/Flagon' >/dev/null 2>&1; then
    echo "=== Quitting running Flagon before replacing ==="
    osascript -e 'tell application "Flagon" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5; do
        pgrep -f '/Applications/Flagon.app/Contents/MacOS/Flagon' >/dev/null 2>&1 || break
        sleep 1
    done
fi

rm -rf /Applications/Flagon.app
cp -R "$APP_BUNDLE" /Applications/Flagon.app

sha="$(/usr/libexec/PlistBuddy -c 'Print :FlagonBuildSHA' /Applications/Flagon.app/Contents/Info.plist 2>/dev/null || echo unknown)"
stamp="$(/usr/libexec/PlistBuddy -c 'Print :FlagonBuildDate' /Applications/Flagon.app/Contents/Info.plist 2>/dev/null || echo unknown)"
echo "=== Installed Flagon.app (${sha}, ${stamp}) to /Applications/Flagon.app ==="
