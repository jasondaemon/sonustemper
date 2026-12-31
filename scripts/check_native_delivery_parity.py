"""Check authorized native delivery, layout changes, and rollback in disposable albums."""

import argparse
from contextlib import closing
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile

from mutagen.id3 import ID3

from check_native_album_slice import SETTINGS, TRACK_NAMES, create_album_fixture
from check_native_library import check_unchanged, snapshot
from check_native_studio_parity import make_cover
from check_native_wav_slice import ROOT, digest, invoke


FOLDERS = {"mastered": "01 - mastered", "clean": "02 - clean", "normalized": "03 - normalized",
           "mp3s": "04 - mp3s", "lyrics": "lyrics"}


def file_for(album, name):
    folder, filename = name.split("/", 1)
    return album / FOLDERS[folder] / filename


def encoded_hash(ffmpeg, path):
    result = subprocess.run(
        [ffmpeg, "-nostdin", "-v", "error", "-i", str(path), "-map", "0:a:0",
         "-c:a", "copy", "-f", "hash", "-hash", "sha256", "-"],
        capture_output=True, text=True, check=True, timeout=60,
    )
    checksum = result.stdout.strip()
    assert checksum.startswith("SHA256="), checksum
    return checksum


def seed_interrupted_delivery(engine, album, relative, checksum):
    target = file_for(album, relative)
    work = album / ".sonustemper-qa-interrupted"
    backup = work / "backup" / "0"
    backup.parent.mkdir(parents=True)
    target.rename(backup)
    target.write_bytes(b"partial output fixture")
    journal = {
        "status": "running", "stage": "Publishing", "work": work.name,
        "album_key": str(album), "publication": {
            "entries": [{"path": relative, "existed": True, "write": True}],
        },
    }
    database = album / ".sonustemper-delivery.sqlite3"
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.execute("INSERT INTO album_jobs VALUES (?, ?)", ("qa-interrupted", json.dumps(journal)))

    assert invoke(engine, "organize-album", album, "--apply")["moves"] == []
    assert digest(target) == checksum and not work.exists()
    with closing(sqlite3.connect(f"{database.as_uri()}?mode=ro", uri=True)) as connection:
        row = connection.execute("SELECT state FROM album_jobs WHERE id = ?", ("qa-interrupted",)).fetchone()
    status = json.loads(row[0])
    assert status["status"] == "failed" and status["stage"] == "Interrupted", status
    assert status["publication"] is None, status


def check_layout(engine, source, root):
    flat = root / "Protected Flat"
    flat.mkdir()
    raw_track = source / "00 - raw" / TRACK_NAMES[0]
    shutil.copyfile(raw_track, flat / TRACK_NAMES[0])
    before = snapshot(flat)
    planned = invoke(engine, "organize-album", flat)
    assert planned == {"dry_run": True, "moves": [
        {"source": None, "target": "00 - raw"},
        {"source": TRACK_NAMES[0], "target": f"00 - raw/{TRACK_NAMES[0]}"},
    ]}, planned
    invoke(engine, "organize-album", flat, "--apply", succeeds=False)
    check_unchanged(flat, before)

    copy = root / "Disposable Flat"
    invoke(engine, "copy-for-delivery", flat, copy)
    applied = invoke(engine, "organize-album", copy, "--apply")
    assert not applied["dry_run"] and applied["moves"] == planned["moves"], applied
    assert not (copy / TRACK_NAMES[0]).exists()
    assert digest(copy / "00 - raw" / TRACK_NAMES[0]) == digest(raw_track)
    assert invoke(engine, "organize-album", copy)["moves"] == []
    check_unchanged(flat, before)


