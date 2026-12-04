#!/bin/bash
# Build magi-mcp (lets an AI operate the devices through MagiHost) and install it to ~/.local/bin.
# For the cloud gateway on a Linux server, use scripts/deploy-gateway.sh instead.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/mcp"
cargo build --release
DEST="${1:-$HOME/.local/bin}"
mkdir -p "$DEST"
cp target/release/magi-mcp "$DEST/magi-mcp"
echo "Installed $DEST/magi-mcp"
