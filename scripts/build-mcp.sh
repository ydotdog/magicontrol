#!/bin/bash
# Build magi-mcp (lets an AI operate the devices through MagiHost) and install it to ~/.local/bin.
# To build for a Linux server instead, run `cargo build --release` in mcp/ on that machine.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/mcp"
cargo build --release
DEST="${1:-$HOME/.local/bin}"
mkdir -p "$DEST"
cp target/release/magi-mcp "$DEST/magi-mcp"
echo "Installed $DEST/magi-mcp"
