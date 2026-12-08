#!/bin/bash
# Remove the LaunchAgent and clear the EDID override.
set -euo pipefail

LABEL="io.github.ultrawide-edid-fix"
DEST="$HOME/Library/Application Support/ultrawide-edid-fix"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true

if [[ -x "$DEST/edidfix" && -f "$DEST/edid.bin" ]]; then
    "$DEST/edidfix" reset "$DEST/edid.bin" || true
fi

[[ -f "$AGENT" ]] && rm "$AGENT"
[[ -f "$DEST/edidfix" ]] && rm "$DEST/edidfix"
[[ -f "$DEST/edid.bin" ]] && rm "$DEST/edid.bin"
[[ -d "$DEST" ]] && rmdir "$DEST" 2>/dev/null || true

echo "Uninstalled. The display is back on its own EDID."
