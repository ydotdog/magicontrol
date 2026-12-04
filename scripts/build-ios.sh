#!/bin/bash
# Build the MagiControl iOS app and (optionally) install it on a device.
# Usage: scripts/build-ios.sh [DEVICE_NAME_OR_UDID]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HASH="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | grep -m1 'Apple Development' | awk '{print $2}')}"
if [ -z "${TEAM_ID:-}" ]; then
  TEAM_ID=$(security find-certificate -a -c 'Apple Development' -Z -p | awk -v h="$HASH" '
    /^SHA-1 hash:/ {cur=$3} /BEGIN CERTIFICATE/ {grab=(cur==h)} grab {print} /END CERTIFICATE/ {if(grab) exit}' \
    | openssl x509 -noout -subject | sed -nE 's/.*OU ?= ?([A-Z0-9]{10}).*/\1/p')
fi
BUNDLE="${APP_BUNDLE_ID:-dog.y.magicontrol}"
if [ -z "${PROFILE:-}" ]; then
  for f in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.mobileprovision "$HOME/Library/MobileDevice/Provisioning Profiles/"*.mobileprovision; do
    [ -f "$f" ] || continue
    appid=$(security cms -D -i "$f" 2>/dev/null | plutil -extract Entitlements.application-identifier raw -o - - 2>/dev/null || true)
    if [ "$appid" = "$TEAM_ID.*" ] || [ "$appid" = "$TEAM_ID.$BUNDLE" ]; then PROFILE="$f"; fi
  done
fi
[ -n "${PROFILE:-}" ] || { echo "No development provisioning profile for team $TEAM_ID covers this app."
  echo "  Paid developer account: open any iOS project in Xcode once with your team (automatic signing) so the wildcard profile is downloaded."
  echo "  Free Apple ID: create an empty iOS app in Xcode with a bundle ID of your own, run it once on the iPhone, then pass that ID: APP_BUNDLE_ID=your.bundle.id scripts/build-ios.sh ..."; exit 1; }

LIB="$ROOT/link/out/ios/libmagilink.a"
if [ ! -f "$LIB" ] || [ "$ROOT/link/src/lib.rs" -nt "$LIB" ] || [ "$ROOT/link/Cargo.lock" -nt "$LIB" ] || [ "$ROOT/link/Cargo.toml" -nt "$LIB" ]; then
  "$ROOT/link/build.sh"
fi
cd "$ROOT/ios"
command -v xcodegen >/dev/null || { echo "brew install xcodegen"; exit 1; }
xcodegen generate -q
DD="$ROOT/build/ios-dd"
xcodebuild -project MagiControl.xcodeproj -scheme MagiControl -configuration Release \
  -destination generic/platform=iOS -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="$TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE" build 2>&1 \
  | awk '/error:|BUILD (SUCCEEDED|FAILED)/ { print }'
APP="$DD/Build/Products/Release-iphoneos/MagiControl.app"
[ -x "$APP/MagiControl" ] || { echo "Build failed"; exit 1; }
cp "$PROFILE" "$APP/embedded.mobileprovision"
ENT="$(mktemp -t mc-ent).plist"
cat > "$ENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>$TEAM_ID.$BUNDLE</string>
  <key>com.apple.developer.team-identifier</key><string>$TEAM_ID</string>
  <key>get-task-allow</key><true/>
  <key>keychain-access-groups</key><array><string>$TEAM_ID.*</string></array>
</dict></plist>
PLIST
codesign --force --sign "$HASH" --timestamp=none --entitlements "$ENT" "$APP"
codesign --verify --strict "$APP" && echo "Signed $APP"

if [ -n "${1:-}" ]; then
  xcrun devicectl device install app --device "$1" "$APP"
  xcrun devicectl device process launch --device "$1" "$BUNDLE" || true
fi
