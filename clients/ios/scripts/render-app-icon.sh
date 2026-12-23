#!/usr/bin/env bash
set -euo pipefail

IOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "${IOS_DIR}/../.." && pwd)"
SRC_ROOT="${IOS_DIR}/Resources/AppIcon"
ASSETS_DIR="${IOS_DIR}/App/Assets.xcassets"
RESVG_DIR="${REPO_DIR}/web/node_modules/@resvg/resvg-js"
if [[ ! -d "${RESVG_DIR}" ]] && command -v git >/dev/null 2>&1; then
  GIT_COMMON_DIR="$(git -C "${REPO_DIR}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  if [[ -n "${GIT_COMMON_DIR}" && -d "${GIT_COMMON_DIR}/../web/node_modules/@resvg/resvg-js" ]]; then
    RESVG_DIR="${GIT_COMMON_DIR}/../web/node_modules/@resvg/resvg-js"
  fi
fi
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)
      FORCE=1
      ;;
    *)
      echo "usage: $(basename "$0") [--force]" >&2
      exit 2
      ;;
  esac
  shift
done

# A try app's icon: four colours that stand in for the four reds of the SVG sources, in the order
# below. Unset or empty renders the regular icons.
TRY_ICON="${TAIYAKU_TRY_ICON:-}"
TRY_ICON_PATTERN='^#[0-9a-fA-F]{6}(,#[0-9a-fA-F]{6}){3}$'
if [[ -n "${TRY_ICON}" && ! "${TRY_ICON}" =~ ${TRY_ICON_PATTERN} ]]; then
  echo "error: TAIYAKU_TRY_ICON must be four #rrggbb colours joined by commas, got: ${TRY_ICON}" >&2
  exit 2
fi
IFS=, read -r -a TRY_COLOURS <<<"${TRY_ICON}"

# A colour change alters no source file, so the PNGs' ages cannot show it: the colour they are in is
# kept here. No record counts as another colour, since a render cut short leaves none.
COLOUR_FILE="${IOS_DIR}/.build/app-icon-colour"
if [[ ! -f "${COLOUR_FILE}" || "$(cat "${COLOUR_FILE}")" != "${TRY_ICON}" ]]; then
  FORCE=1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/taiyaku-app-icon.XXXXXX")"
# The PNG being written, beside the one it replaces. Left behind, it would be a new file in the checkout,
# and scripts/try-app.mjs builds the regular app from an unchanged one only.
STAGED_PNG=""
trap 'rm -rf "${TMP_DIR:?}"; [[ -z "${STAGED_PNG}" ]] || rm -f "${STAGED_PNG:?}"' EXIT

rasterize_svg() {
  local svg_path="$1"
  local size="$2"
  local raw_png="$3"

  if command -v node >/dev/null 2>&1 && [[ -d "${RESVG_DIR}" ]]; then
    node -e '
      const fs = require("node:fs");
      const { Resvg } = require(process.argv[1]);
      const svg = fs.readFileSync(process.argv[2], "utf8");
      const size = Number(process.argv[3]);
      const png = new Resvg(svg, { fitTo: { mode: "width", value: size } }).render().asPng();
      fs.writeFileSync(process.argv[4], png);
    ' "${RESVG_DIR}" "${svg_path}" "${size}" "${raw_png}"
  elif command -v rsvg-convert >/dev/null 2>&1; then
    rsvg-convert -w "${size}" -h "${size}" "${svg_path}" -o "${raw_png}"
  else
    echo "error: SVG renderer required: install librsvg (brew install librsvg) or run pnpm -C web install" >&2
    exit 1
  fi
}

strip_alpha() {
  local raw_png="$1"
  local out_png="$2"

  # iOS App Icons must be strictly opaque RGB PNGs without an alpha channel.
  if command -v magick >/dev/null 2>&1; then
    magick "${raw_png}" -alpha remove -alpha off -depth 8 -strip "PNG24:${out_png}"
  else
    swift - "${raw_png}" "${out_png}" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let srcURL = URL(fileURLWithPath: CommandLine.arguments[1])
let dstURL = URL(fileURLWithPath: CommandLine.arguments[2])

guard let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    fputs("error: failed to read \(srcURL.path)\n", stderr)
    exit(1)
}

let width = image.width
let height = image.height
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
) else {
    fputs("error: failed to create opaque RGB context\n", stderr)
    exit(1)
}

ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
guard let opaqueImage = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(dstURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("error: failed to encode \(dstURL.path)\n", stderr)
    exit(1)
}

