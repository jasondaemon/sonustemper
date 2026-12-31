"""Native legacy mastering queue with atomic exports and SQLite receipts."""

from contextlib import closing
import json
import math
import os
from pathlib import Path
import sqlite3
import tempfile
from time import time
import unicodedata
from uuid import uuid4

from sonustemper.native_legacy_tools import FORMATS, audio_file, conversion_settings, convert_file
from sonustemper.native_render_settings import bands, enabled, number
from sonustemper.native_review_exports import rename_new
from sonustemper.tools import bundle_root


SOURCE_FORMATS = FORMATS | {".aif", ".aiff", ".wave", ".caf"}
OUTPUT_ORDER = ("wav", "mp3", "m4a", "aac", "ogg", "flac")


def database_path(path):
    if not path.is_absolute() or path.is_symlink():
        raise ValueError("Choose the private native Studio database")
    return path.resolve()


def write_receipt(database, record):
    database.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with closing(sqlite3.connect(database, timeout=15)) as connection, connection:
        connection.execute("""CREATE TABLE IF NOT EXISTS native_master_batches (
            id TEXT PRIMARY KEY, created_at REAL NOT NULL, receipt TEXT NOT NULL
        )""")
        connection.execute(
            "INSERT OR REPLACE INTO native_master_batches (id, created_at, receipt) VALUES (?, ?, ?)",
            (record["id"], record["created_at"], json.dumps(record, allow_nan=False)),
        )


def master_history(database):
    from sonustemper.album_workflow import digest

    database = database_path(database)
    if not database.is_file():
        return {"jobs": []}
    with closing(sqlite3.connect(f"{database.as_uri()}?mode=ro", uri=True, timeout=15)) as connection:
        if not connection.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='native_master_batches'"
        ).fetchone():
            return {"jobs": []}
        jobs = [json.loads(row[0]) for row in connection.execute(
            "SELECT receipt FROM native_master_batches ORDER BY created_at DESC LIMIT 100"
        )]
    for job in jobs:
        if job["status"] == "publishing":
            try:
                files = [rendition for row in job["tracks"] for rendition in row["renditions"]]
                if files and all(digest(Path(file["path"])) == file["sha256"] for file in files):
                    job["status"] = "complete"
            except OSError:
                pass
    return {"jobs": jobs}


def read_tone(preset, database):
    if preset == "none":
        return {}, False
    if not isinstance(preset, str) or "/" not in preset:
        raise ValueError("Choose a known voicing")
    group, slug = preset.split("/", 1)
    if not slug or any(mark in slug for mark in ("/", "\\", "\x00")) or slug in {".", ".."}:
        raise ValueError("Choose a known voicing")
    if group == "user":
        from sonustemper.native_legacy_presets import manage_presets

        selected = manage_presets(database, json.dumps({"action": "read", "kind": "voicing", "name": slug}))
        if selected["origin"] != "user":
            raise ValueError("Move the voicing into User Presets before mastering")
        document = json.loads(selected["document"])
    elif group in {"album-v1", "builtin"}:
        folder = "album-voicings" if group == "album-v1" else "voicings"
        path = bundle_root() / "assets" / "presets" / folder / f"{slug}.json"
        if not path.is_file():
            raise ValueError("The selected voicing is unavailable")
        document = json.loads(path.read_text(encoding="utf-8"))
    else:
        raise ValueError("Choose a known voicing")
    chain = document.get("chain", document)
    if not isinstance(chain, dict):
        raise ValueError("Choose a valid voicing chain")
    return chain, group == "album-v1"


def tone_filter(settings, database):
    from sonustemper import master_pack

    chain, curated = read_tone(settings["preset"], database)
    raw_bands = chain.get("eq", [])
    if not isinstance(raw_bands, list) or any(
        not isinstance(band, dict) or not isinstance(band.get("type", "peaking"), str)
        for band in raw_bands
    ):
        raise ValueError("Choose a voicing with valid EQ bands")
    aliases = {"peak": "peaking", "bell": "peaking", "bandreject": "notch"}
    equalizer = [{
        "type": aliases.get(band.get("type", "peaking"), band.get("type", "peaking")),
        "freq_hz": band.get("freq_hz", band.get("freq")),
        "gain_db": band.get("gain_db", band.get("gain", 0)),
        "q": band.get("q", 0.7),
        "enabled": band.get("enabled", True),
    } for band in raw_bands]
    equalizer = [band for band in bands(equalizer) if band["enabled"]]
    strength = settings["strength"]
    stereo = chain.get("stereo", {})
    default_width = stereo.get("width") if isinstance(stereo, dict) else None
    width = settings["width"] if settings["width"] is not None else default_width
    if width is not None:
        width = number(width, 0.5, 1.5, "Stereo width")
        width = (1 + (width - 1) * strength / 100) if curated else width
        width = min(1.5, max(0.5, width))
        if settings["guardrails"]:
            width = min(1.1, width)
    if curated and strength == 0:
        equalizer = []
    return master_pack._voicing_filters_from_json(
        {"chain": {"eq": equalizer, "dynamics": chain.get("dynamics", {})}},
        strength, width, True, settings["guardrails"], max_strength_pct=200 if curated else 100,
    )


