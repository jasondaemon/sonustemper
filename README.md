# SonusTemper for Mac

SonusTemper is an Apple silicon audio mastering app. Open a WAV or an album, compare the original and review renders, adjust tone and cleanup, then export audio and tags. SwiftUI and AppKit provide the interface. A bundled Python process renders audio locally.

**Preview** · macOS 13 or newer · Apple silicon · [User guide](docs/index.md)

Use a copy of your library while evaluating the preview. Check the destination before applying folder changes, updating tags or sending an album to Apple Music.

## Build

Install Xcode with its command line tools and the arm64 versions of Python 3.11 and FFmpeg. With Homebrew in its default Apple silicon location, run these commands from the repository root.

```sh
brew install python@3.11 ffmpeg
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
SONUSTEMPER_PYTHON=/opt/homebrew/opt/python@3.11/bin/python3.11 \
SONUSTEMPER_FFMPEG=/opt/homebrew/bin/ffmpeg \
SONUSTEMPER_FFPROBE=/opt/homebrew/bin/ffprobe \
./macos/build-native.sh
open dist/SonusTemper.app
```

The build downloads Python dependencies into a project-local environment, builds the release Swift executable and packages the engine. It records absolute paths to FFmpeg and ffprobe. Keep those tools installed. Rebuild after moving them.

The preview uses local ad hoc signing. It has no Developer ID signature or Apple notarization. Building from source is recommended. No Git LFS, browser, container or hosted service is required.

## Verify the packaged engine

```sh
engine=dist/SonusTemper.app/Contents/Resources/sonustemper-engine/sonustemper-engine
for test in wav_slice library studio_parity delivery_parity; do
  build/native-wav-slice/.venv/bin/python "scripts/check_native_${test}.py" --engine "$engine" || exit 1
done
```

The checks create temporary test material. They cover rendering and delivery operations. Listening tests and interactive UI review remain separate.

## Project layout

- [macos](macos) contains the Swift package and app builder.
- [native_wav_bridge.py](native_wav_bridge.py) handles requests to the [audio engine](sonustemper).
- [assets/presets](assets/presets) contains the starting profiles and voicings.
- [docs](docs/index.md) supplies the in-app help and project site.

See the [license](LICENSE) and [third-party notices](THIRD_PARTY_NOTICES.md).