CGImageDestinationAddImage(dest, opaqueImage, nil)
if !CGImageDestinationFinalize(dest) {
    fputs("error: failed to write \(dstURL.path)\n", stderr)
    exit(1)
}
SWIFT
  fi
}

render_png() {
  local svg_path="$1"
  local size="$2"
  local out_png="$3"

  if [[ "${FORCE}" -eq 0 && -s "${out_png}" && "${out_png}" -nt "${svg_path}" && "${out_png}" -nt "${BASH_SOURCE[0]}" ]]; then
    return 0
  fi

  local out_dir stem
  out_dir="$(dirname "${out_png}")"
  stem="$(basename "${out_png}" .png)"
  local raw_png="${TMP_DIR}/${stem}-${size}-raw.png"

  if [[ -n "${TRY_ICON}" ]]; then
    local recoloured="${TMP_DIR}/${stem}.svg"
    sed -e "s/#bf3c21/${TRY_COLOURS[0]}/g" \
      -e "s/#b0361d/${TRY_COLOURS[1]}/g" \
      -e "s/#9b2c15/${TRY_COLOURS[2]}/g" \
      -e "s/#ff9d88/${TRY_COLOURS[3]}/g" \
      "${svg_path}" >"${recoloured}"
    svg_path="${recoloured}"
  fi

  mkdir -p "${out_dir}"
  STAGED_PNG="$(mktemp "${out_dir}/.${stem}.tmp.XXXXXX")"
  rasterize_svg "${svg_path}" "${size}" "${raw_png}"
  strip_alpha "${raw_png}" "${STAGED_PNG}"
  mv -f "${STAGED_PNG}" "${out_png}"
}

render_icon_set() {
  local key="$1"
  local appiconset_name="$2"
  local src_dir="${SRC_ROOT}/${key}"
  local icon_dir="${ASSETS_DIR}/${appiconset_name}.appiconset"
  local preview_dir="${ASSETS_DIR}/AppIconPreview-${key}.imageset"

  render_png "${src_dir}/light.svg" 1024 "${icon_dir}/AppIcon-Light.png"
  render_png "${src_dir}/dark.svg" 1024 "${icon_dir}/AppIcon-Dark.png"
  render_png "${src_dir}/tinted.svg" 1024 "${icon_dir}/AppIcon-Tinted.png"

  render_png "${src_dir}/light.svg" 192 "${preview_dir}/preview-light.png"
  render_png "${src_dir}/dark.svg" 192 "${preview_dir}/preview-dark.png"
}

render_fixed_icon_set() {
  local source_key="$1"
  local fixed_variant="$2"
  local appiconset_name="$3"
  local preview_key="$4"
  local src_dir="${SRC_ROOT}/${source_key}"
  local icon_dir="${ASSETS_DIR}/${appiconset_name}.appiconset"
  local preview_dir="${ASSETS_DIR}/AppIconPreview-${preview_key}.imageset"

  render_png "${src_dir}/${fixed_variant}.svg" 1024 "${icon_dir}/AppIcon-Light.png"
  render_png "${src_dir}/${fixed_variant}.svg" 1024 "${icon_dir}/AppIcon-Dark.png"
  render_png "${src_dir}/tinted.svg" 1024 "${icon_dir}/AppIcon-Tinted.png"

  render_png "${src_dir}/${fixed_variant}.svg" 192 "${preview_dir}/preview.png"
}

# Gone until the last PNG is written, so a mix of colours is never taken for one.
rm -f "${COLOUR_FILE:?}"

render_icon_set "shubun" "AppIcon"
render_fixed_icon_set "shubun" "light" "AppIconShubunLight" "shubunLight"
render_fixed_icon_set "shubun" "dark" "AppIconShubunDark" "shubunDark"
render_icon_set "hakubun" "AppIconHakubun"
render_fixed_icon_set "hakubun" "light" "AppIconHakubunLight" "hakubunLight"
render_fixed_icon_set "hakubun" "dark" "AppIconHakubunDark" "hakubunDark"
render_icon_set "shuhaku" "AppIconShuhaku"
render_fixed_icon_set "shuhaku" "light" "AppIconShuhakuLight" "shuhakuLight"
render_fixed_icon_set "shuhaku" "dark" "AppIconShuhakuDark" "shuhakuDark"
render_icon_set "bookplate" "AppIconBookplate"
render_fixed_icon_set "bookplate" "light" "AppIconBookplateLight" "bookplateLight"
render_fixed_icon_set "bookplate" "dark" "AppIconBookplateDark" "bookplateDark"

mkdir -p "$(dirname "${COLOUR_FILE}")"
printf '%s\n' "${TRY_ICON}" >"${COLOUR_FILE}"
