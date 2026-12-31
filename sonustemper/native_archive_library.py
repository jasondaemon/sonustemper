"""Local presentation and exact export for immutable imported archive records."""

from contextlib import closing, contextmanager
import hashlib
import os
from pathlib import Path
import re
import sqlite3
import stat
import tempfile
from time import time

from sonustemper.album_layout import child, stage_dir
from sonustemper.native_migration import decode_object, encode, existing_db, exists_table, media_reference, readonly_db
from sonustemper.native_review_exports import rename_new


DISPLAY = """CREATE TABLE IF NOT EXISTS native_archive_display (
    origin TEXT NOT NULL, kind TEXT NOT NULL, legacy_id TEXT NOT NULL,
    display_title TEXT, hidden INTEGER NOT NULL DEFAULT 0, preferred_version TEXT,
    PRIMARY KEY (origin, kind, legacy_id)
)"""
SELECTION = """CREATE TABLE IF NOT EXISTS native_archive_selection (
    slot INTEGER PRIMARY KEY CHECK(slot = 1), origin TEXT NOT NULL,
    kind TEXT NOT NULL, legacy_id TEXT NOT NULL, media TEXT
)"""
EXPORTS = """CREATE TABLE IF NOT EXISTS native_archive_exports (
    id INTEGER PRIMARY KEY, origin TEXT NOT NULL, kind TEXT NOT NULL, legacy_id TEXT NOT NULL,
    media TEXT NOT NULL, destination TEXT NOT NULL, sha256 TEXT NOT NULL, exported_at REAL NOT NULL
)"""
LINKS = """CREATE TABLE IF NOT EXISTS native_archive_media_links (
    origin TEXT NOT NULL, kind TEXT NOT NULL, legacy_id TEXT NOT NULL, media TEXT NOT NULL,
    replacement TEXT NOT NULL, sha256 TEXT NOT NULL, historical_match INTEGER NOT NULL, linked_at REAL NOT NULL,
    PRIMARY KEY (origin, kind, legacy_id, media)
)"""
LINK_EVENTS = """CREATE TABLE IF NOT EXISTS native_archive_media_events (
    id INTEGER PRIMARY KEY, origin TEXT NOT NULL, kind TEXT NOT NULL, legacy_id TEXT NOT NULL, media TEXT NOT NULL,
    action TEXT NOT NULL, replacement TEXT NOT NULL, sha256 TEXT NOT NULL,
    historical_match INTEGER NOT NULL, event_at REAL NOT NULL
)"""


def record(connection, origin, kind, legacy_id):
    if not exists_table(connection, "native_web_history"):
        raise ValueError("Import an offline web archive first")
    value = connection.execute(
        "SELECT * FROM native_web_history WHERE origin = ? AND kind = ? AND legacy_id = ?",
        (origin, kind, legacy_id),
    ).fetchone()
    if value is None:
        raise ValueError("The archived record is unavailable")
    return {**dict(value), "payload": decode_object(value["payload"], "Archive record")}


@contextmanager
def writable(database):
    path = existing_db(database)
    with closing(sqlite3.connect(f"{path.as_uri()}?mode=rw", uri=True)) as connection, connection:
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA trusted_schema = OFF")
        connection.execute("BEGIN IMMEDIATE")
        yield connection


def overlay(connection, origin, kind, legacy_id, column, value):
    if column not in ("display_title", "hidden", "preferred_version"):
        raise ValueError("Invalid archive display preference")
    connection.execute(DISPLAY)
    connection.execute(
        f"""INSERT INTO native_archive_display (origin, kind, legacy_id, {column}) VALUES (?, ?, ?, ?)
        ON CONFLICT (origin, kind, legacy_id) DO UPDATE SET {column} = excluded.{column}""",
        (origin, kind, legacy_id, value),
    )


def library_record(connection, origin, kind, legacy_id):
    if kind not in ("song", "version"):
        raise ValueError("Choose an archived song or version")
    return record(connection, origin, kind, legacy_id)


def rename(database, origin, kind, legacy_id, title):
    title = title.strip()
    if len(title) > 200 or any(ord(character) < 32 for character in title):
        raise ValueError("Use a display name of up to 200 printable characters")
    with writable(database) as connection:
        library_record(connection, origin, kind, legacy_id)
        overlay(connection, origin, kind, legacy_id, "display_title", title or None)
    return {"ok": True, "title": title or None}


def visibility(database, origin, kind, legacy_id, hidden):
    with writable(database) as connection:
        library_record(connection, origin, kind, legacy_id)
        overlay(connection, origin, kind, legacy_id, "hidden", int(hidden))
    return {"ok": True, "hidden": hidden}


