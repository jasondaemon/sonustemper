"""Verify offline web-to-native migration using generated SQLite and WAV fixtures."""

import argparse
from contextlib import closing
import json
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile

from check_native_album_slice import ALBUM, ARTIST, TRACK_NAMES, create_album_fixture
from check_native_library import check_unchanged, snapshot
from check_native_wav_slice import ROOT, digest, invoke


LOCATION = "Fixture Vault"
ORIGIN = "Offline QA Web"
DELIVERY = "normalized/01. Reviewed.wav"
SOURCE_MEDIA = "library/Fixture/Source.wav"
VERSION_MEDIA = "library/Fixture/Version.wav"


def create_web_database(database, source_root):
    source_root.mkdir()
    album = create_album_fixture(source_root / "Albums")
    wav = album / "00 - raw" / TRACK_NAMES[0]
    (album / "03 - normalized").mkdir()
    shutil.copyfile(wav, album / "03 - normalized" / Path(DELIVERY).name)
    media_root = source_root / "Media"
    (media_root / "library" / "Fixture").mkdir(parents=True)
    for name in (SOURCE_MEDIA, VERSION_MEDIA):
        shutil.copyfile(wav, media_root / name)
    link = album.parent / "Linked Album"
    link.symlink_to(album, target_is_directory=True)
    draft = {
        "defaults": {"preset": "", "stereo_width": 1.1},
        "overrides": {TRACK_NAMES[0]: {"stereo_width": 1.2, "eq_bypass": True}},
        "shareTone": True,
        "albumSettings": {"lufs": -19.0, "peak": -2.0, "balance": "track",
                          "artist": "Fixture Artist", "year": 2025},
        "tags": {TRACK_NAMES[0]: {"title": "Fixture Song"}},
    }
    state = {
        "status": "complete", "album_key": json.dumps([LOCATION, ARTIST, ALBUM]),
        "settings": {"source": "raw", "lufs": -19.0},
        "results": [{"track": TRACK_NAMES[0], "files": [DELIVERY]}],
    }
    with closing(sqlite3.connect(database)) as web, web:
        web.executescript("""
            CREATE TABLE album_sessions (id TEXT PRIMARY KEY, draft TEXT NOT NULL);
            CREATE TABLE album_jobs (id TEXT PRIMARY KEY, state TEXT NOT NULL);
            CREATE TABLE songs (song_id TEXT PRIMARY KEY, source_rel TEXT, title TEXT);
            CREATE TABLE song_metrics (song_id TEXT PRIMARY KEY, lufs_i REAL);
            CREATE TABLE versions (version_id TEXT PRIMARY KEY, song_id TEXT, title TEXT);
            CREATE TABLE version_metrics (version_id TEXT PRIMARY KEY, true_peak_dbtp REAL);
            CREATE TABLE renditions (rendition_id INTEGER PRIMARY KEY, version_id TEXT, rel TEXT);
        """)
        web.executemany("INSERT INTO album_sessions VALUES (?, ?)", [
            (json.dumps([location, ARTIST, name, "raw"]), json.dumps(draft))
            for location, name in ((LOCATION, ALBUM), ("Unmapped Vault", ALBUM), (LOCATION, link.name))
        ])
        web.executemany("INSERT INTO album_jobs VALUES (?, ?)", [
            ("published", json.dumps(state)),
            ("staged", json.dumps({**state, "status": "ready"})),
        ])
        web.executemany("INSERT INTO songs VALUES (?, ?, ?)", [
            ("song", SOURCE_MEDIA, "Original Fixture"),
            ("missing", "library/Fixture/Missing.wav", "Disconnected Fixture"),
            ("escape", "library/../Escape.wav", "Invalid Fixture"),
        ])
        web.execute("INSERT INTO song_metrics VALUES (?, ?)", ("song", -19.3))
        web.executemany("INSERT INTO versions VALUES (?, ?, ?)", [
            ("version", "song", "Mastered Fixture"),
            ("invalid-parent", "escape", "Invalid Parent"),
        ])
        web.execute("INSERT INTO version_metrics VALUES (?, ?)", ("version", -1.9))
        web.execute("INSERT INTO renditions VALUES (?, ?, ?)", (1, "version", VERSION_MEDIA))
    mapping = {"origin": ORIGIN, "locations": {LOCATION: str(source_root / "Albums")},
               "media_root": str(media_root)}
    return album, mapping, draft


def check_plan(preview, source):
    assert preview["source_sha256"] == digest(source) and len(preview["approval"]) == 64, preview
    assert preview["counts"] == {
        kind: {"ready": ready, "existing": 0, "blocked": blocked}
        for kind, ready, blocked in (("draft", 1, 2), ("job", 2, 0), ("song", 2, 1), ("version", 1, 1))
    }, preview
    blocked = [row["reason"].lower() for row in preview["rows"] if row["status"] == "blocked"]
    for reason in ("explicit mapping", "symbolic link", "invalid path component", "parent song"):
        assert any(reason in detail for detail in blocked), blocked
    missing, = [row for row in preview["rows"] if row["id"] == "missing"]
    assert missing["status"] == "ready" and "unavailable" in missing["reason"], missing


