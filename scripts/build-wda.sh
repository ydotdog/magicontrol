#!/bin/bash
# Build WebDriverAgentRunner once (generic iOS) so MagiHost can launch it on any paired iPhone.
# Signs with a local development provisioning profile (wildcard or matching), no Xcode login needed.
# Usage: [TEAM_ID=XXXXXXXXXX] [PROFILE=/path/to.mobileprovision] [WDA_BUNDLE_ID=..] scripts/build-wda.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Pick the first *valid* Apple Development identity and read its team (OU).
HASH="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | grep -m1 'Apple Development' | awk '{print $2}')}"
if [ -z "${TEAM_ID:-}" ]; then
  TEAM_ID=$(security find-certificate -a -c 'Apple Development' -Z -p | awk -v h="$HASH" '
    /^SHA-1 hash:/ {cur=$3} /BEGIN CERTIFICATE/ {grab=(cur==h)} grab {print} /END CERTIFICATE/ {if(grab) exit}' \
    | openssl x509 -noout -subject | sed -nE 's/.*OU ?= ?([A-Z0-9]{10}).*/\1/p')
fi
[ -n "$TEAM_ID" ] || { echo "Set TEAM_ID to your Apple Developer Team ID"; exit 1; }
BUNDLE="${WDA_BUNDLE_ID:-dog.y.magicontrol.WebDriverAgentRunner}"
OUT="$HOME/Library/Application Support/MagiControl/wda"
IDENTITY="$HASH"

# Find a wildcard dev profile for the team.
if [ -z "${PROFILE:-}" ]; then
  for f in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.mobileprovision "$HOME/Library/MobileDevice/Provisioning Profiles/"*.mobileprovision; do
    [ -f "$f" ] || continue
    appid=$(security cms -D -i "$f" 2>/dev/null | plutil -extract Entitlements.application-identifier raw -o - - 2>/dev/null || true)
    if [ "$appid" = "$TEAM_ID.*" ]; then PROFILE="$f"; fi
  done
fi
[ -n "${PROFILE:-}" ] || { echo "No wildcard provisioning profile '$TEAM_ID.*' found (controlling other iPhones needs one, which comes with a paid developer account)."
  echo "  Open any iOS project in Xcode once with your team (automatic signing) so it is downloaded, or pass PROFILE=/path/to.mobileprovision."; exit 1; }
echo "Using profile: $PROFILE"

git -C "$ROOT" submodule update --init vendor/WebDriverAgent
xcodebuild build-for-testing \
  -project "$ROOT/vendor/WebDriverAgent/WebDriverAgent.xcodeproj" \
  -scheme WebDriverAgentRunner -configuration Debug \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$OUT" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE" | tail -n 3

APP="$OUT/Build/Products/Debug-iphoneos/WebDriverAgentRunner-Runner.app"
[ -d "$APP" ] || { echo "Build output missing: $APP"; exit 1; }
cp "$PROFILE" "$APP/embedded.mobileprovision"
ENT="$(mktemp -t wda-ent).plist"
cat > "$ENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>$TEAM_ID.$BUNDLE.xctrunner</string>
  <key>com.apple.developer.team-identifier</key><string>$TEAM_ID</string>
  <key>get-task-allow</key><true/>
  <key>keychain-access-groups</key><array><string>$TEAM_ID.*</string></array>
</dict></plist>
PLIST
# Sign innermost first.
find "$APP" -depth \( -name "*.dylib" -o -name "*.framework" -o -name "*.xctest" \) -print0 | while IFS= read -r -d '' item; do
  codesign --force --sign "$IDENTITY" --timestamp=none --preserve-metadata=identifier "$item" >/dev/null
done
codesign --force --sign "$IDENTITY" --timestamp=none --entitlements "$ENT" "$APP"
codesign --verify --deep --strict "$APP" && echo "Signed $APP"

# A second copy that MagiHost starts directly on the phone (no xcodebuild, so it keeps running when
# the cable is pulled or the host restarts). It must not carry its own copies of the test
# frameworks: started this way, the runner uses the ones on the phone.
ALONE="$OUT/Build/Products/Standalone/WebDriverAgentRunner-Runner.app"
rm -rf "$OUT/Build/Products/Standalone"
mkdir -p "$OUT/Build/Products/Standalone"
cp -R "$APP" "$ALONE"
rm -rf "$ALONE/Frameworks"
find "$ALONE" -depth \( -name "*.dylib" -o -name "*.framework" -o -name "*.xctest" \) -print0 | while IFS= read -r -d '' item; do
  codesign --force --sign "$IDENTITY" --timestamp=none --preserve-metadata=identifier "$item" >/dev/null
done
codesign --force --sign "$IDENTITY" --timestamp=none --entitlements "$ENT" "$ALONE"
codesign --verify --deep --strict "$ALONE" && echo "Signed $ALONE"
ls "$OUT/Build/Products/"*.xctestrun
