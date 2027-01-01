#!/bin/bash
# Download only during development/build. No network, font registration or
# downloads are needed on the user's phone. Pin the upstream OpenType file.
set -euo pipefail
cd "$(dirname "$0")/.."
source_path=notofonts/noto-cjk/523d033d6cb47f4a80c58a35753646f5c3608a78/Sans/OTF/SimplifiedChinese/NotoSansCJKsc-Regular.otf
destination=Resources/MioFonts/NotoSansCJKsc-Regular.otf
blob=dc15562470b4f842321894787a0d066879ccff8b
if [[ -f "$destination" && "$(git hash-object --no-filters "$destination")" == "$blob" ]]; then
  exit 0
fi
mkdir -p Resources/MioFonts
tmp="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/mio-font.XXXXXXXX")"
trap 'rm -f "$tmp"' EXIT
curl -fsSL --retry 3 --max-time 100 "https://raw.githubusercontent.com/$source_path" -o "$tmp"
if [[ "$(git hash-object --no-filters "$tmp")" != "$blob" ]]; then
  echo "Unexpected Noto Sans CJK SC file" >&2
  exit 1
fi
install -m 644 "$tmp" "$destination"
shasum -a 256 "$destination"
