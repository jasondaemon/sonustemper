"""Native staging and portable legacy preset document management."""

from contextlib import closing
import json
import os
from pathlib import Path
import re
import sqlite3
import tempfile

from sonustemper.album_render_filters import BUILTIN_NOISE_FILTERS
from sonustemper.reference_presets import build_profile_from_reference, build_voicing_from_reference
from sonustemper.tools import bundle_root


KINDS = {"profile": "profiles", "voicing": "voicings", "noise": "noise_filters"}


def preset_id(value):
    if not isinstance(value, str):
        raise ValueError("Enter a preset name")
    name = re.sub(r"[^a-z0-9._-]+", "-", value.casefold().strip()).strip("-._")
    if not name or len(name) > 64:
        raise ValueError("Enter a preset name of up to 64 characters")
    return name


def read_document(path):
    if not path.is_file() or path.stat().st_size > 512000:
        raise ValueError("Choose a preset JSON file under 512 KB")
    return json.loads(path.read_text(encoding="utf-8"))


def title_for(name, document):
    meta = document.get("meta")
    return (meta.get("title") if isinstance(meta, dict) else None) or document.get("title") or name


def builtins(kind):
    root = bundle_root() / "assets" / "presets" / KINDS[kind]
    found = {path.stem: read_document(path) for path in sorted(root.glob("*.json"))}
    if kind == "noise":
        for recipe in BUILTIN_NOISE_FILTERS:
            found.setdefault(preset_id(recipe["title"]), recipe)
    return found


def connection(database):
    if database.is_symlink():
        raise ValueError("Choose the native Studio database")
    database.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    database = sqlite3.connect(database, timeout=15)
    database.execute("""CREATE TABLE IF NOT EXISTS native_legacy_presets (
        kind TEXT NOT NULL, name TEXT NOT NULL, origin TEXT NOT NULL, document TEXT NOT NULL,
        PRIMARY KEY (kind, name)
    )""")
    return database


def normalized_document(kind, document):
    if not isinstance(document, dict) or not document:
        raise ValueError("A preset document must be a JSON object")
    if kind == "profile" and not document.keys() & {"lufs", "target_lufs", "loudness", "limiter", "tpp"}:
        raise ValueError("Choose a loudness profile document")
    if kind == "voicing" and not document.keys() & {"chain", "eq", "stereo", "width"}:
        raise ValueError("Choose a voicing document")
    if kind == "noise" and not document.keys() & {"noise", "f_low", "band_depth_db"}:
        raise ValueError("Choose a noise preset document")
    result = json.dumps(document, ensure_ascii=False, indent=2, allow_nan=False)
    if len(result.encode()) > 512000:
        raise ValueError("Preset documents are limited to 512 KB")
    return result


def overview(name, origin, document):
    return {"name": name, "origin": origin, "title": str(title_for(name, document))}


def requested_path(request):
    raw = request.get("path")
    if not isinstance(raw, str) or not Path(raw).is_absolute():
        raise ValueError("Choose an absolute file path")
    return Path(raw)


def manage_presets(database: Path, payload: str) -> dict:
    request = json.loads(payload)
    if not isinstance(request, dict):
        raise ValueError("Choose a valid preset action")
    action = request.get("action")
    kind = request.get("kind")
    if not isinstance(kind, str) or kind not in KINDS:
        raise ValueError("Choose profiles, voicings or noise presets")
    defaults = builtins(kind)
    with closing(connection(database)) as db:
        rows = db.execute("SELECT name, origin, document FROM native_legacy_presets WHERE kind = ?", (kind,))
        local = {name: (origin, json.loads(document)) for name, origin, document in rows}
        if action == "list":
            return {"items": [overview(name, "builtin", doc) for name, doc in defaults.items()] +
                    [overview(name, origin, doc) for name, (origin, doc) in sorted(local.items())]}

        name = preset_id(request.get("name"))
        selected = local.get(name) or (("builtin", defaults[name]) if name in defaults else None)
        if action in ("read", "export", "duplicate", "move", "delete", "save") and selected is None:
            raise ValueError("Choose an existing preset")
        if action == "read":
            origin, document = selected
            return {"document": normalized_document(kind, document), "origin": origin}
        if action == "export":
            path = requested_path(request)
            output = path.parent.resolve(strict=True) / path.name
            if output.suffix.lower() != ".json":
                raise ValueError("Choose a .json export path")
            with tempfile.NamedTemporaryFile("w", encoding="utf-8", prefix=".sonustemper-preset-",
                                             dir=output.parent) as staged:
                staged.write(normalized_document(kind, selected[1]) + "\n")
                staged.flush()
                os.link(staged.name, output)
            return {"message": "Preset exported"}

        if action in ("import", "generate", "duplicate"):
            if action == "duplicate":
                document = selected[1]
                name = preset_id(request.get("new_name"))
            elif action == "import":
                document = read_document(requested_path(request))
            else:
                if kind == "noise":
                    raise ValueError("Generate a profile or voicing from reference audio")
                from sonustemper.master_pack import measure_astats_overall, measure_loudness
                source = requested_path(request).resolve(strict=True)
                if source.suffix.lower() not in {".wav", ".mp3", ".flac", ".aiff", ".aif"} or not source.is_file():
                    raise ValueError("Choose a supported reference audio file")
                if source.stat().st_size > 100 * 1024 * 1024:
                    raise ValueError("Keep reference audio under 100 MB")
                builder = build_profile_from_reference if kind == "profile" else build_voicing_from_reference
                measurements = measure_loudness(source)
                if measurements.get("error"):
                    raise ValueError("The reference audio could not be measured")
                if kind == "voicing":
                    measurements.update(measure_astats_overall(source))
                document = builder(measurements, name, source.name)
            db.execute("BEGIN IMMEDIATE")
            if name in defaults or db.execute(
                    "SELECT 1 FROM native_legacy_presets WHERE kind = ? AND name = ?", (kind, name)).fetchone():
                raise ValueError("Choose a new name for the staged preset")
            db.execute("INSERT INTO native_legacy_presets VALUES (?, ?, ?, ?)",
                       (kind, name, "staging", normalized_document(kind, document)))
        elif action in ("move", "delete", "save"):
            if selected[0] == "builtin":
                raise ValueError("Duplicate a built-in preset before editing or deleting it")
            db.execute("BEGIN IMMEDIATE")
            if action == "move":
                db.execute("UPDATE native_legacy_presets SET origin = 'user' WHERE kind = ? AND name = ?",
                           (kind, name))
            elif action == "delete":
                db.execute("DELETE FROM native_legacy_presets WHERE kind = ? AND name = ?", (kind, name))
            else:
                content = request.get("document")
                if not isinstance(content, str):
                    raise ValueError("Choose a JSON preset document")
                document = normalized_document(kind, json.loads(content))
                db.execute("UPDATE native_legacy_presets SET document = ? WHERE kind = ? AND name = ?",
                           (document, kind, name))
        else:
            raise ValueError("Choose a supported preset action")
        db.commit()
    return {"message": "Preset library updated", "name": name}
