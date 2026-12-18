#!/bin/bash
# Refreshes the README screenshots from the made-up demo home only. Never from your own setup.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d /tmp/readmeshots.XXXX)
trap 'rm -rf "$tmp"' EXIT
scripts/shots.sh "$tmp" >/dev/null
mkdir -p docs/screenshots
for pair in menu:menu checkup:checkup feed-diff:feed context-origin:context inventory-off:inventory; do
  for mode in light dark; do
    src="$tmp/demo/${pair%%:*}-$mode.png" dst="docs/screenshots/${pair#*:}-$mode.png"
    cp "$src" "$dst"
    # Half-size retina is plenty on a web page and keeps the repository small.
    w=$(sips -g pixelWidth "$dst" | awk '/pixelWidth/{print $2}')
    [ "$w" -gt 1600 ] && sips --resampleWidth 1600 "$dst" >/dev/null
  done
done
ls -la docs/screenshots
