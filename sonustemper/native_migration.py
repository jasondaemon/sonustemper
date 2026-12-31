"""Read-only preview and transactional import of offline web SQLite snapshots."""

from contextlib import closing, contextmanager
from datetime import date
import hashlib
import json
from pathlib import Path, PurePosixPath
import sqlite3
import tempfile
from time import time

from sonustemper.album_layout import child, flat_raw, stage_dir, visible_files
from sonustemper.native_render_settings import TRACK_FIELDS, catalog, parse_settings


KINDS = ("draft", "job", "song", "version")
DELIVERY_STAGES = {"mastered", "clean", "normalized", "mp3s", "lyrics"}
SCHEMA = """CREATE TABLE IF NOT EXISTS native_web_history (
    origin TEXT NOT NULL,
    kind TEXT NOT NULL,
    legacy_id TEXT NOT NULL,
    album TEXT,
    stage TEXT,
    imported_at REAL NOT NULL,
    source_sha256 TEXT NOT NULL,
    payload TEXT NOT NULL,
    PRIMARY KEY (origin, kind, legacy_id)
)"""


def encode(value):
    return json.dumps(value, sort_keys=True, allow_nan=False)


def mapping_from_json(payload):
    value = json.loads(payload)
    if not isinstance(value, dict) or value.keys() - {"origin", "locations", "media_root"}:
        raise ValueError("Use origin, locations, and optional media_root in the migration mapping")
    origin = value.get("origin")
    if not isinstance(origin, str) or not origin or origin != origin.strip() or len(origin) > 100:
        raise ValueError("Give the web source a stable migration origin name")
    locations = value.get("locations", {})
    if not isinstance(locations, dict) or any(not key for key in locations):
        raise ValueError("Map each web location label to an explicit native album root")

    def root(path):
        if not isinstance(path, str) or not Path(path).is_absolute() or not Path(path).is_dir():
            raise ValueError("Mapped roots must be absolute, accessible directories")
        return str(Path(path).resolve(strict=True))

    media_root = value.get("media_root")
    return {"origin": origin, "locations": {name: root(path) for name, path in locations.items()},
            "media_root": root(media_root) if media_root is not None else None}


