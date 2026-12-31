"""Validate the native Studio engine using two generated tracks and artwork."""

import argparse
import json
import math
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib

from check_native_album_slice import SETTINGS, TRACK_NAMES, create_album_fixture, pcm_data, read_provenance
from check_native_library import check_unchanged, snapshot
from check_native_wav_slice import ROOT, digest, invoke


ARTWORK = "Synthetic Cover.png"
PROMPT = "[Verse]\nFollow the morning light"
LYRICS = "Follow the morning light\nOver the silver hillside"
REPAIR = {"id": "qa-low-end", "kind": "rumble", "frequency": 45, "amount": 5,
          "start": 0.5, "end": 2.0}
BAND = {"type": "peaking", "freq_hz": 440, "gain_db": -5, "q": 2}
NOISE = {"id": "qa-tone", "f_low": 400, "f_high": 480, "method": "spectral",
         "t0_sec": 0.5, "t1_sec": 2.0, "band_depth_db": 15}
REQUEST = {
    **SETTINGS,
    "balance": "track",
    "artist": "Synthetic Creator",
    "album_artist": "Synthetic Ensemble",
    "album": "Native Parity",
    "cover": ARTWORK,
    "year": 2026,
    "tags": {
        TRACK_NAMES[0]: {"title": "First Light", "number": "1"},
        TRACK_NAMES[1]: {"title": "Second Light", "number": "2"},
    },
    "track_text": {
        TRACK_NAMES[0]: {"lyrics": LYRICS},
        TRACK_NAMES[1]: {"prompt": "[Verse]\n[soft strings] carry me home."},
    },
    "track_overrides": {
        TRACK_NAMES[0]: {"repairs": [REPAIR], "noise_selections": [NOISE]},
        TRACK_NAMES[1]: {"bands": [BAND], "width": 1.2},
    },
}


def make_cover(path, size=3000, color=(32, 96, 160)):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    dimensions = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)
    pixels = zlib.compress((b"\0" + bytes(color) * size) * size)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", dimensions) + chunk(b"IDAT", pixels) + chunk(b"IEND", b""))


def seed_metadata(engine, album, root):
    incoming = root / ARTWORK
    make_cover(incoming)
    imported = invoke(engine, "add-album-cover", album, incoming)
    assert imported == {"name": ARTWORK, "path": str(album / ARTWORK)}
    checksum = digest(incoming)
    assert digest(album / ARTWORK) == checksum
    assert invoke(engine, "add-album-cover", album, incoming) == imported
    make_cover(incoming, color=(96, 32, 160))
    invoke(engine, "add-album-cover", album, incoming, succeeds=False)
    assert digest(album / ARTWORK) == checksum
    small = root / "Small.png"
    make_cover(small, size=48)
    invoke(engine, "add-album-cover", album, small, succeeds=False)
    disguised = root / "Disguised.jpg"
    disguised.write_bytes(incoming.read_bytes())
    invoke(engine, "add-album-cover", album, disguised, succeeds=False)
    assert not (album / small.name).exists() and not (album / disguised.name).exists()
    stem = Path(TRACK_NAMES[0]).stem
    (album / "styles").mkdir()
    (album / "styles" / f"{stem}.md").write_text("Steady tone\n\n## Negative Prompt\nNo clipping", encoding="utf-8")
    (album / "lyric-prompts").mkdir()
    (album / "lyric-prompts" / f"{stem}.md").write_text(PROMPT, encoding="utf-8")


def check_draft_and_assets(engine, album, root):
    assets = invoke(engine, "album-assets", album, "raw")
    cover, = assets["covers"]
    assert cover["name"] == ARTWORK and Path(cover["path"]) == album / ARTWORK, assets
    assert assets["text_status"][TRACK_NAMES[0]]["prompt"], assets
    fields = invoke(engine, "track-text", album, "raw", TRACK_NAMES[0])
    assert fields["style"] == "Steady tone" and fields["negative"] == "No clipping", fields
    assert fields["prompt"] == PROMPT and fields["lyrics"] == "", fields
    drafted = invoke(engine, "lyrics-draft", "--text", PROMPT)
    assert fields["draft"] == drafted["draft"] == "Follow the morning light", fields

    database = root / "Private State" / "sessions.sqlite3"
    assert invoke(engine, "session", database, album, "raw")["draft"] is None
    draft = {"controls": {**REQUEST, "share_tone": True}, "selected_track": TRACK_NAMES[1]}
    assert invoke(engine, "session", database, album, "raw", "--draft", json.dumps(draft))["draft"] == draft
    assert database.is_file()
    assert invoke(engine, "session", database, album, "raw")["draft"] == draft
    assert invoke(engine, "session", database, album, "mastered")["draft"] is None
    invoke(engine, "session", database, album, "raw", "--draft", "[]", succeeds=False)
    invoke(engine, "session", album / "sessions.sqlite3", album, "raw",
           "--draft", "{}", succeeds=False)
    assert invoke(engine, "session", database, album, "raw")["draft"] == draft


