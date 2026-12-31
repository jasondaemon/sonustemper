"""Exercise immutable history overlays and protected export on generated archives."""

import argparse
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import sys
import tempfile

from check_native_wav_slice import ROOT, digest, invoke, write_fixture


def create_fixture(root):
    media = root / "Copied Media"
    song = media / "library" / "songs" / "fixture"
    song.mkdir(parents=True)
    wav = song / "Tone.wav"
    write_fixture(wav)
    mapped = root / "Mapped"
    album = mapped / "Artist" / "Album"
    final = album / "03 - normalized"
    final.mkdir(parents=True)
    approved = final / "Approved.wav"
    approved.write_bytes(wav.read_bytes())
    relative = "library/songs/fixture/Tone.wav"
    delivered = "normalized/Approved.wav"
    source = root / "offline.sqlite"
    with closing(sqlite3.connect(source)) as database, database:
        database.executescript("""
            CREATE TABLE songs (song_id TEXT PRIMARY KEY, source_rel TEXT, title TEXT);
            CREATE TABLE versions (version_id TEXT PRIMARY KEY, song_id TEXT, title TEXT);
            CREATE TABLE renditions (rendition_id INTEGER PRIMARY KEY, version_id TEXT, format TEXT, rel TEXT);
            CREATE TABLE album_jobs (id TEXT PRIMARY KEY, state TEXT);
        """)
        database.executemany("INSERT INTO songs VALUES (?, ?, ?)", (
            ("S1", relative, "Historic Title"), ("S2", relative, "Other Song"),
        ))
        database.executemany("INSERT INTO versions VALUES (?, ?, ?)", (
            ("V1", "S1", "Historic Version"), ("V2", "S2", "Other Version"),
        ))
        database.execute("INSERT INTO renditions VALUES (1, 'V1', 'wav', ?)", (relative,))
        database.execute("INSERT INTO album_jobs VALUES ('J1', ?)", (json.dumps({
            "status": "complete", "settings": {"source": "raw"}, "album_key": json.dumps(["Web", "Artist", "Album"]),
            "results": [{"files": [delivered], "output_sha256": {delivered: digest(approved)}}],
        }),))
    return media, wav, mapped, album, approved, relative, delivered, source


