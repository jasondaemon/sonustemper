"""Portable user tone snapshots backed by the native Studio SQLite database."""

from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import tempfile

from sonustemper.native_render_settings import object_fields, parse_settings, text


TONE_FIELDS = {"preset", "bands", "manual_bands", "strength", "width", "guardrails",
               "eq_bypass", "voicing_enabled"}


def tone_title(value):
    title = text(value, 60, "Tone name").strip()
    if not title:
        raise ValueError("Enter a tone preset name")
    return title


def tone_snapshot(value):
    settings = object_fields(value, TONE_FIELDS | {"stereo_width"}, "tone settings").copy()
    if "stereo_width" in settings:
        if "width" in settings:
            raise ValueError("Set one stereo width")
        settings["width"] = settings.pop("stereo_width")
    if settings.get("preset") == "":
        settings["preset"] = "none"
    normalized = parse_settings(json.dumps(settings, allow_nan=False))
    return {field: normalized[field] for field in sorted(TONE_FIELDS)}


def db_connection(database: Path):
    if database.is_symlink():
        raise ValueError("Choose the native Studio database")
    database.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    connection = sqlite3.connect(database, timeout=15)
    connection.execute("""
        CREATE TABLE IF NOT EXISTS native_tone_presets (
            name_key TEXT PRIMARY KEY, name TEXT NOT NULL, snapshot TEXT NOT NULL
        )
    """)
    return connection


def list_tones(database: Path) -> dict:
    if not database.exists():
        return {"presets": []}
    with closing(db_connection(database)) as connection:
        rows = connection.execute("SELECT name, snapshot FROM native_tone_presets ORDER BY name_key")
        return {"presets": [{"name": name, "tone": json.loads(snapshot)} for name, snapshot in rows]}


def save_tones(database: Path, entries, *, replace: bool = False) -> dict:
    seen = set()
    valid = []
    for entry in entries:
        item = object_fields(entry, {"name", "tone"}, "tone preset")
        title = tone_title(item.get("name"))
        key = title.casefold()
        if key in seen:
            raise ValueError(f"Duplicate tone preset: {title}")
        seen.add(key)
        valid.append((key, title, json.dumps(tone_snapshot(item.get("tone")), allow_nan=False)))
    if not valid or len(valid) > 50:
        raise ValueError("Import between 1 and 50 tone presets")

    with closing(db_connection(database)) as connection:
        connection.execute("BEGIN IMMEDIATE")
        existing = {row[0] for row in connection.execute("SELECT name_key FROM native_tone_presets")}
        if not replace and (duplicates := existing & seen):
            raise ValueError(f"A tone preset already exists: {sorted(duplicates)[0]}")
        if len(existing | seen) > 50:
            raise ValueError("Keep up to 50 saved tone presets")
        connection.executemany("""
            INSERT INTO native_tone_presets(name_key, name, snapshot) VALUES (?, ?, ?)
            ON CONFLICT(name_key) DO UPDATE SET name = excluded.name, snapshot = excluded.snapshot
        """, valid)
        connection.commit()
    return list_tones(database)


def delete_tone(database: Path, name: str) -> dict:
    title = tone_title(name)
    if database.exists():
        with closing(db_connection(database)) as connection:
            connection.execute("DELETE FROM native_tone_presets WHERE name_key = ?", (title.casefold(),))
            connection.commit()
    return list_tones(database)


def import_tones(database: Path, source: Path) -> dict:
    if not source.is_file() or source.stat().st_size > 512000:
        raise ValueError("Choose a tone preset JSON file under 512 KB")
    value = json.loads(source.read_text(encoding="utf-8"))
    return save_tones(database, value if isinstance(value, list) else [value])


def export_tone(database: Path, name: str, output: Path) -> dict:
    title = tone_title(name)
    preset = next((item for item in list_tones(database)["presets"] if item["name"].casefold() == title.casefold()), None)
    if preset is None:
        raise ValueError("Choose a saved tone preset")
    destination = output.parent.resolve(strict=True) / output.name
    if destination.suffix.lower() != ".json":
        raise ValueError("Choose a .json export path")
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", prefix=".sonustemper-tone-",
                                     dir=destination.parent) as staged:
        json.dump(preset, staged, indent=2, allow_nan=False)
        staged.write("\n")
        staged.flush()
        os.link(staged.name, destination)
    return {"exported_path": str(destination)}
