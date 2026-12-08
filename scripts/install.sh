#!/bin/bash
# Install edidfix as a per-user LaunchAgent that keeps the EDID override applied.
# Usage: ./scripts/install.sh path/to/patched.bin
set -euo pipefail

EDID="${1:-}"
if [[ -z "$EDID" || ! -f "$EDID" ]]; then
    echo "usage: $0 path/to/patched.bin" >&2
    exit 2
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="io.github.ultrawide-edid-fix"
DEST="$HOME/Library/Application Support/ultrawide-edid-fix"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/ultrawide-edid-fix.log"

make -C "$ROOT" build/edidfix >/dev/null

mkdir -p "$DEST" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
install -m 755 "$ROOT/build/edidfix" "$DEST/edidfix"
install -m 644 "$EDID" "$DEST/edid.bin"

# Validate before wiring it up to run at login.
"$DEST/edidfix" apply "$DEST/edid.bin"

sed -e "s|@LABEL@|$LABEL|g" \
    -e "s|@BIN@|$DEST/edidfix|g" \
    -e "s|@EDID@|$DEST/edid.bin|g" \
    -e "s|@LOG@|$LOG|g" \
    "$ROOT/launchd/agent.plist.in" > "$AGENT"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT"

echo "Installed. The override is re-applied at login, on wake, and when the display reconnects."
echo "Log: $LOG"
