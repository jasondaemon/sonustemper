#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Build SonusTemper on an Apple silicon Mac." >&2
    exit 1
fi

python="${SONUSTEMPER_PYTHON:-$(command -v python3.11 || true)}"
ffmpeg="${SONUSTEMPER_FFMPEG:-$(command -v ffmpeg || true)}"
ffprobe="${SONUSTEMPER_FFPROBE:-$(command -v ffprobe || true)}"
bundle_id="${SONUSTEMPER_BUNDLE_ID:-net.jasondaemon.sonustemper.native-preview}"

for tool in "$python" "$ffmpeg" "$ffprobe"; do
    if [[ "$tool" != /* || ! -x "$tool" ]] || ! xcrun lipo -verify_arch arm64 "$tool"; then
        echo "Set SONUSTEMPER_PYTHON, SONUSTEMPER_FFMPEG and SONUSTEMPER_FFPROBE to working absolute arm64 executable paths." >&2
        exit 1
    fi
done
"$python" -c 'import sys; assert sys.version_info[:2] == (3, 11), "Python 3.11 is required"'
"$ffmpeg" -version >/dev/null
"$ffprobe" -version >/dev/null

cache="$root/build/native-wav-slice"
output="$root/dist"
mkdir -p "$cache" "$output"
venv="$cache/.venv"
"$python" -m venv "$venv"
# PyInstaller 6.17 resolves setuptools' vendored backports and jaraco packages.
"$venv/bin/python" -m pip install --disable-pip-version-check -r requirements.txt \
    'pyinstaller==6.17.0' 'pyinstaller-hooks-contrib==2026.10' 'setuptools==80.9.0'

swift_args=(--package-path "$root/macos" --scratch-path "$cache/swift" --arch arm64 -c release)
xcrun swift build "${swift_args[@]}" --product SonusTemper
swift_bin="$(xcrun swift build "${swift_args[@]}" --show-bin-path)/SonusTemper"

"$venv/bin/python" -m PyInstaller --clean --noconfirm --onedir --target-architecture arm64 \
    --name sonustemper-engine --distpath "$cache/engine-dist" \
    --workpath "$cache/engine-build" --specpath "$cache" \
    --hidden-import numpy._core._exceptions \
    --add-data "$root/assets/presets:assets/presets" \
    "$root/native_wav_bridge.py"

stage="$(mktemp -d "$output/.native-app.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/SonusTemper.app"
engine="$app/Contents/Resources/sonustemper-engine"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$swift_bin" "$app/Contents/MacOS/SonusTemper"
ditto "$cache/engine-dist/sonustemper-engine" "$engine"
# Build the Finder and Dock icon from the project artwork.
icon_source="$root/assets/sonustemper256.png"
iconset="$stage/SonusTemper.iconset"
mkdir -p "$iconset"
# Composite the existing artwork onto an opaque backing so the Dock fills its tile.
icon_master="$stage/IconMaster.png"
"$ffmpeg" -nostdin -v error -i "$icon_source" -f lavfi -i 'color=c=white:s=256x256' \
    -filter_complex '[1:v][0:v]overlay=format=rgb,format=rgb24' -frames:v 1 "$icon_master"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$icon_master" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    retina=$((size * 2))
    sips -z "$retina" "$retina" "$icon_master" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil --convert icns --output "$app/Contents/Resources/SonusTemper.icns" "$iconset"

mkdir -p "$app/Contents/Resources/Documentation"
for guide in index workflows mastering compare eq noise-removal ai-toolkit tagging preset-management library troubleshooting; do
    install -m 644 "$root/docs/$guide.md" "$app/Contents/Resources/Documentation/$guide.md"
done

"$venv/bin/python" - "$app/Contents/Info.plist" "$ffmpeg" "$ffprobe" "$bundle_id" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "wb") as file:
    plistlib.dump({
        "CFBundleDisplayName": "SonusTemper",
        "CFBundleExecutable": "SonusTemper",
        "CFBundleIdentifier": sys.argv[4],
        "CFBundleIconFile": "SonusTemper.icns",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "SonusTemper",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "2.0.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "NSHighResolutionCapable": True,
        "NSAppleEventsUsageDescription": "SonusTemper uses Music to import your finalized albums and update their tags.",
        "SonusTemperFFmpegPath": sys.argv[2],
        "SonusTemperFFprobePath": sys.argv[3],
    }, file)
PY

xcrun lipo -verify_arch arm64 "$app/Contents/MacOS/SonusTemper"
xcrun lipo -verify_arch arm64 "$engine/sonustemper-engine"
codesign --verify --strict "$engine/sonustemper-engine"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
"$engine/sonustemper-engine" --help >/dev/null
"$engine/sonustemper-engine" catalog >/dev/null

destination="$output/SonusTemper.app"
if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/previous.app"
fi
if ! mv "$app" "$destination"; then
    if [[ -e "$stage/previous.app" ]]; then
        mv "$stage/previous.app" "$destination"
    fi
    exit 1
fi
echo "Built $destination"