def check_delivery(engine, source, root, ffmpeg):
    before = snapshot(source)
    settings = json.dumps(SETTINGS)
    stage = "mastered"
    original = invoke(engine, "preflight-album", source, stage, "--settings", settings)
    assert original["tracks"] == 2 and not original["disposable"], original
    invoke(engine, "publish-album", source, stage, "--replace", succeeds=False)
    invoke(engine, "save-track-text", source, stage, TRACK_NAMES[0],
           "--kind", "lyrics", "--text", "Disposable lyrics", succeeds=False)

    copy = root / "Disposable Delivery"
    registered = invoke(engine, "copy-for-delivery", source, copy)
    assert registered["disposable"] and registered["album"] == str(copy), registered
    invoke(engine, "copy-for-delivery", source, copy, succeeds=False)
    copied_inputs = {name: digest(copy / "01 - mastered" / name) for name in TRACK_NAMES}
    job = root / "Delivery Review"
    review = invoke(engine, "render-album", copy, stage, job, "--settings", settings)
    manifest = job / "review.json"
    invoke(engine, "publish-review", manifest, source, "--replace", succeeds=False)

    collision = copy / "02 - clean" / TRACK_NAMES[0]
    collision.parent.mkdir()
    collision.write_bytes(b"unmanaged delivery")
    preflight = invoke(engine, "preflight-album", copy, stage, "--settings", settings)
    assert preflight["disposable"] and f"clean/{TRACK_NAMES[0]}" in preflight["unmanaged"], preflight
    invoke(engine, "publish-review", manifest, copy, succeeds=False)
    assert collision.read_bytes() == b"unmanaged delivery" and not (copy / "03 - normalized").exists()

    published = invoke(engine, "publish-review", manifest, copy, "--replace")
    assert published["status"] == "complete" and published["album"] == str(copy), published
    for row, staged in zip(published["tracks"], review["tracks"], strict=True):
        assert row["track"] == staged["name"], row
        for name, checksum in row["output_sha256"].items():
            assert digest(file_for(copy, name)) == checksum, name
        assert row["output_sha256"][f"normalized/{row['wav']}"] == staged["sha256"], row
        assert row["output_sha256"][f"mp3s/{row['mp3']}"] == staged["mp3_sha256"], row
    assert collision.read_bytes() != b"unmanaged delivery"
    assert invoke(engine, "preflight-album", copy, stage, "--metadata-only")["can_update_tags"]

    first = published["tracks"][0]
    relative = f"normalized/{first['wav']}"
    seed_interrupted_delivery(engine, copy, relative, first["output_sha256"][relative])

    mp3 = file_for(copy, f"mp3s/{first['mp3']}")
    original_mp3 = digest(mp3)
    original_packets = encoded_hash(ffmpeg, mp3) if ffmpeg else None
    updated = json.dumps({**SETTINGS, "tags": {TRACK_NAMES[0]: {"title": "New fixture title"}}})
    result = invoke(engine, "publish-album", copy, stage, "--metadata-only", "--settings", updated)
    assert result["status"] == "complete" and digest(mp3) != original_mp3, result
    if original_packets:
        assert encoded_hash(ffmpeg, mp3) == original_packets, "Metadata update changed encoded audio packets"
    assert digest(file_for(copy, relative)) == first["output_sha256"][relative]
    assert copied_inputs == {name: digest(copy / "01 - mastered" / name) for name in TRACK_NAMES}
    check_unchanged(source, before)


