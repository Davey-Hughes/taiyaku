#!/usr/bin/env bash
# Writes the page-height fixtures: one page 5 wide and 7 high in each format
# taiyaku-read names a page by, so page_height's tests can hold every format
# to its header's height. A gradient drawn here, never a published page.
# Usage: make.sh [out-dir]   (default: the directory holding this script)
# Needs magick (ImageMagick 7), avifenc and cjxl.
set -euo pipefail

out=${1:-$(dirname -- "$0")}

magick -size 5x7 gradient:white-black -strip "$out/page.png"
magick "$out/page.png" -strip -quality 60 "$out/page.jpg"
magick "$out/page.png" -strip "$out/page.gif"
# BMP3: the version-3 header every reader parses.
magick "$out/page.png" -strip BMP3:"$out/page.bmp"
magick "$out/page.png" -strip -compress none "$out/page.tif"
magick "$out/page.png" -strip -define webp:lossless=true "$out/page.webp"
avifenc -q 60 "$out/page.png" "$out/page.avif" >/dev/null
cjxl "$out/page.png" "$out/page.jxl" -q 90 >/dev/null 2>&1
