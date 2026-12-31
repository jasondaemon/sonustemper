# SonusTemper for Mac

SonusTemper is an Apple silicon audio mastering app. Open a WAV or an album, compare the original and review renders, adjust tone and cleanup, then export audio and tags. SwiftUI and AppKit provide the interface. A bundled Python process renders audio locally.

[**Download SonusTemper for Mac (.dmg)**](https://github.com/jasondaemon/sonustemper/releases/download/mac-preview-1/SonusTemper-Mac-arm64.dmg) · [Release notes and ZIP](https://github.com/jasondaemon/sonustemper/releases/tag/mac-preview-1) · [User guide](docs/index.md)

**Apple silicon · macOS 13 or later · Preview**

Install FFmpeg with `brew install ffmpeg`, then open the disk image and drag **SonusTemper** to **Applications**. The app expects `ffmpeg` and `ffprobe` in `/opt/homebrew/bin`.

This preview is ad hoc signed and has not been notarized by Apple. If macOS blocks the download, [build locally](https://github.com/jasondaemon/sonustemper#build).

![SonusTemper’s Cleanup tab with the song waveform, channel meters, playback controls and frequency spectrogram](docs/images/cleanup.jpg)

Switch between **Original** and **Post Cleanup** to hear what changed. For a problem confined to one passage, [select a time and frequency range](docs/noise-removal.md) in **Manual**.

| [Shape the tone](docs/eq.md) | [Check loudness](docs/mastering.md) |
| --- | --- |
| ![Four EQ bands on the Punch preset curve](docs/images/tone.jpg) | ![Source and mastered waveforms overlaid in the Loudness panel](docs/images/loudness.jpg) |
| Adjust the EQ for one song or the full album. | Compare levels and choose how to balance tracks. |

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
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./macos/check-native.sh
```

The checks create temporary test material. They cover rendering and delivery operations. Listening tests and interactive UI review remain separate.

## Project layout

- [macos](macos) contains the Swift package and app builder.
- [native_wav_bridge.py](native_wav_bridge.py) handles requests to the [audio engine](sonustemper).
- [assets/presets](assets/presets) contains the starting profiles and voicings.
- [docs](docs/index.md) supplies the in-app help and project site.

See the [license](LICENSE) and [third-party notices](THIRD_PARTY_NOTICES.md).
