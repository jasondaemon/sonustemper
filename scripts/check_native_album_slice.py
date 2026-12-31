"""Exercise native album rendering and export with two disposable synthetic WAVs."""

import argparse
from contextlib import closing
import json
import math
from pathlib import Path
import shutil
import sqlite3
import struct
import sys
import tempfile
import wave

from check_native_library import check_unchanged, snapshot
from check_native_wav_slice import ROOT, digest, invoke


ARTIST = "Synthetic Artist"
ALBUM = "Balance Test"
TRACK_NAMES = ("01. Quiet.wav", "02. Loud.wav")
SETTINGS = {"lufs": -20.0, "peak": -2.0}
CONTROLS = {"cleanup": True, "preset": "warm", "strength": 125, "width": 1.2, "guardrails": True}
MANUAL_CHECKS = f"""\
1. Add the generated library root in Settings. Select {ARTIST}, then {ALBUM}
   and the raw stage. Confirm both tracks appear and the render action is enabled.
2. Render with no preset, then select a preset, change strength or stereo width,
   or enable cleanup. Confirm the prior review visibly becomes stale and can't
   be exported. Render again and audition the same section of Original and Review.
3. Try Album balance and Per Track balance. Compare the two track levels and
   inspect the loudness and peak readouts. Confirm the settings apply to the
   selected album rather than the track selected for listening.
4. Switch tracks and source stages. Confirm waveform, playhead, and review
   selection follow the right file and an unrelated old review isn't exportable.
5. Export a fresh review to a new folder outside the fixture. Confirm it contains
   two WAVs and two MP3s, and the input library folders and files are unchanged.
"""


def create_album_fixture(library):
    library.mkdir()
    album = library / ARTIST / ALBUM
    raw = album / "00 - raw"
    raw.mkdir(parents=True)
    mastered = album / "01 - mastered"
    mastered.mkdir()
    sample_rate = 44_100
    for name, amplitude in zip(TRACK_NAMES, (0.045, 0.135)):
        frames = bytearray()
        for index in range(sample_rate * 4):
            time = index / sample_rate
            fade = min(1.0, max(0.0, (time - 0.25) * 100), max(0.0, (3.75 - time) * 100))
            center = math.sin(math.tau * 440 * time) + 0.65 * math.sin(math.tau * 28 * time)
            side = 0.25 * math.sin(math.tau * 660 * time)
            left = round(32767 * fade * amplitude * (center + side))
            right = round(32767 * fade * amplitude * (center - side))
            frames.extend(struct.pack("<hh", left, right))
        with (raw / name).open("xb") as output, wave.open(output, "wb") as audio:
            audio.setparams((2, 2, sample_rate, 0, "NONE", "not compressed"))
            audio.writeframes(frames)
        shutil.copyfile(raw / name, mastered / name)
    return album


def pcm_data(wav):
    with wav.open("rb") as audio:
        header = audio.read(12)
        assert header[:4] == b"RIFF" and header[8:12] == b"WAVE", header
        chunk = audio.read(8)
        while chunk:
            name, size = struct.unpack("<4sI", chunk)
            if name == b"data":
                return audio.read(size)
            audio.seek(size + size % 2, 1)
            chunk = audio.read(8)
    raise AssertionError(f"No PCM data in {wav}")


def check_track(row, job, source):
    assert row["name"] == source.name, row
    assert all(math.isfinite(row[key]) for key in ("original_lufs", "reviewed_lufs", "true_peak")), row
    assert row["true_peak"] <= SETTINGS["peak"] + 0.1, row
    assert math.isfinite(row["mp3_true_peak"]) and type(row["mp3_peak_warning"]) is bool, row
    original = Path(row["original_wav"])
    reviewed = Path(row["reviewed_wav"])
    mp3 = Path(row["reviewed_mp3"])
    for path in (original, reviewed, mp3):
        assert path.is_absolute() and path.resolve().is_relative_to(job), path
    assert digest(original) == digest(source), row
    assert digest(reviewed) == row["sha256"] and digest(mp3) == row["mp3_sha256"], row


def read_provenance(job):
    database = (job / "review.sqlite3").as_uri()
    with closing(sqlite3.connect(f"{database}?mode=ro", uri=True)) as connection:
        state, = (json.loads(row[0]) for row in connection.execute("SELECT state FROM album_jobs"))
    assert state["status"] == "ready", state
    return state


def check_album(result, job, source_stage, balance):
    loudness = result["loudness"]
    assert loudness["balance"] == balance and loudness["target_lufs"] == SETTINGS["lufs"], loudness
    assert loudness["ceiling"] == SETTINGS["peak"] and math.isfinite(loudness["achieved_lufs"]), loudness
    assert [row["name"] for row in result["tracks"]] == list(TRACK_NAMES), result
    persisted = read_provenance(job)
    assert persisted["settings"]["balance"] == balance, persisted
    assert all(persisted["settings"][key] == value for key, value in SETTINGS.items()), persisted
    assert persisted["sources"] == [
        {"name": name, "sha256": digest(source_stage / name)} for name in TRACK_NAMES
    ], persisted
    for row, recorded in zip(result["tracks"], persisted["results"], strict=True):
        check_track(row, job, source_stage / row["name"])
        assert recorded["source_sha256"] == digest(source_stage / row["name"]), recorded
        assert {row["sha256"], row["mp3_sha256"]} <= set(recorded["output_sha256"].values()), recorded


