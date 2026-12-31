#!/bin/bash
# Validate the packaged app using disposable audio and library fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-dist/SonusTemper.app}"
engine="$app/Contents/Resources/sonustemper-engine/sonustemper-engine"
python=build/native-wav-slice/.venv/bin/python
if [[ ! -x "$python" || ! -x "$engine" ]]; then
    echo "Run ./macos/build-native.sh first." >&2
    exit 1
fi
# Verify the paths embedded in the bundle, independent of build-time overrides.
unset SONUSTEMPER_FFMPEG SONUSTEMPER_FFPROBE DATA_DIR SONUSTEMPER_DATA_ROOT
codesign --verify --deep --strict "$app"
xcrun lipo -verify_arch arm64 "$app/Contents/MacOS/SonusTemper"
xcrun lipo -verify_arch arm64 "$engine"
source_dir=macos/Sources/SonusTemper
xcrun swiftc "$source_dir/StudioSettings.swift" "$source_dir/NativeMonitorDSP.swift" \
    scripts/check_native_monitor.swift -o build/native-wav-slice/check-monitor
build/native-wav-slice/check-monitor
for test in wav_slice library album_slice studio_parity delivery_parity legacy_tools \
            archive_library review_expiry migration; do
    "$python" "scripts/check_native_${test}.py" --engine "$engine"
done