def check_archive(engine, root):
    media, wav, mapped, album, approved, relative, delivered, source = create_fixture(root)
    native = root / "native.sqlite"
    mapping = json.dumps({"origin": "fixture", "locations": {"Web": str(mapped)}, "media_root": str(media)})
    original_db = digest(source)
    original_wav = digest(wav)
    preview = invoke(engine, "migration-preview", source, native, "--mapping", mapping)
    imported = invoke(engine, "migration-import", source, native, "--mapping", mapping, "--approval", preview["approval"])
    assert imported["imported"] == 5
    with closing(sqlite3.connect(native)) as database:
        original = database.execute("SELECT * FROM native_web_history ORDER BY legacy_id").fetchall()

    def run(name, *arguments, succeeds=True):
        return invoke(engine, name, native, *arguments, succeeds=succeeds)

    def records():
        return {item["id"]: item for item in run("migration-history")["records"]}

    run("archive-rename", "fixture", "song", "S1", "--title", "Display Song")
    run("archive-rename", "fixture", "version", "V1", "--title", "Display Version")
    run("archive-prefer", "fixture", "S1", "--version", "V1")
    run("archive-prefer", "fixture", "S1", "--version", "V2", succeeds=False)
    run("archive-hide", "fixture", "song", "S1")
    changed = records()
    assert changed["S1"]["title"] == "Display Song" and changed["S1"]["original_title"] == "Historic Title"
    assert changed["S1"]["hidden"] and changed["V1"]["hidden_by_parent"] and changed["V1"]["preferred"]
    assert changed["V1"]["title"] == "Display Version"
    run("archive-hide", "fixture", "song", "S1", "--restore")
    run("archive-rename", "fixture", "version", "V1", "--title", "")
    assert not records()["V1"]["hidden_by_parent"] and records()["V1"]["title"] == "Historic Version"
    run("archive-select", "fixture", "version", "V1", "--media", relative)
    assert run("migration-history")["selection"]["media"] == relative

    output = root / "Exported.wav"
    receipt = run("archive-export", "fixture", "version", "V1", relative, output)
    assert digest(output) == original_wav == receipt["sha256"] and not receipt["historic_checksum_verified"]
    run("archive-export", "fixture", "version", "V1", relative, output, succeeds=False)
    run("archive-export", "fixture", "version", "V1", relative, album / "Protected.wav", succeeds=False)
    assert not (album / "Protected.wav").exists()
    receipt = run("archive-export", "fixture", "job", "J1", delivered, root / "Approved.wav")
    assert receipt["historic_checksum_verified"]
    original_approved = approved.read_bytes()
    with approved.open("ab") as output_file:
        output_file.write(b"changed")
    assert records()["J1"]["payload"]["outputs"][0]["has_historic_checksum"]
    run("archive-resolve", "fixture", "job", "J1", delivered, succeeds=False)
    run("archive-export", "fixture", "job", "J1", delivered, root / "Changed.wav", succeeds=False)
    assert not (root / "Changed.wav").exists()
    independent = root / "Outside.wav"
    independent.write_bytes(wav.read_bytes())
    wav.unlink()
    wav.symlink_to(independent)
    assert records()["V1"]["payload"]["renditions"][0]["media"]["available"] is False
    run("archive-export", "fixture", "version", "V1", relative, root / "Linked.wav", succeeds=False)
    assert not (root / "Linked.wav").exists() and digest(independent) == original_wav

    snapshot = digest(native)
    known = ("fixture", "job", "J1", delivered)
    run("archive-reconcile-preview", *known, approved, succeeds=False)
    replacement = root / "Replacement Delivery.wav"
    replacement.write_bytes(original_approved)
    plan = run("archive-reconcile-preview", *known, replacement)
    assert plan["historic_checksum_verified"] and not plan["requires_confirmation"]
    assert digest(native) == snapshot, "Verification preview must not write to the destination database"
    run("archive-reconcile-apply", *known, replacement, "--approval", plan["approval"])
    known_link = run("archive-resolve", *known)
    assert known_link == {"path": str(replacement), "reconciled": True}
    row = records()["J1"]["payload"]["outputs"][0]
    assert row["original_path"] == str(approved) and row["historic_checksum_verified"] and row["available"]
    linked_export = root / "Linked Delivery.wav"
    receipt = run("archive-export", *known, linked_export)
    assert receipt["historic_checksum_verified"] and linked_export.read_bytes() == original_approved
    with replacement.open("ab") as altered:
        altered.write(b"changed")
    assert not records()["J1"]["payload"]["outputs"][0]["available"]
    run("archive-resolve", *known, succeeds=False)
    run("archive-export", *known, root / "Stale Link.wav", succeeds=False)
    assert not (root / "Stale Link.wav").exists()
    approved.write_bytes(original_approved)
    run("archive-resolve", *known, succeeds=False)
    run("archive-reconcile-remove", *known)
    assert run("archive-resolve", *known) == {"path": str(approved), "reconciled": False}
    assert replacement.read_bytes() == original_approved + b"changed"

    unverified = ("fixture", "version", "V1", relative)
    old = independent.read_bytes()
    plan = run("archive-reconcile-preview", *unverified, independent)
    assert plan["requires_confirmation"] and not plan["historic_checksum_verified"]
    run("archive-reconcile-apply", *unverified, independent, "--approval", plan["approval"], succeeds=False)
    independent.write_bytes(old + b"changed after approval")
    run("archive-reconcile-apply", *unverified, independent, "--approval", plan["approval"], "--confirm-unverified", succeeds=False)
    independent.write_bytes(old)
    plan = run("archive-reconcile-preview", *unverified, independent)
    run("archive-reconcile-apply", *unverified, independent, "--approval", plan["approval"], "--confirm-unverified")
    assert run("archive-resolve", *unverified)["path"] == str(independent)
    no_hash_export = root / "Pinned Replacement.wav"
    receipt = run("archive-export", *unverified, no_hash_export)
    assert not receipt["historic_checksum_verified"] and digest(no_hash_export) == digest(independent)
    with independent.open("ab") as altered:
        altered.write(b"new pinned mismatch")
    run("archive-resolve", *unverified, succeeds=False)
    run("archive-reconcile-remove", *unverified)
    assert wav.is_symlink() and independent.read_bytes() == old + b"new pinned mismatch"

    with closing(sqlite3.connect(native)) as database:
        assert database.execute("SELECT * FROM native_web_history ORDER BY legacy_id").fetchall() == original
        assert database.execute("SELECT count(*) FROM native_archive_exports").fetchone() == (4,)
        assert database.execute("SELECT action FROM native_archive_media_events ORDER BY id").fetchall() == [
            ("linked",), ("restored",), ("linked",), ("restored",),
        ]
    assert digest(source) == original_db


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--engine", type=Path, help="Use the bundled sonustemper-engine executable")
    mode.add_argument("--fixture", type=Path, help="Create a new synthetic archive folder for manual UI testing")
    args = parser.parse_args()
    if args.fixture:
        root = args.fixture.resolve()
        root.mkdir(exist_ok=False, parents=False)
        media, wav, mapped, _, approved, _, _, source = create_fixture(root)
        print(f"Offline database: {source}")
        print(f"Map Web to: {mapped}")
        print(f"Copied web media folder: {media}")
        print(f"After import, move {approved} somewhere else in {root} to test a verified replacement.")
        print(f"After import, move {wav} somewhere else in {root} to test explicit unverified confirmation.")
        return
    engine = [str(args.engine.resolve())] if args.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    with tempfile.TemporaryDirectory(prefix="sonustemper-archive-") as directory:
        check_archive(engine, Path(directory).resolve())
    print("Archive overlays, protected exports, pinned reconciliation, stale links, and original mapping restoration passed.")


if __name__ == "__main__":
    main()
