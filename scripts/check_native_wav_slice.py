"""Check the one-WAV bridge and generate the native app's manual QA fixture."""

import argparse
from datetime import date
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
from unittest.mock import patch
import wave


ROOT = Path(__file__).resolve().parents[1]
SAMPLE_RATE = 44_100
DURATION = 4
MANUAL_CHECKS = """\
1. Open SonusTemper.app and import the fixture WAV from Finder.
2. Confirm the waveform is silent for the first 0.5 s and peaks at 1.0 s.
   Seek on both sides of the transient and confirm sound follows the playhead.
3. Render the WAV. Audition Original and Reviewed at the same position and
   comparable loudness. Confirm the transient stays aligned when switching.
4. Export the reviewed WAV to a new folder. Compare its SHA-256 with the
   reviewed file and verify that the original WAV is unchanged.
"""


def write_fixture(path):
    frames = bytearray()
    for index in range(SAMPLE_RATE * DURATION):
        if index < SAMPLE_RATE // 2:
            left = right = 0.0
        else:
            time = index / SAMPLE_RATE
            left = 0.07 * math.sin(math.tau * 440 * time)
            right = 0.05 * math.sin(math.tau * 660 * time)
            if index == SAMPLE_RATE:
                left += 0.65
                right += 0.60
        frames.extend(struct.pack("<hh", round(left * 32767), round(right * 32767)))

    with path.open("xb") as output, wave.open(output, "wb") as audio:
        audio.setnchannels(2)
        audio.setsampwidth(2)
        audio.setframerate(SAMPLE_RATE)
        audio.writeframes(frames)


def digest(path):
    with path.open("rb") as audio:
        return hashlib.file_digest(audio, "sha256").hexdigest()


def invoke(engine, *args, succeeds=True):
    result = subprocess.run(
        [*engine, *map(str, args)], capture_output=True, text=True, timeout=120, check=False
    )
    details = f"{args[0]} exited {result.returncode}: {result.stderr.strip()}"
    if succeeds:
        assert result.returncode == 0, details
        payload = json.loads(result.stdout)
        assert isinstance(payload, dict), payload
        return payload
    assert result.returncode != 0 and result.stderr.strip(), details


def check_reference(source, render, folder):
    # Optional so a bundled executable can be tested with only stock Python.
    sys.path.insert(0, str(ROOT))
    with patch.dict(os.environ, {"DATA_DIR": str(folder / "state")}):
        from sonustemper import album_workflow

    raw = folder / "00 - raw"
    raw.mkdir(parents=True)
    track = raw / "Source.wav"
    shutil.copyfile(source, track)
    settings = {
        "source": "raw", "balance": "album", "lufs": -16.0, "peak": -1.5,
        "year": date.today().year,
        "repair_chain": {"global": "", "fixes": [], "tone": ""},
    }
    state = {}
    reference, = album_workflow.render_album(folder, [track], settings, state.update, review=True)
    reviewed = folder / state["work"] / "normalized" / reference["wav"]
    assert render["sha256"] == digest(reviewed), "The native and reference render WAVs differ"
    for result_key, reference_key in (
        ("original_lufs", "source_lufs"), ("reviewed_lufs", "lufs"), ("true_peak", "true_peak"),
    ):
        assert render[result_key] == reference[reference_key], (render, reference)
    print("The native and reference render match byte for byte with identical metrics.")


def check_bridge(engine, compare_reference=False):
    with tempfile.TemporaryDirectory(prefix="sonustemper-native-qa-") as work:
        root = Path(work).resolve()
        source = root / "Original fixture.wav"
        job = root / "review job"
        write_fixture(source)
        source_hash = digest(source)

        render = invoke(engine, "render", source, job)
        reviewed = Path(render["reviewed_wav"])
        assert reviewed.is_absolute() and reviewed.resolve().is_relative_to(job), reviewed
        assert render["sha256"] == digest(reviewed), render
        with reviewed.open("rb") as audio:
            header = audio.read(12)
        assert header[:4] == b"RIFF" and header[8:12] == b"WAVE", header
        for key in ("original_lufs", "reviewed_lufs", "true_peak"):
            assert math.isfinite(render[key]), render
        assert render["true_peak"] <= -1.4, render
        assert digest(source) == source_hash, "Rendering changed the input WAV"
        if compare_reference:
            check_reference(source, render, root / "reference album")

        manifest = job / "review.json"
        assert manifest.is_file(), manifest
        destination = root / "Approved master.wav"
        exported = invoke(engine, "export", manifest, destination)
        assert Path(exported["exported_wav"]) == destination, exported
        assert exported["sha256"] == digest(destination) == render["sha256"], exported

        invoke(engine, "export", manifest, source, succeeds=False)
        assert digest(source) == source_hash, "An existing WAV was overwritten"
        invoke(engine, "render", source, job, succeeds=False)
        assert digest(reviewed) == render["sha256"], "A second render replaced the staged review"
        invalid_input = root / "Invalid.wav"
        invalid_input.write_bytes(b"not a WAV")
        invoke(engine, "render", invalid_input, root / "invalid job", succeeds=False)

        with reviewed.open("ab") as audio:
            audio.write(b"tampered")
        rejected = root / "Rejected.wav"
        invoke(engine, "export", manifest, rejected, succeeds=False)
        assert not rejected.exists(), "A rejected export left a destination file"
        assert digest(destination) == render["sha256"], "The approved export changed"
    print("Native WAV bridge passed render, review integrity, exact export, and failure checks.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog=MANUAL_CHECKS,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--engine", type=Path, help="use the bundled sonustemper-engine executable")
    mode.add_argument("--fixture", type=Path, help="create a new fixture WAV for manual testing")
    parser.add_argument("--compare-reference", action="store_true",
                        help="also run the repository renderer with the same FFmpeg build and compare bytes")
    args = parser.parse_args()
    if args.fixture is not None:
        write_fixture(args.fixture)
        print(f"Wrote fixture to {args.fixture}")
        print(MANUAL_CHECKS)
        return
    engine = [str(args.engine.resolve())] if args.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    check_bridge(engine, compare_reference=args.compare_reference)


if __name__ == "__main__":
    main()