def check_library_finalize(engine, source, root):
    shutil.rmtree(source / "01 - mastered")
    raw = source / "00 - raw"
    original = snapshot(raw)
    job = root / "Library Review"
    settings = {**SETTINGS, "track_text": {TRACK_NAMES[0]: {"prompt": "[Verse]\ncarry me home."}}}
    review = invoke(engine, "render-album", source, "raw", job, "--settings", json.dumps(settings))
    manifest = job / "review.json"
    other = root / "Other Album"
    other.mkdir()
    invoke(engine, "publish-review", manifest, other, "--in-library", succeeds=False)
    assert not list(other.iterdir())
    result = invoke(engine, "publish-review", manifest, source, "--in-library")
    assert result["status"] == "complete"
    for row in result["tracks"]:
        assert "TDRC" not in ID3(source / FOLDERS["mp3s"] / row["mp3"])
        for path, checksum in row["output_sha256"].items():
            assert digest(file_for(source, path)) == checksum, path
    assert all((source / FOLDERS[stage]).is_dir() for stage in ("mastered", "clean", "normalized", "mp3s"))
    invoke(engine, "publish-review", manifest, source, "--in-library", succeeds=False)
    invoke(engine, "publish-review", manifest, source, "--in-library", "--replace")
    export = invoke(engine, "export-album", manifest, root / "Separate Export")
    assert len(export["files"]) == 2 * len(review["tracks"]) + 1
    sidecar = Path(review["tracks"][0]["lyrics_sidecar"]).name
    assert (source / FOLDERS["mp3s"] / sidecar).read_text(encoding="utf-8").strip() == "Carry me home"
    assert (source / "lyrics" / (Path(TRACK_NAMES[0]).stem + ".lrc")).read_text(encoding="utf-8").strip() == "Carry me home"
    check_unchanged(raw, original)

    library = root / "New Library"
    library.mkdir()
    album_name = "2019 - Imported Album"
    imported = library / "Artist" / album_name
    args = ["--song", str(raw / TRACK_NAMES[0]), "Imported Song",
            "--song", str(raw / TRACK_NAMES[1]), "Another Song"]
    invoke(engine, "import-library-wavs", library, "Artist", album_name, *args)
    invoke(engine, "import-library-wavs", library, "Artist", album_name, *args, succeeds=False)
    assert invoke(engine, "library", library, "--artist", "Artist")["mastered_albums"] == []
    image = root / "Artwork.png"
    make_cover(image)
    cover = invoke(engine, "add-album-cover", imported, image)
    assert Path(cover["path"]) == imported / "Images" / image.name
    compact_job = root / "Compact Review"
    track_text = {"Imported Song.wav": {"style": "style", "negative": "negative", "prompt": "prompt", "lyrics": "lyrics"}}
    compact_review = invoke(engine, "render-album", imported, "raw", compact_job, "--settings",
                            json.dumps({**SETTINGS, "track_text": track_text, "cover": image.name}))
    compact = [compact_job / "review.json", imported, "--in-library", "--compact"]
    result = invoke(engine, "publish-review", *compact, "--format", "flac", "--format", "aac", "--format", "opus")
    assert invoke(engine, "library", library, "--artist", "Artist")["mastered_albums"] == [album_name]
    assert not any((imported / FOLDERS[stage]).exists() for stage in ("clean", "normalized"))
    for kind, directory in (("style", "Style Prompts"), ("negative", "Negative Prompts"),
                            ("prompt", "Lyric Prompts"), ("lyrics", "Lyrics")):
        suffix = ".txt" if kind == "lyrics" else ".md"
        assert (imported / directory / f"Imported Song{suffix}").read_text().strip() == kind
    assert (imported / "Lyrics" / "Imported Song.lrc").read_text().strip() == "lyrics"
    saved = invoke(engine, "track-text", imported, "raw", "Imported Song.wav")
    assert {key: saved[key].strip() for key in track_text["Imported Song.wav"]} == track_text["Imported Song.wav"]
    for row, reviewed in zip(result["tracks"], compact_review["tracks"]):
        master = f"mastered/{row['track']}"
        assert digest(imported / "Master" / row["track"]) == row["output_sha256"][master] == digest(Path(reviewed["reviewed_wav"]))
        assert digest(imported / "MP3" / row["mp3"]) == digest(Path(reviewed["reviewed_mp3"]))
        assert str(ID3(imported / "MP3" / row["mp3"])["TDRC"]) == "2019"
        for folder, suffix in (("FLAC", ".flac"), ("AAC", ".m4a"), ("OGG", ".ogg")):
            name = Path(row["track"]).stem + suffix
            assert digest(imported / folder / name) == row["output_sha256"][f"{folder.lower()}/{name}"]
    assets = invoke(engine, "album-assets", imported, "raw")
    assert assets["pending"] == 0 and len(assets["final_wavs"]) == len(args) // 3
    assert invoke(engine, "track-loudness", imported, "raw", "Imported Song.wav")["final"]["lufs"] is not None
    invoke(engine, "publish-review", *compact, succeeds=False)
    invoke(engine, "publish-review", *compact, "--replace")
    assert not any(any((imported / folder).iterdir()) for folder in ("OGG", "FLAC", "AAC"))
    assert invoke(engine, "export-album", compact[0], root / "New Layout Export")["files"]
    assert digest(imported / "Demo" / "Imported Song.wav") == digest(raw / TRACK_NAMES[0])
    mastered = snapshot(imported / "Master")
    demo = snapshot(imported / "Demo")
    mp3 = imported / "MP3" / "Imported Song.mp3"
    ffmpeg = shutil.which("ffmpeg")
    packets = encoded_hash(ffmpeg, mp3) if ffmpeg else None
    retag = invoke(engine, "publish-album", imported, "raw", "--in-library", "--metadata-only",
                   "--settings", json.dumps({**SETTINGS, "tags": {"Imported Song.wav": {"title": "Edited title"}}}))
    assert retag["status"] == "complete"
    assert str(ID3(mp3)["TIT2"]) == "Edited title"
    if packets:
        assert encoded_hash(ffmpeg, mp3) == packets
    check_unchanged(imported / "Master", mastered)
    check_unchanged(imported / "Demo", demo)
    invoke(engine, "import-library-wavs", library, "Artist", album_name,
           "--song", str(raw / TRACK_NAMES[0]), "Third Song")
    invoke(engine, "publish-album", imported, "raw", "--in-library", "--metadata-only", succeeds=False)
    expanded = root / "Expanded Album Review"
    invoke(engine, "render-album", imported, "raw", expanded, "--settings", json.dumps(SETTINGS))
    result = invoke(engine, "publish-review", expanded / "review.json", imported,
                    "--in-library", "--compact", "--replace")
    assert len(result["tracks"]) == 3
    assert {file.name for file in (imported / "Master").glob("*.wav")} == {
        "Another Song.wav", "Imported Song.wav", "Third Song.wav"
    }
    assert {file.name for file in (imported / "MP3").glob("*.mp3")} == {
        "Another Song.mp3", "Imported Song.mp3", "Third Song.mp3"
    }
    check_unchanged(raw, original)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", type=Path, help="path to the packaged sonustemper-engine executable")
    parser.add_argument("--ffmpeg", default=shutil.which("ffmpeg"), help="FFmpeg path for encoded MP3 packet hashing")
    args = parser.parse_args()
    engine = [str(args.engine.resolve())] if args.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    with tempfile.TemporaryDirectory(prefix="sonustemper-delivery-qa-") as directory:
        root = Path(directory).resolve()
        source = create_album_fixture(root / "Protected Library")
        check_layout(engine, source, root)
        check_delivery(engine, source, root, args.ffmpeg)
        check_library_finalize(engine, source, root)
    if not args.ffmpeg:
        print("FFmpeg unavailable to the test harness. Encoded MP3 packet comparison was skipped.")
    print("Native protected-source, disposable layout, exact publication, collision, rollback, and retag checks passed.")


if __name__ == "__main__":
    main()
