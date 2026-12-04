#!/bin/bash
# Set MagiControl up on this Mac in one go:
#
#   ./scripts/install.sh                  # MagiHost only (control this Mac and Android phones, AI access)
#   ./scripts/install.sh "My iPhone"      # also put the MagiControl app on that iPhone (name or UDID)
#
# It checks what is missing first and says how to get it, then builds and installs everything
# (CHECK_ONLY=1 stops after the check).
# Controlling other iPhones needs WebDriverAgent as well: it is built too when signing is available.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVICE="${1:-}"
MISSING=0
need() { echo "  ✗ $1"; echo "      $2"; MISSING=1; }
ok() { echo "  ✓ $1"; }

echo "==> Checking this Mac"
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] && ok "macOS $(sw_vers -productVersion)" || need "macOS 14 or newer" "Update macOS."
if xcodebuild -version >/dev/null 2>&1; then ok "$(xcodebuild -version | head -1)"
elif xcode-select -p >/dev/null 2>&1 && swift --version >/dev/null 2>&1; then
  ok "Command Line Tools (enough for MagiHost; the iPhone app needs the full Xcode)"
  [ -z "$DEVICE" ] || need "Xcode" "Install Xcode from the App Store, open it once, then: sudo xcode-select -s /Applications/Xcode.app"
else need "Xcode or its Command Line Tools" "Run: xcode-select --install   (the iPhone app needs the full Xcode from the App Store)"; fi
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
if command -v cargo >/dev/null && command -v rustup >/dev/null; then ok "Rust ($(rustc --version | cut -d' ' -f2))"
else need "Rust" "Run: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh   then open a new terminal"; fi
command -v git >/dev/null && ok "git" || need "git" "Run: xcode-select --install"

IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Apple Development' || true)"
if [ -n "$DEVICE" ]; then
  command -v xcodegen >/dev/null && ok "xcodegen" || need "xcodegen" "Run: brew install xcodegen"
  [ -n "$IDENTITY" ] && ok "Signing certificate: $(echo "$IDENTITY" | sed -E 's/.*"(.*)"/\1/')" \
    || need "An Apple Development certificate" "Open Xcode › Settings › Accounts, sign in with your Apple ID, then Manage Certificates › + › Apple Development."
fi
command -v adb >/dev/null && ok "adb (Android phones)" || echo "  – adb not found: only needed for Android phones (brew install android-platform-tools)"
[ "$MISSING" = 0 ] || { echo; echo "Fix the items marked ✗ and run this again."; exit 1; }
[ -z "${CHECK_ONLY:-}" ] || exit 0

echo "==> Building MagiHost (the first build takes a while)"
git -C "$ROOT" submodule update --init --recursive
"$ROOT/scripts/build-host.sh"

if [ -n "$IDENTITY" ] && xcodebuild -version >/dev/null 2>&1; then
  echo "==> Building WebDriverAgent (to control other iPhones)"
  "$ROOT/scripts/build-wda.sh" || echo "    Skipped: other iPhones cannot be controlled until this works (see the README). Everything else is fine."
fi
if [ -n "$DEVICE" ]; then
  echo "==> Building the iPhone app and installing it on $DEVICE"
  "$ROOT/scripts/build-ios.sh" "$DEVICE"
fi

open "$HOME/Applications/MagiHost.app"
cat <<DONE

Done. MagiHost is in the menu bar.
  1. System Settings › Privacy & Security: allow MagiHost under "Screen & System Audio Recording"
     and "Accessibility", then quit and reopen it from the menu bar.
  2. Menu bar › 显示配对二维码, scan it with the iPhone that has the MagiControl app.
  3. To let an AI use your devices: menu bar › AI 接入.
DONE
