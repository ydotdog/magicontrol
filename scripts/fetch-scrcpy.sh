#!/bin/bash
# Download the scrcpy server (Genymobile/scrcpy, Apache-2.0) that MagiHost runs on Android phones.
# It is pushed to the phone over adb at every start; nothing is installed there.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="5.0.1"
SHA256="764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536"
DEST="$ROOT/vendor/scrcpy/scrcpy-server-v$VERSION"
check() { [ -f "$DEST" ] && [ "$(shasum -a 256 "$DEST" | cut -d' ' -f1)" = "$SHA256" ]; }
if ! check; then
  mkdir -p "$(dirname "$DEST")"
  curl -fL --retry 3 -o "$DEST.part" "https://github.com/Genymobile/scrcpy/releases/download/v$VERSION/scrcpy-server-v$VERSION"
  mv "$DEST.part" "$DEST"
  check || { echo "scrcpy-server checksum mismatch" >&2; rm -f "$DEST"; exit 1; }
fi
echo "$DEST"
