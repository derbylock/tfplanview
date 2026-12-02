#!/usr/bin/env bash
# Build tfplanview in release mode and install it into ~/.local/bin.
set -euo pipefail

cd "$(dirname "$0")"

echo "Building release binary…"
swift build -c release

DEST="${INSTALL_DIR:-$HOME/.local/bin}"
mkdir -p "$DEST"
cp .build/release/tfplanview "$DEST/tfplanview"

echo "Installed: $DEST/tfplanview"
echo "Run it inside a terraform folder: tfplanview"
