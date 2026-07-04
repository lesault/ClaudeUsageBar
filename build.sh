#!/bin/bash
# Builds ClaudeUsageBar.app (a native menu-bar app) from Core.swift + main.swift,
# installs it to ~/Applications, and installs/refreshes its launchd agent.
# No third-party dependencies — Apple toolchain only.
set -euo pipefail
cd "$(dirname "$0")"

APP="ClaudeUsageBar.app"
DEST="$HOME/Applications"
BUNDLE="$DEST/$APP"
BIN_DIR="$BUNDLE/Contents/MacOS"
LABEL="local.claudeusagebar"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

echo "› Compiling…"
mkdir -p "$BIN_DIR"
swiftc -O Core.swift main.swift -o "$BIN_DIR/ClaudeUsageBar"

echo "› Writing Info.plist…"
cat > "$BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ClaudeUsageBar</string>
  <key>CFBundleDisplayName</key><string>Claude Usage</string>
  <key>CFBundleIdentifier</key><string>local.claudeusagebar</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleExecutable</key><string>ClaudeUsageBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict>
</plist>
PLIST

# Ad-hoc code signature. Note: the one-time Keychain "Always Allow" is granted to
# /usr/bin/security (a stable Apple-signed binary), NOT to this app, so signing does
# not affect the prompt — but a *failed* sign would ship a broken bundle, so don't
# mask the error: let `set -e` abort and verify the result.
echo "› Signing (ad-hoc)…"
codesign --force --sign - "$BUNDLE"
codesign --verify --strict "$BUNDLE"

echo "› Installing launchd agent ($LABEL)…"
mkdir -p "$HOME/Library/LaunchAgents"
# Generated from $BIN_DIR so it works for any user / $HOME (no hardcoded path).
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN_DIR/ClaudeUsageBar</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
PLIST

# Start (first install) or restart with the freshly built binary (rebuild). Running
# `open` here instead would spawn a *second* instance alongside the launchd copy.
DOMAIN="gui/$(id -u)"
echo "› Starting…"
if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    launchctl kickstart -k "$DOMAIN/$LABEL"
else
    launchctl bootstrap "$DOMAIN" "$PLIST"
fi

echo "✓ Installed & running: $BUNDLE"
echo "  After a rebuild it is restarted automatically."
echo "  Manual bounce:  launchctl kickstart -k $DOMAIN/$LABEL"