def parent_song(payload):
    version = payload.get("version")
    return version.get("song_id") if isinstance(version, dict) else None


def prefer(database, origin, song_id, version_id):
    with writable(database) as connection:
        library_record(connection, origin, "song", song_id)
        if version_id is not None:
            version = library_record(connection, origin, "version", version_id)
            if parent_song(version["payload"]) != song_id:
                raise ValueError("The version does not belong to this archived song")
        overlay(connection, origin, "song", song_id, "preferred_version", version_id)
    return {"ok": True, "preferred_version": version_id}


def files_in(payload):
    return [*([payload["media"]] if "media" in payload else []),
            *(item["media"] for item in payload.get("renditions", [])), *payload.get("outputs", [])]


def media_for(item, relative):
    matches = [media for media in files_in(item["payload"]) if media["relative"] == relative]
    if not matches or len({media["path"] for media in matches}) != 1:
        raise ValueError("The selected archived media reference is missing or ambiguous")
    return matches[0]


def select(database, origin, kind, legacy_id, relative):
    with writable(database) as connection:
        selected = record(connection, origin, kind, legacy_id)
        if relative is not None:
            media_for(selected, relative)
        connection.execute(SELECTION)
        connection.execute("INSERT OR REPLACE INTO native_archive_selection VALUES (1, ?, ?, ?, ?)",
                           (origin, kind, legacy_id, relative))
    return {"ok": True}


def saved_selection(connection):
    if not exists_table(connection, "native_archive_selection"):
        return None
    row = connection.execute("SELECT origin, kind, legacy_id, media FROM native_archive_selection WHERE slot = 1").fetchone()
    return {"origin": row[0], "kind": row[1], "id": row[2], "media": row[3]} if row else None


def recorded_media_root(path, relative):
    parts = relative.split("/")
    if (not path.is_absolute() or not 1 < len(parts) < len(path.parts) or parts[0] != "library"
            or tuple(parts) != path.parts[-len(parts):]):
        raise ValueError("The archived media path does not match its recorded library root")
    return path.parents[len(parts) - 1]


def mapped_file(item, media):
    path = Path(media["path"])
    if not path.is_absolute():
        raise ValueError("The archived media reference is invalid")
    relative = media["relative"]
    if item["kind"] in ("song", "version"):
        root = recorded_media_root(path, relative)
        if str(path) != media_reference(str(root), relative)["path"]:
            raise ValueError("The archived media path does not match its recorded reference")
    elif item["kind"] == "job" and item["album"]:
        root = Path(item["album"])
        stage, name = relative.split("/")
        if stage not in ("mastered", "clean", "normalized", "mp3s", "lyrics"):
            raise ValueError("The archived delivery stage is invalid")
        if path != child(stage_dir(root, stage), name):
            raise ValueError("The archived delivery location changed")
    else:
        raise ValueError("This archive record does not contain media")
    return path, root


def link_for(connection, key):
    if not exists_table(connection, "native_archive_media_links"):
        return None
    row = connection.execute(
        "SELECT * FROM native_archive_media_links WHERE origin = ? AND kind = ? AND legacy_id = ? AND media = ?", key,
    ).fetchone()
    return dict(row) if row else None


def checked_path(path):
    if not path.is_absolute() or path.resolve(strict=True) != path or not path.is_file():
        raise ValueError("The archived media is unavailable or its path changed")
    return path