def existing_db(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("Choose an existing SQLite database file")
    return path.resolve(strict=True)


def safe_snapshot(path):
    for suffix in ("-wal", "-journal"):
        sidecar = path.with_name(path.name + suffix)
        if sidecar.is_symlink() or (sidecar.exists() and sidecar.stat().st_size):
            raise ValueError("Choose a standalone, offline SQLite backup without a WAL or rollback journal")


@contextmanager
def readonly_db(path):
    safe_snapshot(path)
    # Immutable read avoids creating SQLite WAL/SHM or locks alongside the input.
    with closing(sqlite3.connect(f"{path.as_uri()}?mode=ro&immutable=1", uri=True)) as database:
        database.row_factory = sqlite3.Row
        database.execute("PRAGMA query_only = ON")
        database.execute("PRAGMA trusted_schema = OFF")
        yield database


def file_digest(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def target_path(destination, source, mapping):
    if destination.is_symlink() or destination.is_dir():
        raise ValueError("Choose a separate native SQLite destination file")
    destination = destination.resolve()
    if destination == source or (destination.exists() and destination.samefile(source)):
        raise ValueError("The web source and native database must be separate")
    roots = [*mapping["locations"].values(), mapping["media_root"]]
    if any(root and destination.is_relative_to(root) for root in roots):
        raise ValueError("Store the native database outside mapped media and album roots")
    return destination


def exists_table(database, name):
    return database is not None and database.execute(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?", (name,),
    ).fetchone() is not None


def table_rows(database, name, fields):
    if not exists_table(database, name):
        return []
    columns = {item[1] for item in database.execute(f"PRAGMA table_info({name})")}
    if not set(fields) <= columns:
        raise ValueError(f"Unsupported web schema for {name}: missing {', '.join(sorted(set(fields) - columns))}")
    return (dict(row) for row in database.execute(f"SELECT * FROM {name} ORDER BY {fields[0]}"))


def decode_object(value, label):
    result = json.loads(value)
    if not isinstance(result, dict):
        raise ValueError(f"{label} must contain a JSON object")
    return result


def source_album(mapping, location, artist, album):
    root = mapping["locations"].get(location)
    if root is None:
        raise ValueError(f"No explicit mapping for web location {location}")
    path = child(child(Path(root), artist), album)
    if not path.is_dir():
        raise ValueError("The mapped album folder is unavailable")
    return path


def session_location(raw, *, include_stage):
    parts = json.loads(raw)
    count = 4 if include_stage else 3
    if not isinstance(parts, list) or len(parts) != count or any(not isinstance(item, str) or not item for item in parts):
        raise ValueError("Invalid web location/artist/album key")
    return parts


def voice_fields(raw):
    if not isinstance(raw, dict):
        raise ValueError("Invalid web voice settings")
    defaults = {
        "deesser": {"enabled": False, "freq_hz": 6500, "amount_db": 0},
        "vocal_smooth": {"enabled": False, "freq_hz": 4500, "amount_db": 0},
        "deharsh": {"enabled": False, "freq_hz": 3200, "amount_db": 0},
    }
    result = {"bypass": raw.get("bypass", False)}
    for name, fields in defaults.items():
        value = raw.get(name, {})
        if not isinstance(value, dict):
            raise ValueError(f"Invalid web voice settings for {name}")
        result[name] = {**fields, **value}
    return result


def web_processing(raw, known_presets):
    if not isinstance(raw, dict):
        raise ValueError("Web processing settings must be an object")
    unsupported = raw.keys() - TRACK_FIELDS - {"stereo_width"}
    if unsupported:
        raise ValueError(f"Unsupported web processing fields: {', '.join(sorted(unsupported))}")
    fields = {**raw}
    if "stereo_width" in fields:
        fields["width"] = fields.pop("stereo_width")
    if "preset" in fields:
        fields["preset"] = fields["preset"] or "none"
        if fields["preset"] not in known_presets:
            raise ValueError(f"The web tone preset is not bundled: {fields['preset']}")
    if "voice_controls" in fields:
        fields["voice_controls"] = voice_fields(fields["voice_controls"])
    if "corrections" in fields:
        if not isinstance(fields["corrections"], dict):
            raise ValueError("Invalid web correction settings")
        corrections = {}
        for name, correction in fields["corrections"].items():
            if not isinstance(correction, dict) or not isinstance(correction.get("options", {}), dict):
                raise ValueError(f"Invalid web correction settings for {name}")
            corrections[name] = {**correction, "options": {
                key: int(value) if type(value) is bool else value for key, value in correction.get("options", {}).items()
            }}
        fields["corrections"] = corrections
    return fields


def swift_processing(raw):
    normalized = parse_settings(encode(raw))
    if normalized["noise"] and not normalized["noise_selections"]:
        normalized["noise_selections"] = [normalized["noise"]]
    normalized["noise"] = None
    normalized["voice_controls"] = voice_fields(normalized["voice_controls"])
    return {field: normalized[field] for field in TRACK_FIELDS}


def native_draft(web, known_presets):
    data = web.get("albumSettings")
    if not isinstance(data, dict) or not isinstance(web.get("defaults"), dict):
        raise ValueError("Unsupported web Studio draft shape")
    raw = web_processing(web["defaults"], known_presets)
    raw.setdefault("cleanup_enabled", bool(raw.get("corrections")))
    raw.setdefault("cleanup_version", 1)
    raw.setdefault("noise_enabled", bool(raw.get("noise")))
    base = swift_processing(raw)
    overrides = web.get("overrides", {})
    if not isinstance(overrides, dict):
        raise ValueError("Invalid web per-track overrides")
    track_overrides = {}
    for name, override in overrides.items():
        fields = web_processing(override, known_presets)
        merged = {**base, **fields}
        if fields.get("noise") and "noise_selections" not in fields:
            merged["noise_selections"] = []
        track_overrides[name] = swift_processing(merged)
    tags = web.get("tags", {})
    if not isinstance(tags, dict) or any(not isinstance(value, dict) for value in tags.values()):
        raise ValueError("Invalid web track tags")
    allowed = {"lufs", "peak", "balance", "artist", "album_artist", "album", "year", "cover"}
    if data.keys() - allowed - {"profile"}:
        raise ValueError("Unsupported web album delivery fields")
    draft = parse_settings(encode({
        **base, **{key: value for key, value in data.items() if key in allowed},
        "share_tone": web.get("shareTone", False),
        "track_overrides": track_overrides,
        "tags": {key: {"title": "", "number": "", **value} for key, value in tags.items()},
    }))
    draft["year"] = draft["year"] or date.today().year
    return draft


def media_reference(root, relative):
    if root is None:
        raise ValueError("Add an explicit media_root for web song and rendition paths")
    if not isinstance(relative, str) or "\\" in relative or "\x00" in relative:
        raise ValueError("Invalid web library media path")
    parts = relative.split("/")
    if PurePosixPath(relative).is_absolute() or parts[0] != "library" or len(parts) < 2:
        raise ValueError("Web media references must be relative library paths")
    path = Path(root)
    for part in parts:
        path = child(path, part)
    return {"relative": relative, "path": str(path), "available": path.is_file()}


def historic_outputs(album, state):
    results = state.get("results", [])
    if not isinstance(results, list):
        raise ValueError("Invalid web job output history")
    files = []
    for result in results:
        if not isinstance(result, dict) or not isinstance(result.get("files", []), list):
            raise ValueError("Invalid web job output history")
        for relative in result.get("files", []):
            if not isinstance(relative, str) or relative.count("/") != 1:
                raise ValueError("Invalid web job delivery path")
            stage, name = relative.split("/")
            if stage not in DELIVERY_STAGES:
                raise ValueError("Invalid web job delivery stage")
            path = child(stage_dir(album, stage), name)
            files.append({"relative": relative, "path": str(path), "available": path.is_file()})
    return files


def missing_media(payload):
    references = []
    if "media" in payload:
        references.append(payload["media"])
    references.extend(row["media"] for row in payload.get("renditions", []))
    references.extend(payload.get("outputs", []))
    return any(not reference["available"] for reference in references)


def archive_identity(payload):
    # A loose medium can be reconnected later without changing any archive data.
    stable = {**payload}
    if "media" in stable:
        stable["media"] = {key: value for key, value in stable["media"].items() if key != "available"}
    if "renditions" in stable:
        stable["renditions"] = [{**row, "media": {
            key: value for key, value in row["media"].items() if key != "available"
        }} for row in stable["renditions"]]
    if "outputs" in stable:
        stable["outputs"] = [{key: value for key, value in row.items() if key != "available"} for row in stable["outputs"]]
    return stable


def metric_rows(source, table, key):
    return {row[key]: row for row in table_rows(source, table, (key,))}


def build_rows(source, destination, mapping):
    if not any(exists_table(source, name) for name in ("album_sessions", "album_jobs", "songs", "versions")):
        raise ValueError("No supported SonusTemper web tables were found in this snapshot")
    rows, accepted = [], []
    origin = mapping["origin"]
    known_presets = {"none", *(item["id"] for item in catalog()["presets"])}
    native_sessions = exists_table(destination, "album_sessions")
    native_history = exists_table(destination, "native_web_history")

    def row(kind, id, make):
        entry = {"kind": kind, "id": str(id)}
        try:
            payload, album, stage, session_key, draft = make()
            encoded = encode(payload)
            if album is not None:
                entry.update(album=str(album), stage=stage)
            stored = destination.execute(
                "SELECT payload FROM native_web_history WHERE origin = ? AND kind = ? AND legacy_id = ?",
                (origin, kind, str(id)),
            ).fetchone() if native_history else None
            if stored is not None and archive_identity(decode_object(stored[0], "Native history")) != archive_identity(payload):
                raise ValueError("This web record conflicts with previously archived history")
            session = destination.execute("SELECT draft FROM album_sessions WHERE id = ?", (session_key,)).fetchone() \
                if session_key is not None and native_sessions else None
            if session is not None and decode_object(session[0], "Native draft") != draft:
                raise ValueError("An existing native draft differs; move or keep it explicitly before importing this row")
            if stored is not None and (session_key is None or session is not None):
                entry["status"] = "existing"
            else:
                entry["status"] = "ready"
                accepted.append((entry, encoded, session_key, encode(draft) if draft is not None else None))
            if missing_media(payload):
                entry["reason"] = "Mapped media is unavailable. This row preserves metadata and its path."
        except (OSError, TypeError, ValueError) as exc:
            entry.update(status="blocked", reason=str(exc))
        rows.append(entry)

    for draft_row in table_rows(source, "album_sessions", ("id", "draft")):
        def draft_entry():
            location, artist, album_name, stage = session_location(draft_row["id"], include_stage=True)
            if stage not in ("raw", "mastered"):
                raise ValueError("Unsupported web source stage")
            album = source_album(mapping, location, artist, album_name)
            web = decode_object(draft_row["draft"], "Web draft")
            mapped = native_draft(web, known_presets)
            folder = stage_dir(album, stage)
            sources = flat_raw(album) if stage == "raw" and not folder.exists() else visible_files(folder, ".wav")
            if not sources:
                raise ValueError("No WAV tracks are available in the mapped album stage")
            missing = (mapped["track_overrides"].keys() | mapped["tags"].keys()) - {path.name for path in sources}
            if missing:
                raise ValueError(f"Draft track names are unavailable in the mapped stage: {', '.join(sorted(missing))}")
            return {"web_draft": web}, album, stage, json.dumps([str(album), stage]), mapped

        row("draft", draft_row["id"], draft_entry)

    for job in table_rows(source, "album_jobs", ("id", "state")):
        def job_entry():
            state = decode_object(job["state"], "Web job state")
            location, artist, album_name = session_location(state.get("album_key"), include_stage=False)
            settings = state.get("settings")
            stage = settings.get("source") if isinstance(settings, dict) else None
            if stage not in ("raw", "mastered"):
                raise ValueError("Web job has no compatible source stage")
            album = source_album(mapping, location, artist, album_name)
            files = historic_outputs(album, state) if state.get("status") == "complete" else []
            payload = {"web_state": state, "outputs": files, "archived": True, "reviewable": False}
            return payload, album, stage, None, None

        row("job", job["id"], job_entry)

    songs = metric_rows(source, "song_metrics", "song_id")
    versions = metric_rows(source, "version_metrics", "version_id")
    renditions = {}
    for rendition in table_rows(source, "renditions", ("rendition_id", "version_id", "rel")):
        renditions.setdefault(rendition["version_id"], []).append(rendition)
    usable_songs = set()
    for song in table_rows(source, "songs", ("song_id", "source_rel")):
        def song_entry():
            media = media_reference(mapping["media_root"], song["source_rel"])
            return {"song": song, "metrics": songs.get(song["song_id"]), "media": media}, None, None, None, None

        row("song", song["song_id"], song_entry)
        if rows[-1]["status"] != "blocked":
            usable_songs.add(song["song_id"])
    for version in table_rows(source, "versions", ("version_id", "song_id")):
        def version_entry():
            if version["song_id"] not in usable_songs:
                raise ValueError("The parent song is missing or unmappable")
            related = [{**item, "media": media_reference(mapping["media_root"], item["rel"])}
                       for item in renditions.get(version["version_id"], [])]
            return {"version": version, "metrics": versions.get(version["version_id"]), "renditions": related}, None, None, None, None

        row("version", version["version_id"], version_entry)

    # Separate web labels explicitly mapped to the same album may collide. Do not choose a winner.
    session_groups = {}
    for entry, _, key, draft in accepted:
        if key is not None:
            session_groups.setdefault(key, []).append((entry, draft))
    for peers in session_groups.values():
        if len({draft for _, draft in peers}) > 1:
            for entry, _ in peers:
                entry.update(status="blocked", reason="Multiple mapped web drafts disagree for this native album and stage")
    return rows, [item for item in accepted if item[0]["status"] == "ready"]


def plan(source, destination, mapping, snapshot, target):
    rows, accepted = build_rows(source, destination, mapping)
    counts = {kind: {status: 0 for status in ("ready", "existing", "blocked")} for kind in KINDS}
    for row in rows:
        counts[row["kind"]][row["status"]] += 1
    approval = hashlib.sha256(encode([snapshot, str(target), mapping, rows, accepted]).encode()).hexdigest()
    return {"source_sha256": snapshot, "approval": approval, "counts": counts, "rows": rows}, accepted


def preview(source, destination, payload):
    source = existing_db(source)
    mapping = mapping_from_json(payload)
    target = target_path(destination, source, mapping)
    safe_snapshot(source)
    digest = file_digest(source)
    with readonly_db(source) as web:
        if target.exists():
            with readonly_db(target) as native:
                result, _ = plan(web, native, mapping, digest, target)
        else:
            result, _ = plan(web, None, mapping, digest, target)
    safe_snapshot(source)
    if file_digest(source) != digest:
        raise ValueError("The web snapshot changed. Create a fresh preview.")
    return result


def apply(source, destination, payload, approval):
    result = preview(source, destination, payload)
    if result["approval"] != approval:
        raise ValueError("The migration preview no longer matches. Review a new preview.")
    if not any(item["ready"] for item in result["counts"].values()):
        return {**result, "imported": 0}
    source = existing_db(source)
    mapping = mapping_from_json(payload)
    target = target_path(destination, source, mapping)
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        return import_transaction(source, target, target, mapping, result["source_sha256"], approval)
    with tempfile.TemporaryDirectory(prefix=".sonustemper-import-", dir=target.parent) as folder:
        pending = Path(folder) / "state.sqlite3"
        result = import_transaction(source, target, pending, mapping, result["source_sha256"], approval)
        # A concurrently-created destination wins. The approved import may be retried after preview.
        target.hardlink_to(pending)
    return result


def import_transaction(source, target, database, mapping, snapshot, approval):
    with readonly_db(source) as web, closing(sqlite3.connect(database, timeout=30)) as native, native:
        native.execute("PRAGMA trusted_schema = OFF")
        native.execute("BEGIN IMMEDIATE")
        result, accepted = plan(web, native, mapping, snapshot, target)
        if result["approval"] != approval:
            raise ValueError("The destination changed since preview. Review a new preview.")
        native.execute(SCHEMA)
        native.execute("CREATE TABLE IF NOT EXISTS album_sessions (id TEXT PRIMARY KEY, draft TEXT NOT NULL)")
        for row, payload_json, key, draft in accepted:
            if key is not None:
                native.execute("INSERT OR IGNORE INTO album_sessions VALUES (?, ?)", (key, draft))
            native.execute("INSERT OR IGNORE INTO native_web_history VALUES (?, ?, ?, ?, ?, ?, ?, ?)", (
                mapping["origin"], row["kind"], row["id"], row.get("album"), row.get("stage"),
                time(), result["source_sha256"], payload_json,
            ))
        safe_snapshot(source)
        if file_digest(source) != result["source_sha256"]:
            raise ValueError("The web snapshot changed during import. No records were imported.")
    return {**result, "imported": len(accepted)}


def history(database, kind=None):
    from sonustemper.native_archive_library import decorate

    if not database.exists():
        return {"records": []}
    with readonly_db(existing_db(database)) as native:
        if not exists_table(native, "native_web_history"):
            return {"records": []}
        rows = native.execute(
            "SELECT * FROM native_web_history WHERE (kind = ? OR ? IS NULL) ORDER BY imported_at DESC, kind, legacy_id",
            (kind, kind),
        )
        records = [{
            "origin": row["origin"], "kind": row["kind"], "id": row["legacy_id"], "album": row["album"],
            "stage": row["stage"], "imported_at": row["imported_at"], "source_sha256": row["source_sha256"],
            "payload": decode_object(row["payload"], "History"),
        } for row in rows]
        return decorate(native, records)