def check_export(engine, job, result, destination):
    manifest = job / "review.json"
    assert manifest.is_file(), manifest
    exported = invoke(engine, "export-album", manifest, destination)
    assert Path(exported["exported_directory"]) == destination, exported
    paths = {Path(path) for path in exported["files"]}
    assert paths == set(destination.rglob("*.wav")) | set(destination.rglob("*.mp3")), exported
    assert all(path.is_absolute() and path.resolve().is_relative_to(destination) for path in paths)
    for suffix, source_key in ((".wav", "sha256"), (".mp3", "mp3_sha256")):
        assert sorted(digest(path) for path in paths if path.suffix == suffix) == sorted(
            row[source_key] for row in result["tracks"]
        ), exported
    invoke(engine, "export-album", manifest, destination, succeeds=False)

    contents = manifest.read_bytes()
    stale = json.loads(contents)
    stale["loudness"]["target_lufs"] += 1
    manifest.write_text(json.dumps(stale))
    stale_destination = destination.with_name("Stale Manifest Export")
    invoke(engine, "export-album", manifest, stale_destination, succeeds=False)
    assert not stale_destination.exists(), "A stale manifest left files behind"
    manifest.write_bytes(contents)

    with Path(result["tracks"][0]["reviewed_mp3"]).open("ab") as audio:
        audio.write(b"tampered")
    rejected = destination.with_name("Rejected Export")
    invoke(engine, "export-album", manifest, rejected, succeeds=False)
    assert not rejected.exists(), "A rejected album export left files behind"


def check_slice(engine):
    with tempfile.TemporaryDirectory(prefix="sonustemper-native-album-qa-") as work:
        root = Path(work).resolve()
        library = root / "Library"
        album = create_album_fixture(library)
        before = snapshot(library)
        raw = album / "00 - raw"
        mastered = album / "01 - mastered"
        source = raw / TRACK_NAMES[0]

        neutral = invoke(engine, "render", source, root / "Neutral", "--settings", json.dumps(SETTINGS))
        controlled = invoke(
            engine, "render", source, root / "Controlled", "--settings", json.dumps(SETTINGS | CONTROLS)
        )
        neutral_pcm = pcm_data(Path(neutral["reviewed_wav"]))
        controlled_pcm = pcm_data(Path(controlled["reviewed_wav"]))
        assert len(neutral_pcm) == len(controlled_pcm) > 0
        assert neutral_pcm != controlled_pcm, "Processing controls left the decoded PCM unchanged"
        provenance = read_provenance(root / "Controlled")
        assert all(provenance["requested_settings"][key] == value for key, value in CONTROLS.items()), provenance
        repair = provenance["settings"]["repair_chain"]
        assert repair["tone"] and repair["fixes"][0]["kind"] == "rumble", repair

        album_job = root / "Album Review"
        track_job = root / "Track Review"
        shared = invoke(
            engine, "render-album", album, "raw", album_job,
            "--settings", json.dumps(SETTINGS | {"balance": "album"}),
        )
        individual = invoke(
            engine, "render-album", album, "mastered", track_job,
            "--settings", json.dumps(SETTINGS | {"balance": "track"}),
        )
        check_album(shared, album_job, raw, "album")
        check_album(individual, track_job, mastered, "track")
        quiet, loud = shared["tracks"]
        input_gap = loud["original_lufs"] - quiet["original_lufs"]
        shared_gap = loud["reviewed_lufs"] - quiet["reviewed_lufs"]
        assert input_gap > 6 and math.isclose(shared_gap, input_gap, abs_tol=0.3), shared
        for row in individual["tracks"]:
            assert math.isclose(row["reviewed_lufs"], SETTINGS["lufs"], abs_tol=0.3), individual

        check_export(engine, album_job, shared, root / "Approved Export")
        for field, bad_value in (
            ("cleanup", "yes"), ("preset", "missing"), ("strength", 201), ("width", 0.49),
            ("guardrails", 1), ("lufs", -4), ("peak", 0.1), ("balance", "automatic"),
        ):
            invoke(
                engine, "render-album", album, "raw", root / f"Invalid {field}",
                "--settings", json.dumps(SETTINGS | {field: bad_value}), succeeds=False,
            )
        invoke(engine, "render", source, root / "Invalid JSON", "--settings", "[]", succeeds=False)
        check_unchanged(library, before)
    print("Native album controls, balance modes, exact WAV and MP3 export, and read-only library passed.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog=MANUAL_CHECKS,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--engine", type=Path,
                      help="use the app's Contents/Resources/sonustemper-engine/sonustemper-engine")
    mode.add_argument("--fixture", type=Path, help="create a new library fixture for manual testing")
    args = parser.parse_args()
    if args.fixture is not None:
        create_album_fixture(args.fixture.resolve())
        print(f"Created fixture in {args.fixture}")
        print(MANUAL_CHECKS)
        return
    engine = [str(args.engine.resolve())] if args.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    check_slice(engine)


if __name__ == "__main__":
    main()