def verified_digest(path):
    checked_path(path)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
        before = os.fstat(source.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError("Choose a readable archived media file")
        checksum = hashlib.file_digest(source, "sha256").hexdigest()
        after = path.stat(follow_symlinks=False)
        if (not os.path.samestat(before, after) or before.st_size != after.st_size
                or before.st_mtime_ns != after.st_mtime_ns or before.st_ctime_ns != after.st_ctime_ns):
            raise ValueError("The archived media changed while it was being checked")
    return checksum


def original_path(item, media):
    path, _ = mapped_file(item, media)
    return checked_path(path)


def resolved_path(item, media, link):
    expected = prior_digest(item, media["relative"])
    if link is not None:
        path = Path(link["replacement"])
        if verified_digest(path) != link["sha256"] or (expected is not None and link["sha256"] != expected):
            raise ValueError("The replacement media changed since it was linked")
    else:
        path = original_path(item, media)
        if expected is not None and verified_digest(path) != expected:
            raise ValueError("The archived source does not match its recorded delivery checksum")
    return path


def resolve_media(database, origin, kind, legacy_id, relative):
    with readonly_db(existing_db(database)) as connection:
        item = record(connection, origin, kind, legacy_id)
        media = media_for(item, relative)
        link = link_for(connection, (origin, kind, legacy_id, relative))
        path = resolved_path(item, media, link)
    return {"path": str(path), "reconciled": link is not None}


def reconcile_plan(connection, database, key, candidate):
    item = record(connection, *key[:3])
    media = media_for(item, key[3])
    expected = prior_digest(item, key[3])
    link = link_for(connection, key)
    try:
        original = original_path(item, media)
        original_available = expected is None or verified_digest(original) == expected
    except (OSError, ValueError):
        original_available = False
    if original_available and link is None:
        raise ValueError("The original archived file is still available")
    if candidate.is_symlink():
        raise ValueError("Choose the replacement file itself")
    candidate = candidate.resolve(strict=True)
    if not candidate.suffix or candidate.suffix.lower() != Path(media["path"]).suffix.lower():
        raise ValueError("Choose a replacement with the archived file extension")
    checksum = verified_digest(candidate)
    if expected is not None and expected != checksum:
        raise ValueError("The replacement does not match the recorded historical checksum")
    approval = hashlib.sha256(encode([
        str(database), key, item["source_sha256"], media["path"], str(candidate), checksum,
        expected, original_available, link,
    ]).encode()).hexdigest()
    return {"original_path": media["path"], "replacement_path": str(candidate), "sha256": checksum,
            "historic_checksum_verified": expected is not None, "requires_confirmation": expected is None,
            "approval": approval}


def preview_reconcile(database, origin, kind, legacy_id, relative, candidate):
    database = existing_db(database)
    with readonly_db(database) as connection:
        return reconcile_plan(connection, database, (origin, kind, legacy_id, relative), candidate)


def link_event(connection, key, action, replacement, checksum, historical_match, now):
    connection.execute(LINK_EVENTS)
    connection.execute("""INSERT INTO native_archive_media_events
        (origin, kind, legacy_id, media, action, replacement, sha256, historical_match, event_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        (*key, action, replacement, checksum, historical_match, now),
    )


def apply_reconcile(database, origin, kind, legacy_id, relative, candidate, approval, confirm_unverified=False):
    database = existing_db(database)
    key = (origin, kind, legacy_id, relative)
    with writable(database) as connection:
        plan = reconcile_plan(connection, database, key, candidate)
        if plan["approval"] != approval:
            raise ValueError("The replacement or archive changed. Preview the link again.")
        if plan["requires_confirmation"] and not confirm_unverified:
            raise ValueError("Confirm this replacement explicitly because the archive has no historical checksum")
        now = time()
        replacement, checksum = plan["replacement_path"], plan["sha256"]
        match = int(plan["historic_checksum_verified"])
        connection.execute(LINKS)
        connection.execute("""INSERT OR REPLACE INTO native_archive_media_links
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)""", (*key, replacement, checksum, match, now))
        link_event(connection, key, "linked", replacement, checksum, match, now)
    return {"ok": True}


def remove_reconcile(database, origin, kind, legacy_id, relative):
    key = (origin, kind, legacy_id, relative)
    with writable(database) as connection:
        media_for(record(connection, *key[:3]), relative)
        link = link_for(connection, key)
        if link is not None:
            connection.execute(
                "DELETE FROM native_archive_media_links WHERE origin = ? AND kind = ? AND legacy_id = ? AND media = ?", key,
            )
            link_event(connection, key, "restored", link["replacement"], link["sha256"], link["historical_match"], time())
    return {"ok": True}


def decorate(connection, records):
    preferences = {}
    if exists_table(connection, "native_archive_display"):
        preferences = {(row["origin"], row["kind"], row["legacy_id"]): row for row in connection.execute(
            "SELECT * FROM native_archive_display",
        )}
    links = {}
    if exists_table(connection, "native_archive_media_links"):
        links = {(row["origin"], row["kind"], row["legacy_id"], row["media"]): row for row in connection.execute(
            "SELECT * FROM native_archive_media_links",
        )}
    for item in records:
        key = (item["origin"], item["kind"], item["id"])
        preference = preferences.get(key)
        parent_id = parent_song(item["payload"])
        parent = preferences.get((item["origin"], "song", parent_id))
        original = item["payload"].get(item["kind"], {})
        title = (original.get("title") or original.get("label")) if isinstance(original, dict) else None
        item.update({
            "title": (preference["display_title"] if preference else None) or title,
            "original_title": title,
            "hidden": bool(preference["hidden"]) if preference else False,
            "hidden_by_parent": bool(parent["hidden"]) if parent else False,
            "parent_id": parent_id,
            "preferred_version": preference["preferred_version"] if preference else None,
            "preferred": parent["preferred_version"] == item["id"] if parent else False,
        })
        for media in files_in(item["payload"]):
            link = links.get((*key, media["relative"]))
            if link is not None:
                media.update(original_path=media["path"], replacement_path=link["replacement"], reconciled=True,
                             historic_checksum_verified=bool(link["historical_match"]))
            try:
                if link is None:
                    media["has_historic_checksum"] = prior_digest(item, media["relative"]) is not None
                    path = original_path(item, media)
                else:
                    path = resolved_path(item, media, link)
                media.update(path=str(path), available=True)
            except (OSError, ValueError, KeyError, IndexError):
                media["available"] = False
    return {"records": records, "selection": saved_selection(connection)}


def prior_digest(item, relative):
    state = item["payload"].get("web_state", {})
    for row in state.get("results", []):
        hashes = row.get("output_sha256")
        if hashes is None:
            continue
        if not isinstance(hashes, dict):
            raise ValueError("The archived delivery checksums are invalid")
        checksum = hashes.get(relative)
        if checksum is not None:
            if not isinstance(checksum, str) or re.fullmatch(r"[a-fA-F0-9]{64}", checksum) is None:
                raise ValueError("The archived delivery checksum is invalid")
            return checksum.lower()
    return None


def protected_roots(connection):
    roots = set()
    rows = connection.execute("SELECT kind, album, payload FROM native_web_history WHERE kind != 'draft'")
    for row in rows:
        if row["kind"] == "job" and row["album"] is not None:
            roots.add(Path(row["album"]).resolve())
            continue
        item = {**dict(row), "payload": decode_object(row["payload"], "Archive record")}
        for media in files_in(item["payload"]):
            try:
                root = recorded_media_root(Path(media["path"]), media["relative"])
                roots.add(root.resolve())
            except (OSError, ValueError, KeyError, IndexError):
                continue
    return roots


def export_media(database, origin, kind, legacy_id, relative, destination):
    with readonly_db(existing_db(database)) as connection:
        item = record(connection, origin, kind, legacy_id)
        media = media_for(item, relative)
        link = link_for(connection, (origin, kind, legacy_id, relative))
        expected = prior_digest(item, relative)
        path = resolved_path(item, media, link)
        protected_locations = protected_roots(connection)
        pinned = link["sha256"] if link is not None else expected
    destination = destination.parent.resolve(strict=True) / destination.name
    if any(destination.is_relative_to(root) for root in protected_locations):
        raise ValueError("Choose an export destination outside the mapped archive folder")
    if not path.suffix or destination.suffix.lower() != path.suffix.lower():
        raise ValueError("Export with the archived file extension to preserve its format")
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"Will not replace {destination.name}")
    with tempfile.TemporaryDirectory(prefix=".sonustemper-archive-", dir=destination.parent) as folder:
        pending = Path(folder) / "copy"
        written = hashlib.sha256()
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as original:
            state = os.fstat(original.fileno())
            if not stat.S_ISREG(state.st_mode):
                raise ValueError("Choose a readable archived media file")
            with pending.open("xb") as output:
                for chunk in iter(lambda: original.read(1024 * 1024), b""):
                    output.write(chunk)
                    written.update(chunk)
                output.flush()
                os.fsync(output.fileno())
            original.seek(0)
            actual = hashlib.file_digest(original, "sha256").hexdigest()
            if not os.path.samestat(path.stat(follow_symlinks=False), state) or actual != written.hexdigest():
                raise ValueError("The archived source changed while it was being copied")
            if pinned is not None and pinned != actual:
                raise ValueError("The archived source does not match its recorded checksum")
        rename_new(pending, destination)
    receipt = {"exported_path": str(destination), "sha256": actual, "historic_checksum_verified": expected is not None}
    try:
        with writable(database) as connection:
            connection.execute(EXPORTS)
            connection.execute(
                """INSERT INTO native_archive_exports
                    (origin, kind, legacy_id, media, destination, sha256, exported_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)""",
                (origin, kind, legacy_id, relative, str(destination), actual, time()),
            )
    except (OSError, ValueError, sqlite3.Error) as error:
        return {**receipt, "warning": f"The export succeeded. Its private receipt could not be saved: {error}"}
    return receipt
