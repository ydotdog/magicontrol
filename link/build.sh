#!/bin/bash
# Build libmagilink.a for macOS (host) and iOS (app) into link/out/<platform>/.
set -euo pipefail
cd "$(dirname "$0")"
export IPHONEOS_DEPLOYMENT_TARGET=17.0 MACOSX_DEPLOYMENT_TARGET=14.0
# The host library is built for the Mac this runs on (Apple silicon or Intel).
case "$(uname -m)" in arm64) MAC=aarch64-apple-darwin ;; *) MAC=x86_64-apple-darwin ;; esac
for pair in "$MAC:macos" "aarch64-apple-ios:ios"; do
  triple=${pair%%:*}; plat=${pair##*:}
  rustup target add "$triple" >/dev/null 2>&1 || true
  cargo build --release --lib --target "$triple"
  mkdir -p "out/$plat"
  cp "target/$triple/release/libmagilink.a" "out/$plat/"
done
ls -lh out/*/libmagilink.a