def check_inspection(engine, album, root):
    source = album / "00 - raw" / TRACK_NAMES[0]
    info = invoke(engine, "analyze", source)
    assert info["duration_s"] == 4 and info["sample_rate"] == 44100 and info["channels"] == 2, info
    assert isinstance(info["findings"], list) and isinstance(info["noise_regions"], list), info
    levels = invoke(engine, "track-loudness", album, "raw", TRACK_NAMES[0])
    assert math.isfinite(levels["source"]["lufs"]) and levels["final"] is None, levels

    picture = root / "Spectrogram.png"
    image = invoke(engine, "spectrogram", source, picture, "--start", "0.5", "--end", "2",
                   "--low", "100", "--high", "1000")
    assert Path(image["image"]) == picture and (image["width"], image["height"]) == (720, 192), image
    with picture.open("rb") as png:
        assert png.read(8) == b"\x89PNG\r\n\x1a\n"
        assert png.read(8) == struct.pack(">I", 13) + b"IHDR"
        assert struct.unpack(">II", png.read(8)) == (720, 192)
    invoke(engine, "spectrogram", source, picture, succeeds=False)

    repaired = invoke(engine, "audition", source, root / "Cleanup", "cleanup", "--settings", json.dumps(REQUEST))
    assert pcm_data(Path(repaired["audio"])), repaired
    noise = invoke(engine, "audition", source, root / "Noise", "noise", "--id", NOISE["id"],
                   "--settings", json.dumps(REQUEST))
    before, after, removed = (pcm_data(Path(noise[key])) for key in ("before", "after", "removed"))
    assert len(before) == len(after) == len(removed) > 0
    assert before != after and any(removed), "The spectral audition produced no change"
    passage = invoke(engine, "audition", source, root / "Noise Passage", "noise-passage",
                     "--id", NOISE["id"], "--settings", json.dumps(REQUEST))
    assert passage["start"] == NOISE["t0_sec"]
    dry, wet, solo = (pcm_data(Path(passage[key])) for key in ("before", "after", "audio"))
    assert 0 < len(dry) < len(before), "Passage preview decoded the full song"
    assert dry != wet and dry != solo and any(solo), "Passage audition did not filter the selected audio"
    invoke(engine, "audition", source, root / "Invalid Audition", "repair", "--id", "missing",
           "--settings", json.dumps(REQUEST), succeeds=False)


def inspect_mp3(ffprobe, path, row, title, number):
    result = subprocess.run(
        [ffprobe, "-v", "error", "-show_streams", "-show_format", "-of", "json", str(path)],
        capture_output=True, text=True, check=True, timeout=30,
    )
    metadata = json.loads(result.stdout)
    tags = metadata["format"]["tags"]
    expected = {"title": title, "album": REQUEST["album"], "artist": REQUEST["artist"],
                "album_artist": REQUEST["album_artist"], "date": str(REQUEST["year"])}
    assert all(tags.get(key) == value for key, value in expected.items()), tags
    assert tags["track"].split("/")[0] == number, tags
    assert any(stream.get("disposition", {}).get("attached_pic") == 1 for stream in metadata["streams"]), metadata
    lyrics = LYRICS if row["name"] == TRACK_NAMES[0] else "Carry me home"
    assert any(value.strip() == lyrics for key, value in tags.items() if key.startswith("lyrics")), tags


