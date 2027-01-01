#!/bin/bash
# Headless macOS probe. Uses the same pinned MPVKit distribution as the iPhone target.
set -euo pipefail
cd "$(dirname "$0")"
bash ../prepare-font.sh
fonts="$(cd ../../Resources/MioFonts && pwd -P)"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/mio-ass.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
# 4 seconds of dark gray, silent H.264 at 320x180, 8 fps. Generated locally with:
# ffmpeg -f lavfi -i color=c=0x161616:size=320x180:rate=8:duration=4 -an \
#   -c:v libx264 -preset veryfast -g 8 -bf 0 -bsf:v filter_units=remove_types=6 \
#   -flags +bitexact -fflags +bitexact -movflags faststart probe.mp4
/usr/bin/base64 -D -i probe.mp4.b64 -o "$tmp/probe.mp4"
cp probe.ass Package.swift "$tmp/"
cp -R Sources "$tmp/"
cd "$tmp"
# This C host statically links a Swift object from the bundled mpv library.
swift_lib="$(dirname "$(xcrun --find swiftc)")/../lib/swift/macosx"
xcrun --sdk macosx swift build -c release --product PlaybackSmoke -Xlinker "-L$swift_lib"
bin="$(xcrun --sdk macosx swift build -c release --show-bin-path)"
"$bin/PlaybackSmoke" "$tmp/probe.mp4" "$tmp/probe.ass" "$fonts"