def check_restored(engine, target, album, source, web_draft):
    draft = invoke(engine, "session", target, album, "raw")["draft"]
    assert draft["width"] == 1.1 and draft["lufs"] == -19 and draft["peak"] == -2, draft
    assert draft["balance"] == "track" and draft["year"] == 2025 and draft["share_tone"] is True, draft
    assert draft["track_overrides"][TRACK_NAMES[0]]["width"] == 1.2, draft
    assert draft["track_overrides"][TRACK_NAMES[0]]["eq_bypass"] is True, draft
    assert draft["tags"][TRACK_NAMES[0]]["title"] == "Fixture Song", draft
    assert invoke(engine, "session", target, album, "mastered")["draft"] is None

    history = invoke(engine, "migration-history", target)["records"]
    assert len(history) == 6
    assert all(row["origin"] == ORIGIN and row["source_sha256"] == digest(source) for row in history), history
    records = {(row["kind"], row["id"]): row["payload"] for row in history}
    archived, = [payload for (kind, _), payload in records.items() if kind == "draft"]
    assert archived["web_draft"] == web_draft, archived
    published = records[("job", "published")]
    staged = records[("job", "staged")]
    assert published["archived"] and not published["reviewable"], published
    assert staged["archived"] and not staged["reviewable"] and staged["outputs"] == [], staged
    output, = published["outputs"]
    assert output["relative"] == DELIVERY and output["available"] and Path(output["path"]).is_file(), output
    assert records[("song", "song")]["metrics"]["lufs_i"] == -19.3
    assert records[("song", "song")]["media"]["available"]
    assert not records[("song", "missing")]["media"]["available"]
    version = records[("version", "version")]
    assert version["metrics"]["true_peak_dbtp"] == -1.9 and version["renditions"][0]["media"]["available"], version
    jobs = invoke(engine, "migration-history", target, "--kind", "job")["records"]
    assert {row["id"] for row in jobs} == {"published", "staged"}


def check_migration(engine, root):
    source_tree = root / "Offline Web"
    source = source_tree / "offline.sqlite3"
    album, mapping, draft = create_web_database(source, source_tree)
    before = snapshot(source_tree)
    payload = json.dumps(mapping)
    target = root / "Native" / "state.sqlite3"
    arguments = (source, target, "--mapping", payload)
    preview = invoke(engine, "migration-preview", *arguments)
    check_plan(preview, source)
    assert not target.exists(), "Preview created a native database"
    invoke(engine, "migration-import", *arguments, "--approval", "0" * 64, succeeds=False)
    other_origin = json.dumps({**mapping, "origin": "Changed QA Web"})
    invoke(engine, "migration-import", source, target, "--mapping", other_origin,
           "--approval", preview["approval"], succeeds=False)
    assert not target.exists(), "An unapproved import created a database"

    conflicting = root / "Changed Native.sqlite3"
    old_plan = invoke(engine, "migration-preview", source, conflicting, "--mapping", payload)
    current = {"existing": True}
    invoke(engine, "session", conflicting, album, "raw", "--draft", json.dumps(current))
    invoke(engine, "migration-import", source, conflicting, "--mapping", payload,
           "--approval", old_plan["approval"], succeeds=False)
    assert invoke(engine, "session", conflicting, album, "raw")["draft"] == current
    assert invoke(engine, "migration-history", conflicting)["records"] == []

    assert invoke(engine, "migration-import", *arguments, "--approval", preview["approval"])["imported"] == 6
    check_restored(engine, target, album, source, draft)
    native_checksum = digest(target)
    invoke(engine, "migration-import", *arguments, "--approval", preview["approval"], succeeds=False)
    again = invoke(engine, "migration-preview", *arguments)
    assert all(not values["ready"] for values in again["counts"].values()), again
    assert invoke(engine, "migration-import", *arguments, "--approval", again["approval"])["imported"] == 0
    assert digest(target) == native_checksum, "Repeated import changed the native database"

    invoke(engine, "migration-preview", source, source, "--mapping", payload, succeeds=False)
    invoke(engine, "migration-preview", source, album / "state.sqlite3", "--mapping", payload, succeeds=False)
    linked_db = root / "Linked Snapshot.sqlite3"
    linked_db.symlink_to(source)
    invoke(engine, "migration-preview", linked_db, target, "--mapping", payload, succeeds=False)
    connected = root / "Not Offline.sqlite3"
    shutil.copyfile(source, connected)
    connected.with_name(connected.name + "-wal").write_bytes(b"nonempty fixture")
    invoke(engine, "migration-preview", connected, target, "--mapping", payload, succeeds=False)
    check_unchanged(source_tree, before)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", type=Path, help="path to the packaged sonustemper-engine executable")
    args = parser.parse_args()
    engine = [str(args.engine.resolve())] if args.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    with tempfile.TemporaryDirectory(prefix="sonustemper-migration-qa-") as directory:
        check_migration(engine, Path(directory).resolve())
    print("Native offline migration, draft restore, archived history, approval, idempotency, and path checks passed.")


if __name__ == "__main__":
    main()