def check_review(engine, album, root, ffprobe):
    job = root / "Studio Review"
    review = invoke(engine, "render-album", album, "raw", job, "--settings", json.dumps(REQUEST))
    status = invoke(engine, "job-status", job)
    assert status["status"] == "ready" and status["review"] == review and status["expires"] > 0, status
    state = read_provenance(job)
    assert state["requested_settings"]["track_overrides"] == REQUEST["track_overrides"], state
    first, second = TRACK_NAMES
    resolved = state["settings"]["track_repairs"]
    assert resolved[first]["fixes"][0]["id"] == REPAIR["id"] and not resolved[first]["tone"], resolved
    assert resolved[second]["tone"] and not resolved[second]["fixes"], resolved
    assert state["settings"]["track_spectral_noise"][first][0]["id"] == NOISE["id"], state
    assert not state["settings"]["track_spectral_noise"][second], state
    shared_settings = {**REQUEST, "share_tone": True, "preset": "warm"}
    shared_job = root / "Shared Tone"
    invoke(engine, "render-album", album, "raw", shared_job, "--settings", json.dumps(shared_settings))
    shared = read_provenance(shared_job)
    shared_tracks = shared["settings"]["track_repairs"]
    assert shared_tracks[first]["tone"] == shared_tracks[second]["tone"] and shared_tracks[first]["tone"], shared_tracks
    assert shared_tracks[first]["fixes"] == resolved[first]["fixes"] and not shared_tracks[second]["fixes"], shared_tracks
    assert shared["settings"]["track_spectral_noise"] == state["settings"]["track_spectral_noise"]
    assert shared["requested_settings"]["track_overrides"] == REQUEST["track_overrides"]

    neutral = invoke(engine, "render-album", album, "raw", root / "Neutral Review",
                     "--settings", json.dumps({**SETTINGS, "balance": "track"}))
    isolated = invoke(
        engine, "render-album", album, "raw", root / "Isolated Review",
        "--settings", json.dumps({**REQUEST, "track_overrides": {first: REQUEST["track_overrides"][first]}}),
    )
    assert [row["name"] for row in review["tracks"]] == list(TRACK_NAMES), review
    source_peak = review["tracks"][0]["original_true_peak"]
    assert math.isfinite(source_peak) and source_peak < 0
    for row, dry in zip(review["tracks"], neutral["tracks"], strict=True):
        assert row["name"] == dry["name"], row
        assert pcm_data(Path(row["reviewed_wav"])) != pcm_data(Path(dry["reviewed_wav"])), row
    assert isolated["tracks"][0]["sha256"] == review["tracks"][0]["sha256"], isolated
    assert isolated["tracks"][1]["sha256"] == neutral["tracks"][1]["sha256"], isolated

    destination = root / "Export"
    exported = invoke(engine, "export-album", job / "review.json", destination)
    paths = {Path(path) for path in exported["files"]}
    assert len(paths) == 6 and all(path.parent == destination for path in paths), exported
    for row in review["tracks"]:
        for source_key, hash_key in (("reviewed_wav", "sha256"), ("reviewed_mp3", "mp3_sha256")):
            target = destination / Path(row[source_key]).name
            assert target in paths and digest(target) == row[hash_key], row
        if ffprobe:
            tag = REQUEST["tags"][row["name"]]
            inspect_mp3(ffprobe, destination / Path(row["reviewed_mp3"]).name, row, tag["title"], tag["number"])
    for row, lyrics in zip(review["tracks"], (LYRICS, "Carry me home"), strict=True):
        sidecar = destination / Path(row["lyrics_sidecar"]).name
        assert sidecar in paths and digest(sidecar) == row["lyrics_sha256"], row
        assert sidecar.read_text(encoding="utf-8").strip() == lyrics

    (job / "review.json").unlink()
    interrupted = invoke(engine, "job-status", job)
    assert interrupted["status"] == "failed" and interrupted["stage"] == "Interrupted", interrupted
    invoke(engine, "export-album", job / "review.json", root / "Interrupted Export", succeeds=False)


def check_validation(engine, album, root):
    cases = (
        {"bands": [{**BAND, "freq_hz": 10}]},
        {"repairs": [REPAIR, REPAIR]},
        {"noise_selections": [{**NOISE, "method": "profile", "apply_scope": "global"}]},
        {"track_overrides": {TRACK_NAMES[0]: {"album": "invalid scope"}}},
        {"track_overrides": {"Unknown.wav": {"cleanup": True}}},
        {"width": True},
    )
    for index, fields in enumerate(cases):
        invoke(engine, "render-album", album, "raw", root / f"Invalid {index}",
               "--settings", json.dumps(fields), succeeds=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", type=Path, help="use the bundled sonustemper-engine executable")
    parser.add_argument("--ffprobe", default=shutil.which("ffprobe"), help="FFprobe path for inspecting exported MP3 tags")
    args = parser.parse_args()
    engine = [str(args.engine.resolve())] if args.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    with tempfile.TemporaryDirectory(prefix="sonustemper-native-parity-qa-") as work:
        root = Path(work).resolve()
        library = root / "Library"
        album = create_album_fixture(library)
        seed_metadata(engine, album, root)
        before = snapshot(library)
        check_draft_and_assets(engine, album, root)
        check_inspection(engine, album, root)
        check_review(engine, album, root, args.ffprobe)
        check_validation(engine, album, root)
        check_unchanged(library, before)
    if not args.ffprobe:
        print("FFprobe unavailable. Embedded MP3 tags and artwork were skipped.")
    print("Native Studio engine passed synthetic draft, inspection, scoped render, review, and export checks.")


if __name__ == "__main__":
    main()
