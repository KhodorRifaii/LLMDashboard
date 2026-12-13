#!/usr/bin/env bash
# Compiles (once) and launches JarvisHUD.app — native macOS side-edge slide drawer
# connected directly to Jarvis (brain switcher, LLM quotas, active agents, per-task tokens & time).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/JarvisHUD.swift"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/jarvis-hud"
APP_DIR="$CACHE_DIR/JarvisHUD.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
PLIST="$APP_DIR/Contents/Info.plist"
BIN="$MACOS_DIR/JarvisHUD"
mkdir -p "$MACOS_DIR"

cat > "$PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>JarvisHUD</string>
  <key>CFBundleDisplayName</key>
  <string>JarvisHUD</string>
  <key>CFBundleIdentifier</key>
  <string>com.khodorrifaii.jarvishud</string>
  <key>CFBundleVersion</key>
  <string>1.0</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleExecutable</key>
  <string>JarvisHUD</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
EOF

if [ ! -x "$BIN" ] || [ "$SRC" -nt "$BIN" ]; then
  echo "Building JarvisHUD.app..." >&2
  swiftc -O -framework AppKit -framework SwiftUI -framework Carbon "$SRC" -o "$BIN"
  codesign --force --sign - "$APP_DIR" >/dev/null 2>&1 || true
fi

pkill -f "JarvisHUD.app/Contents/MacOS/JarvisHUD" 2>/dev/null || true
sleep 0.2
open -n "$APP_DIR"
echo "✓ JarvisHUD.app launched."