def batch_plan(payload):
    request = json.loads(payload)
    defaults = {"preset": "none", "strength": 100, "lufs": -14.0, "peak": -1.0,
                "width": None, "guardrails": True}
    if not isinstance(request, dict) or request.keys() - {"sources", "formats", *defaults}:
        raise ValueError("Choose audio files, mastering settings and delivery formats")
    paths, formats = request.get("sources"), request.get("formats")
    if not isinstance(paths, list) or not 1 <= len(paths) <= 100 or not all(isinstance(path, str) for path in paths):
        raise ValueError("Choose between 1 and 100 audio files")
    if not isinstance(formats, dict) or not formats or any(f".{name}" not in FORMATS for name in formats):
        raise ValueError("Choose at least one supported output format")
    settings = {key: request.get(key, default) for key, default in defaults.items()}
    number(settings["lufs"], -30, -6, "Target loudness")
    number(settings["peak"], -3, 0, "True peak ceiling")
    enabled(settings["guardrails"], "Stereo guardrails")
    if type(settings["strength"]) is not int or not 0 <= settings["strength"] <= 200:
        raise ValueError("Choose an integer strength from 0 to 200")
    if settings["width"] is not None:
        number(settings["width"], 0.5, 1.5, "Stereo width")
    sources = []
    for value in paths:
        path = Path(value)
        if not path.is_absolute() or path.suffix.lower() not in SOURCE_FORMATS:
            raise ValueError("Choose a WAV, AIFF, CAF, MP3, AAC, OGG or FLAC file")
        sources.append(audio_file(path))
    stems = {unicodedata.normalize("NFC", source.stem).casefold() for source in sources}
    if len(stems) != len(sources):
        raise ValueError("Choose source files that produce distinct output names")
    options = {suffix: conversion_settings(json.dumps(formats[suffix]), f".{suffix}")
               for suffix in OUTPUT_ORDER if suffix in formats}
    return sources, settings, options


def measured_audio(path):
    from sonustemper.master_pack import measure_loudness

    values = measure_loudness(path)
    return {
        name: value if isinstance(value := values.get(key), (int, float)) and math.isfinite(value) else None
        for key, name in (("I", "lufs"), ("TP", "true_peak"), ("LRA", "lra"))
    }


def master_batch(output, database, payload):
    from sonustemper.album_workflow import digest
    from sonustemper.master_pack import render_with_static_loudness

    sources, settings, formats = batch_plan(payload)
    database = database_path(database)
    if not output.is_absolute() or output.name in {"", ".", ".."}:
        raise ValueError("Choose an absolute path for a new delivery folder")
    destination = output.parent.resolve(strict=True) / output.name
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"Will not replace {destination.name}")
    if database in sources or database.is_relative_to(destination):
        raise ValueError("Choose a private database outside the source files and delivery folder")
    filters = tone_filter(settings, database)
    sample_rate = formats.get("wav", {}).get("sample_rate") or 48_000
    bit_depth = formats.get("wav", {}).get("bit_depth") or 24
    job = {"id": uuid4().hex, "created_at": time(), "destination": str(destination),
           "status": "publishing", "settings": settings, "formats": formats, "tracks": []}
    with tempfile.TemporaryDirectory(prefix=".sonustemper-master-", dir=destination.parent) as scratch:
        workspace = Path(scratch)
        prepared = workspace / "delivery"
        prepared.mkdir(mode=0o700)
        for index, source in enumerate(sources):
            original_hash = digest(source)
            original = measured_audio(source)
            master = workspace / f"{index}.wav"
            applied = render_with_static_loudness(
                source, filters, master, sample_rate, bit_depth, settings["lufs"], settings["peak"], True,
                log_label=f"Native batch track {index + 1}",
            )
            if applied["action"] != "loudnorm":
                raise ValueError(f"Could not master {source.name}: loudness measurement failed")
            if digest(source) != original_hash:
                raise ValueError(f"Source changed during mastering: {source.name}")
            mastered = measured_audio(master)
            renditions = []
            for suffix, params in formats.items():
                staged = prepared / f"{source.stem} — Mastered.{suffix}"
                if suffix == "wav":
                    os.link(master, staged)
                    checksum, measurements = digest(staged), mastered
                else:
                    checksum = convert_file(master, staged, json.dumps(params))["sha256"]
                    measurements = measured_audio(staged)
                renditions.append({"format": suffix, "path": str(destination / staged.name),
                                   "sha256": checksum, "metrics": measurements})
            job["tracks"].append({"source": str(source), "source_sha256": original_hash,
                                  "original": original, "mastered": mastered, "renditions": renditions})
            master.unlink()
        write_receipt(database, job)
        try:
            rename_new(prepared, destination)
        except OSError:
            job["status"] = "failed"
            write_receipt(database, job)
            raise
    job["status"] = "complete"
    write_receipt(database, job)
    return job
