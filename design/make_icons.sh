#!/bin/zsh
# Renders the app icon from design/icon-light.svg and design/icon-dark.svg.
# Needs rsvg-convert (brew install librsvg).
set -euo pipefail
cd "$(dirname "$0")/.."
ASSETS=QuickGif/Resources/Assets.xcassets

for size in 16 32 128 256 512; do
  rsvg-convert -w $size -h $size design/icon-light.svg -o $ASSETS/AppIcon.appiconset/icon_${size}x${size}.png
  rsvg-convert -w $((size * 2)) -h $((size * 2)) design/icon-light.svg -o $ASSETS/AppIcon.appiconset/icon_${size}x${size}@2x.png
done

# Dark artwork, kept for an Icon Composer (.icon) version on macOS 26, which can switch icons
# with the system appearance. Asset-catalog app icons on macOS have no dark variant.
rsvg-convert -w 1024 -h 1024 design/icon-dark.svg -o design/icon-dark.png
rsvg-convert -w 1024 -h 1024 design/icon-light.svg -o design/icon-light.png
