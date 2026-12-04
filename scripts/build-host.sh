#!/bin/bash
# Build MagiHost.app (menu bar host) and install it to ~/Applications.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/link/out/macos/libmagilink.a"
if [ ! -f "$LIB" ] || [ "$ROOT/link/src/lib.rs" -nt "$LIB" ] || [ "$ROOT/link/Cargo.lock" -nt "$LIB" ] || [ "$ROOT/link/Cargo.toml" -nt "$LIB" ]; then
  "$ROOT/link/build.sh"
fi
cd "$ROOT/host"
# SwiftPM does not notice a rebuilt libmagilink.a, so relink whenever the library is newer.
[ "$ROOT/link/out/macos/libmagilink.a" -nt .build/release/MagiHost ] && rm -f .build/release/MagiHost
swift build -c release
APP="$ROOT/build/MagiHost.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/MagiHost "$APP/Contents/MacOS/MagiHost"
# magi-mcp rides inside the app: the "AI 接入" menu points AI apps at this copy.
(cd "$ROOT/mcp" && cargo build --release)
cp "$ROOT/mcp/target/release/magi-mcp" "$APP/Contents/MacOS/magi-mcp"
# Android control: the scrcpy server that gets pushed to the phone (version must match AndroidTarget).
cp "$("$ROOT/scripts/fetch-scrcpy.sh" | tail -1)" "$APP/Contents/Resources/scrcpy-server"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dog.y.magicontrol.host</string>
  <key>CFBundleName</key><string>MagiHost</string>
  <key>CFBundleDisplayName</key><string>MagiHost</string>
  <key>CFBundleExecutable</key><string>MagiHost</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>MagiHost 通过局域网与 iPhone 上的 MagiControl 通信。</string>
  <key>NSBonjourServices</key><array><string>_magicontrol._tcp</string></array>
</dict></plist>
PLIST
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ && !found { print $2; found=1 }')}"
if [ -n "$IDENTITY" ]; then
  codesign --force --options runtime --sign "$IDENTITY" "$APP/Contents/MacOS/magi-mcp"
  codesign --force --options runtime --sign "$IDENTITY" "$APP"
else
  codesign --force --sign - "$APP/Contents/MacOS/magi-mcp"
  codesign --force --sign - "$APP"
fi
DEST="$HOME/Applications/MagiHost.app"
mkdir -p "$HOME/Applications"
pkill -x MagiHost 2>/dev/null || true
rm -rf "$DEST"
cp -R "$APP" "$DEST"
echo "Installed $DEST (signed with: ${IDENTITY:-ad-hoc})"
echo "Start it with: open \"$DEST\""
