# SonusTemper for Mac

Review a WAV or master an album on Apple silicon. The app runs its audio engine locally. Keep a separate backup of your originals, especially when testing the preview.

[**Download SonusTemper for Mac (.dmg)**](https://github.com/jasondaemon/sonustemper/releases/download/mac-preview-1/SonusTemper-Mac-arm64.dmg) · Apple silicon · macOS 13 or later

Install FFmpeg with `brew install ffmpeg`, then open the disk image and drag **SonusTemper** to **Applications**. The app expects `ffmpeg` and `ffprobe` in `/opt/homebrew/bin`.

This preview is ad hoc signed and has not been notarized by Apple. If macOS blocks the download, [build locally](https://github.com/jasondaemon/sonustemper#build).

![Cleanup view with a waveform above the full-song spectrogram and finding filters](images/cleanup.jpg)

The waveform shows when the song gets louder or quieter. The spectrogram below it shows which frequencies are strongest at each moment. Switch between **Original** and **Post Cleanup** to listen for changes in the same passage.

## First listen

Open a WAV, play a short passage and listen for one change you want to make. Adjust the tone, choose Review WAV and compare the original with the rendered audio. Choose Export Reviewed WAV to save the result in a new location.

## Working with albums

Start with a disposable copy of an artist and album folder. Check the track order, measure the songs and review the transitions before exporting. Keep the delivery copy separate from the source.

## Guides

[Studio workflows](workflows.md) · [Mastering](mastering.md) · [Compare](compare.md) · [EQ](eq.md) · [Noise removal](noise-removal.md) · [Cleanup](ai-toolkit.md) · [Tags](tagging.md) · [Presets](preset-management.md) · [Library](library.md) · [Troubleshooting](troubleshooting.md)

[Build SonusTemper for Apple silicon](https://github.com/jasondaemon/sonustemper)
