"""Local process interface for native WAV and album review."""

import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
from time import time

from sonustemper.album_layout import child, flat_raw, layout_plan, stage_dir, visible_files
from sonustemper.native_render_settings import catalog, parse_settings, render_settings, text
from sonustemper.tools import bundle_root, is_frozen


REVIEW_ID = "native-wav"
DATABASE = "review.sqlite3"
MANIFEST = "review.json"
SOURCE = "Source.wav"


def configure_macos_tools():
    if sys.platform != "darwin" or not is_frozen():
        return

    info_path = Path(sys.executable).resolve().parents[2] / "Info.plist"
    info = {}
    if info_path.is_file():
        with info_path.open("rb") as handle:
            info = plistlib.load(handle)
    for name, key in (("ffmpeg", "SonusTemperFFmpegPath"), ("ffprobe", "SonusTemperFFprobePath")):
        variable = f"SONUSTEMPER_{name.upper()}"
        if os.environ.get(variable):
            continue
        bundled = bundle_root() / "vendor" / "ffmpeg" / "arm64" / name
        configured = info.get(key)
        candidate = bundled if bundled.is_file() else Path(configured) if configured else None
        if candidate and candidate.is_absolute() and candidate.is_file() and os.access(candidate, os.X_OK):
            os.environ[variable] = str(candidate)


def track_summary(job, state, row):
    album = child(job, "album")
    work = child(album, state["work"])
    relative = f"normalized/{row['wav']}"
    result = {
        "original_wav": str(child(stage_dir(album, state["settings"]["source"]), row["track"])),
        "reviewed_wav": str(child(stage_dir(work, "normalized"), row["wav"])),
        "original_lufs": row.get("source_lufs"),
        "reviewed_lufs": row["lufs"],
        "true_peak": row["true_peak"],
        "sha256": row["output_sha256"][relative],
    }
    if state.get("source_peak_in_summary"):
        result["original_true_peak"] = row.get("source_true_peak")
    return result


def review_summary(job, state):
    if state.get("kind", "single") == "single":
        row, = state["results"]
        return track_summary(job, state, row)
    work = child(child(job, "album"), state["work"])
    tracks = []
    for row in state["results"]:
        relative = f"mp3s/{row['mp3']}"
        tracks.append({
            "name": row["track"],
            **track_summary(job, state, row),
            "reviewed_mp3": str(child(stage_dir(work, "mp3s"), row["mp3"])),
            "mp3_sha256": row["output_sha256"][relative],
            "mp3_true_peak": row["mp3_true_peak"],
            "mp3_peak_warning": row["mp3_peak_warning"],
        })
        if "created_at" in state:
            tracks[-1]["reviewed_lra"] = row["lra"]
            tracks[-1]["gain_db"] = row["gain_db"]
        sidecar = f"mp3s/{Path(row['mp3']).with_suffix('.lrc').name}"
        if sidecar in row["output_sha256"]:
            tracks[-1]["lyrics_sidecar"] = str(child(stage_dir(work, "mp3s"), Path(sidecar).name))
            tracks[-1]["lyrics_sha256"] = row["output_sha256"][sidecar]
    loudness = state["loudness"]
    keys = ("target_lufs", "achieved_lufs", "ceiling", "balance")
    if "created_at" in state:
        keys += ("limits",)
    return {
        "tracks": tracks,
        "loudness": {key: loudness[key] for key in keys},
    }


def verify_wave_header(path):
    with path.open("rb") as handle:
        header = handle.read(12)
    if header[:4] not in (b"RIFF", b"RIFX", b"RF64", b"BW64") or header[8:12] != b"WAVE":
        raise ValueError("Choose a readable WAV audio file")


def render(source, job, request=None):
    if source.suffix.lower() != ".wav":
        raise ValueError("Choose a WAV audio file")
    source = source.resolve(strict=True)
    if not source.is_file():
        raise ValueError("Choose a readable WAV audio file")
    verify_wave_header(source)
    request = request or parse_settings(None)
    if request["cover"]:
        raise ValueError("Choose album artwork from a library album")
    return create_review([(source, SOURCE)], job, "raw", request)


def render_album(album, stage, job, request):
    from sonustemper import album_workflow as workflow

    if album.is_symlink() or not album.is_dir():
        raise ValueError("Choose a readable album folder")
    album = album.resolve(strict=True)
    if job.resolve().is_relative_to(album):
        raise ValueError("The review directory must be outside the source album")
    tracks = workflow.wavs(album, stage)
    if not tracks:
        raise ValueError(f"No {stage} WAV files are available in this album")
    if len({track.stem.casefold() for track in tracks}) != len(tracks):
        raise ValueError("Choose an album with distinct track names")
    workflow.require_full_album(album, stage, tracks)
    return create_review([(track, track.name) for track in tracks], job, stage, request, album)


def open_source(source):
    handle = os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb")
    if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
        handle.close()
        raise ValueError(f"Source is no longer a regular WAV: {source.name}")
    return handle


@contextmanager
def claim_job(job):
    job.mkdir(mode=0o700, exist_ok=True)
    job = job.resolve(strict=True)
    if any(job.iterdir()):
        raise ValueError("Choose a fresh, empty render job directory")
    with (job / ".claimed").open("x") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield job


def album_year(album):
    prefix = re.match(r"([1-9][0-9]{3}) - ", album.name)
    return int(prefix[1]) if prefix else None


def snapshot_metadata(workflow, album, source_album, sources, request, settings):
    if settings["cover"]:
        cover = workflow.delivery_cover(source_album, settings["cover"])
        destination = child(album, cover.name)
        with open_source(cover) as original, destination.open("xb") as output:
            shutil.copyfileobj(original, output)
    for source, name in sources:
        current = workflow.read_track_text(source_album, source.stem) if source_album is not None else {}
        current.update(request["track_text"].get(source.name, request["track_text"].get(name, {})))
        if not current.get("lyrics", "").strip() and current.get("prompt", "").strip():
            current["lyrics"] = workflow.lyrics_draft(current["prompt"])
        for field, content in current.items():
            if content:
                workflow.write_track_text(album, Path(name).stem, field, content)


def create_review(sources, job, stage, request, source_album=None):
    with claim_job(job) as claimed:
        return review_in_job(sources, claimed, stage, request, source_album)


def review_in_job(sources, job, stage, request, source_album):
    from sonustemper import album_workflow as workflow

    kind = "single" if source_album is None else "album"
    mapped = request
    if kind == "single":
        source, name = sources[0]
        mapped = {**request}
        for key in ("track_overrides", "track_text", "tags"):
            values = request[key]
            if not values.keys() <= {source.name, name} or len(values) > 1:
                raise ValueError(f"{key} contains an unknown or duplicate track")
            mapped[key] = {name: next(iter(values.values()))} if values else {}
    settings = render_settings(mapped, stage, [name for _, name in sources])
    if source_album is not None:
        settings["artist"] = settings["artist"] or source_album.parent.name
        settings["album"] = settings["album"] or source_album.name
        settings["year"] = settings["year"] or album_year(source_album)
    database = job / DATABASE
    album = child(job, "album")
    stage_folder = stage_dir(album, stage)

    def report(**changes):
        return workflow.record(database, REVIEW_ID, **changes)

    report(status="running", kind=kind, settings=settings, requested_settings=request, created_at=time(),
           source_peak_in_summary=True,
           source_album=str(source_album) if source_album is not None else None)
    try:
        source_tracks = [source for source, _ in sources]
        input_assets = source_assets(workflow, source_album, source_tracks, settings["cover"]) if source_album else None
        stage_folder.mkdir(parents=True)
        snapshots = []
        provenance = []
        for source, name in sources:
            snapshot = child(stage_folder, name)
            with open_source(source) as original, snapshot.open("xb") as output:
                shutil.copyfileobj(original, output)
            verify_wave_header(snapshot)
            source_sha256 = workflow.digest(snapshot)
            with open_source(source) as original:
                if hashlib.file_digest(original, "sha256").hexdigest() != source_sha256:
                    raise ValueError(f"Source changed during import: {source.name}")
            provenance.append({"name": source.name, "sha256": source_sha256})
            snapshots.append(snapshot)
        if source_album is not None:
            workflow.require_full_album(source_album, stage, source_tracks)
        else:
            report(source_name=provenance[0]["name"], source_sha256=provenance[0]["sha256"])
        report(sources=provenance, input_paths=[str(path) for path in source_tracks], input_assets=input_assets)
        snapshot_metadata(workflow, album, source_album, sources, mapped, settings)
        if source_album and source_assets(workflow, source_album, source_tracks, settings["cover"]) != input_assets:
            raise ValueError("Cover art or lyrics changed during import. Render the album again.")
        workflow.render_album(album, snapshots, settings, report, review=True)
        state = report()
        if state.get("status") != "ready":
            raise RuntimeError("The WAV render did not produce a review")
        from sonustemper.native_review_expiry import proof

        state = report(review_work_proof=proof(job, state))
        summary = review_summary(job, state)
        with tempfile.TemporaryDirectory(prefix=".review-", dir=job) as folder:
            pending = Path(folder) / MANIFEST
            pending.write_text(json.dumps(summary, allow_nan=False), encoding="utf-8")
            pending.replace(job / MANIFEST)
        return summary
    except (OSError, RuntimeError, ValueError, sqlite3.Error, subprocess.SubprocessError) as error:
        report(status="failed", error=str(error))
        raise


def read_review(manifest, kind):
    from sonustemper import album_workflow as workflow

    if manifest.name != MANIFEST or manifest.is_symlink():
        raise ValueError("Choose a valid review manifest")
    manifest = manifest.resolve(strict=True)
    database = manifest.parent / DATABASE
    if not database.is_file() or database.is_symlink():
        raise ValueError("The review database is unavailable")
    state = workflow.record(database, REVIEW_ID)
    if state.get("status") != "ready" or state.get("pruned_at") is not None or state["expires"] <= time():
        raise ValueError("This review is no longer available. Render the WAV again.")
    if state.get("kind", "single") != kind:
        raise ValueError(f"Choose a {kind} review")

    summary = review_summary(manifest.parent, state)
    if json.loads(manifest.read_text(encoding="utf-8")) != summary:
        raise ValueError("The review manifest changed. Render the WAV again.")
    verify_input_review(workflow, state)
    return manifest.parent, summary, state


def source_assets(workflow, album, tracks, cover):
    return workflow.review_assets(album, tracks, workflow.delivery_cover(album, cover))


def verify_input_review(workflow, state):
    recorded = state.get("sources", [])
    tracks = [Path(path) for path in state.get("input_paths", [])]
    if state.get("source_album"):
        album = album_path(Path(state["source_album"]))
        settings = state["settings"]
        workflow.require_full_album(album, settings["source"], tracks)
        expected_assets = state.get("published_input_assets", state["input_assets"])
        if source_assets(workflow, album, tracks, settings["cover"]) != expected_assets:
            raise ValueError("Cover art or lyrics changed. Render the album again.")
    for track, item in zip(tracks, recorded):
        with open_source(track) as original:
            if hashlib.file_digest(original, "sha256").hexdigest() != item["sha256"]:
                raise ValueError(f"Source changed: {item['name']}. Render it again.")


def export(manifest, destination):
    from sonustemper.native_review_exports import publish_review

    job, summary, _ = read_review(manifest, "single")
    if destination.suffix.lower() != ".wav":
        raise ValueError("Choose a destination ending in .wav")
    destination = destination.parent.resolve(strict=True) / destination.name
    publish_review(job, destination, [(Path(summary["reviewed_wav"]), summary["sha256"])],
                   album=False, report=job_reporter(job))
    return {"exported_wav": str(destination), "sha256": summary["sha256"]}


def export_album(manifest, destination):
    from sonustemper.native_review_exports import publish_review

    job, summary, state = read_review(manifest, "album")
    destination = destination.parent.resolve(strict=True) / destination.name
    if state.get("source_album") and destination.is_relative_to(state["source_album"]):
        raise ValueError("Choose an export destination outside the source album")
    prepared = []
    for track in summary["tracks"]:
        prepared.extend(((Path(track["reviewed_wav"]), track["sha256"]),
                         (Path(track["reviewed_mp3"]), track["mp3_sha256"])))
        if "lyrics_sidecar" in track:
            prepared.append((Path(track["lyrics_sidecar"]), track["lyrics_sha256"]))
    receipt = publish_review(job, destination, prepared, album=True, report=job_reporter(job))
    return {"exported_directory": str(destination), "files": list(receipt["files"])}


def library(root, artist=None, album=None):
    if album is not None and artist is None:
        raise ValueError("Choose an artist before choosing an album")
    if not root or not Path(root).is_dir():
        raise ValueError("The selected library folder is unavailable")
    root = Path(root).resolve(strict=True)

    def folders(path):
        return sorted(
            (entry.name for entry in path.iterdir()
             if not entry.name.startswith((".", "#", "@")) and "\\" not in entry.name
             and not entry.is_symlink() and entry.is_dir()),
            key=lambda name: (name.casefold(), name),
        )

    def open_folder(parent, name, label):
        path = child(parent, name)
        if name.startswith((".", "#", "@")) or not path.is_dir():
            raise ValueError(f"The selected {label} folder is unavailable")
        return path

    def count_children(directory, names, count):
        counts = {}
        for name in names:
            try:
                counts[name] = count(child(directory, name))
            except (OSError, ValueError):
                # An individual unavailable folder should not hide the rest of the library.
                continue
        return counts

    def album_files(directory):
        raw = stage_dir(directory, "raw")
        mastered = stage_dir(directory, "mastered")
        return {
            "raw": visible_files(raw, ".wav") if raw.exists() else flat_raw(directory),
            "mastered": visible_files(mastered, ".wav"),
        }

    def album_index(directory):
        return count_children(directory, folders(directory), album_files)

    if artist is None:
        artists = folders(root)
        indexed = count_children(root, artists, album_index)
        return {"artists": artists, "album_counts": {name: len(albums) for name, albums in indexed.items()},
                "mastered_album_counts": {name: sum(bool(files["mastered"]) for files in albums.values())
                                          for name, albums in indexed.items()},
                "loose_wavs": [str(path) for path in visible_files(root, ".wav")]}
    artist_dir = open_folder(root, artist, "artist")
    if album is None:
        indexed = album_index(artist_dir)
        return {"albums": list(indexed),
                "song_counts": {name: len(files["raw"] or files["mastered"]) for name, files in indexed.items()},
                "mastered_albums": [name for name, files in indexed.items() if files["mastered"]]}

    album_dir = open_folder(artist_dir, album, "album")
    files = album_files(album_dir)
    return {
        "album_directory": str(album_dir),
        **{stage: [path.name for path in paths] for stage, paths in files.items()},
        "sources": {
            stage: [{"name": path.name, "path": str(path)} for path in paths]
            for stage, paths in files.items()
        },
    }


def album_path(album):
    if album.is_symlink() or not album.is_dir():
        raise ValueError("Choose a readable album folder")
    return album.resolve(strict=True)


def selected_album_track(album, stage, track):
    from sonustemper import album_workflow as workflow

    source = next((path for path in workflow.wavs(album, stage) if path.name == track), None)
    if source is None:
        raise ValueError("Choose a track in the selected album stage")
    return source


def native_publications(album):
    from sonustemper import album_workflow as workflow

    database = child(album, ".sonustemper-library.sqlite3")
    return workflow.published_tracks(database, str(album)) if database.is_file() else {}


def album_assets(album, stage):
    from sonustemper import album_workflow as workflow

    album = album_path(album)
    stages = workflow.album_stages(album)
    tracks = list(dict.fromkeys(stages["raw"] + stages["mastered"]))
    delivery = workflow.track_delivery(stages)
    final_wavs = {}
    for name, output in native_publications(album).items():
        paths = output.get("output_sha256", {})
        final = f"mastered/{name}"
        mp3 = f"mp3s/{output.get('mp3', '')}"
        if name in delivery and final in paths and mp3 in paths:
            if workflow.publication_path(album, final).is_file():
                final_wavs[name] = str(workflow.publication_path(album, final))
            delivery[name] = [label for path, label in ((final, "Final WAV"), (mp3, "MP3"))
                              if not workflow.publication_path(album, path).is_file()]
    legacy_finals = {}
    for path in workflow.wavs(album, "normalized"):
        name = f"{workflow.DELIVERY_SUFFIX.sub('', path.stem)}.wav"
        legacy_finals.setdefault(name, []).append(path)
    for name, matches in legacy_finals.items():
        if name in delivery and len(matches) == 1:
            final_wavs.setdefault(name, str(matches[0]))
    processed = {name: workflow.delivery_complete(missing) for name, missing in delivery.items()}
    return {
        "covers": [{**cover, "path": str(workflow.delivery_cover(album, cover["name"]))} for cover in workflow.cover_options(album)],
        "text_status": workflow.track_text_status(album, tracks),
        "stages": stages,
        "stage_folders": {name: stage_dir(album, name).name for name in stages},
        "delivery": delivery,
        "processed": processed,
        "final_wavs": final_wavs,
        "pending": sum(not processed[name] for name in stages[stage]),
        "layout_moves": layout_plan(album),
    }


def track_text(album, stage, track):
    from sonustemper import album_workflow as workflow

    album = album_path(album)
    source = selected_album_track(album, stage, track)
    fields = workflow.read_track_text(album, source.stem)
    return {**fields, "draft": workflow.lyrics_draft(fields["prompt"])}


def session(database, album, stage, draft):
    from sonustemper import album_workflow as workflow

    album = album_path(album)
    if database.is_symlink() or database.resolve().is_relative_to(album):
        raise ValueError("Choose a private application database outside the source album")
    database = database.resolve()
    data = None
    if draft is not None:
        if len(draft) > 512_000:
            raise ValueError("Album session is too large")
        data = json.loads(draft)
        if not isinstance(data, dict):
            raise ValueError("Album session must be a JSON object")
        database.parent.mkdir(parents=True, exist_ok=True)
    elif not database.is_file():
        return {"draft": None}
    return {"draft": workflow.album_session(database, json.dumps([str(album), stage]), data)}


def job_reporter(job):
    from sonustemper import album_workflow as workflow

    database = child(job, DATABASE)

    def report(**changes):
        return workflow.record(database, REVIEW_ID, **changes)

    return report


def job_status(job):
    from sonustemper.native_review_exports import publication_lock, recover_publication

    job = job.resolve(strict=True)
    database = child(job, DATABASE)
    lock_path = child(job, ".claimed")
    if not database.is_file() and lock_path.is_file():
        return {"status": "queued"}
    if not database.is_file():
        raise ValueError("Review job was not found")
    report = job_reporter(job)
    state = report()
    if not state:
        return {"status": "queued"}
    if state["status"] in ("queued", "running", "ready") and not (job / MANIFEST).is_file():
        with lock_path.open("r") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                state["status"] = "running"
            else:
                # Re-read after obtaining the lock. The writer might have finished since the first read.
                state = report()
                if state["status"] in ("queued", "running", "ready") and not (job / MANIFEST).is_file():
                    state = report(status="failed", stage="Interrupted",
                                   error="The review stopped before completion. Render again.")
    if state.get("publication"):
        try:
            with publication_lock(job, blocking=False):
                state = recover_publication(report, report())
        except BlockingIOError:
            state["status"] = "exporting"
    result = {key: state[key] for key in ("status", "stage", "progress", "error", "expires", "created_at", "pruned_at",
                                         "exports", "last_export_error") if key in state}
    if "requested_settings" in state:
        result["request"] = state["requested_settings"]
    if state["status"] == "ready":
        if state.get("pruned_at") is not None or state["expires"] <= time():
            result["status"] = "expired"
        else:
            result["review"] = review_summary(job, state)
    return result


def jobs(root, selection, stage):
    from sonustemper import album_workflow as workflow

    if root.is_symlink():
        raise ValueError("Choose a private review directory")
    if not root.is_dir():
        return {"jobs": []}
    selection = str(selection.resolve()) if selection is not None else None
    result = []
    for job in root.resolve().iterdir():
        if job.is_symlink() or not job.is_dir():
            continue
        database = child(job, DATABASE)
        if not database.is_file():
            continue
        state = workflow.record(database, REVIEW_ID)
        source = state.get("settings", {}).get("source")
        album = state.get("source_album")
        if (selection is not None and album != selection) or (stage is not None and source != stage):
            continue
        status = job_status(job)
        result.append({"job_dir": str(job), "kind": state.get("kind", "single"), "album": album,
                       "source": source, **{key: status[key] for key in (
                           "status", "stage", "error", "created_at", "expires", "pruned_at", "exports", "last_export_error"
                       ) if key in status}})
    return {"jobs": sorted(result, key=lambda item: item.get("created_at", 0), reverse=True)}


def run_engine(args):
    from sonustemper import album_workflow as workflow

    if args.command == "render":
        return render(args.source, args.job_dir, parse_settings(args.settings))
    if args.command == "render-album":
        return render_album(args.album, args.stage, args.job_dir, parse_settings(args.settings))
    if args.command == "export":
        return export(args.manifest, args.destination)
    if args.command == "export-album":
        return export_album(args.manifest, args.destination)
    if args.command == "send-to-music":
        from sonustemper.native_music_library import send_finalized_album

        _, _, state = read_review(args.manifest, "album")
        return send_finalized_album(album_path(Path(state["source_album"])), state, args.database)
    if args.command == "album-assets":
        return album_assets(args.album, args.stage)
    if args.command == "track-text":
        return track_text(args.album, args.stage, args.track)
    if args.command == "lyrics-draft":
        return {"draft": workflow.lyrics_draft(text(args.text, 30000, "Lyrics prompt"))}
    if args.command == "session":
        return session(args.database, args.album, args.stage, args.draft)
    if args.command == "job-status":
        return job_status(args.job_dir)
    if args.command == "jobs":
        return jobs(args.root, args.album, args.stage)
    if args.command == "track-loudness":
        album = album_path(args.album)
        track = selected_album_track(album, args.stage, args.track)
        paths = native_publications(album).get(track.name, {}).get("output_sha256", {})
        relative = f"mastered/{track.name}"
        final = workflow.publication_path(album, relative) if args.stage == "raw" and relative in paths else None
        return workflow.track_loudness(album, track, final)
    if args.command in ("compare-files", "convert-file", "convert-batch", "read-mp3-tags", "tag-files"):
        from sonustemper import native_legacy_tools

        if args.command == "compare-files":
            if args.images is not None:
                return native_legacy_tools.compare_files(args.first, args.second, args.images)
            return native_legacy_tools.compare_files(args.first, args.second)
        if args.command == "read-mp3-tags":
            return native_legacy_tools.read_mp3_tags(args.source)
        if args.command == "tag-files":
            return native_legacy_tools.export_tagged_files(args.output, args.settings)
        if args.command == "convert-batch":
            return native_legacy_tools.convert_batch(args.output, args.settings)
        return native_legacy_tools.convert_file(args.source, args.output, args.settings)
    if args.command in ("master-batch", "master-history"):
        from sonustemper import native_legacy_batch

        if args.command == "master-history":
            return native_legacy_batch.master_history(args.database)
        return native_legacy_batch.master_batch(args.output, args.database, args.settings)
    if args.command == "legacy-presets":
        from sonustemper.native_legacy_presets import manage_presets

        return manage_presets(args.database, args.settings)

    if args.command in ("copy-for-delivery", "preflight-album", "publish-album", "publish-review",
                        "organize-album", "organize-location", "save-track-text"):
        from sonustemper import native_library_delivery as delivery

        if args.command == "copy-for-delivery":
            return delivery.copy_for_delivery(args.album, args.destination)
        if args.command == "organize-album":
            return delivery.organize_album(args.album, args.apply)
        if args.command == "organize-location":
            return delivery.organize_location(args.root, args.apply)
        if args.command == "save-track-text":
            return delivery.save_track_text(args.album, args.stage, args.track, args.kind, text(args.text, 30000, "Track text"))
        if args.command == "publish-review":
            from sonustemper.native_review_exports import publication_lock

            job, _, _ = read_review(args.manifest, "album")
            with publication_lock(job):
                _, _, state = read_review(args.manifest, "album")
                receipt = delivery.publish_review(
                    args.album, job, state, replace=args.replace, in_library=args.in_library,
                    formats=tuple(dict.fromkeys(args.format)) if args.compact else None,
                )
                if args.in_library:
                    before = state.get("published_input_assets", state["input_assets"])
                    lyrics = dict(before["lyrics"])
                    for row in receipt["tracks"]:
                        checksum = row["output_sha256"].get(f"lyrics/{Path(row['track']).stem}.txt")
                        if checksum is not None:
                            lyrics[row["track"]] = checksum
                    if lyrics != before["lyrics"]:
                        job_reporter(job)(published_input_assets={**before, "lyrics": lyrics})
                return receipt
        album = album_path(args.album)
        tracks = [path.name for path in workflow.wavs(album, args.stage)]
        settings = render_settings(parse_settings(args.settings), args.stage, tracks)
        settings["year"] = settings["year"] or album_year(album)
        if args.command == "preflight-album":
            return delivery.preflight(album, args.stage, settings, args.metadata_only, args.replace)
        return delivery.publish_album(album, args.stage, settings, metadata_only=args.metadata_only,
                                      replace=args.replace, in_library=args.in_library)

    from sonustemper import native_album_tools

    if args.command == "analyze":
        return native_album_tools.analyze(args.source)
    if args.command == "noise-matches":
        return native_album_tools.noise_matches(args.source, args.start, args.end)
    if args.command == "spectrogram":
        return native_album_tools.spectrogram(args.source, args.output, args.mode, args.start, args.end,
                                              args.low, args.high, args.width, args.dynamic_range)
    return native_album_tools.audition(args.source, args.directory, args.mode, parse_settings(args.settings),
                                       args.id, args.start)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stdin-payload", action="store_true")
    commands = parser.add_subparsers(dest="command", required=True)
    render_command = commands.add_parser("render", help="Render one WAV to a private review directory")
    render_command.add_argument("source", type=Path)
    render_command.add_argument("job_dir", type=Path)
    render_command.add_argument("--settings")
    album_command = commands.add_parser("render-album", help="Render a complete album stage for review")
    album_command.add_argument("album", type=Path)
    album_command.add_argument("stage", choices=("raw", "mastered"))
    album_command.add_argument("job_dir", type=Path)
    album_command.add_argument("--settings")
    export_command = commands.add_parser("export", help="Export an approved WAV without replacing existing files")
    export_command.add_argument("manifest", type=Path)
    export_command.add_argument("destination", type=Path)
    album_export_command = commands.add_parser("export-album", help="Export reviewed WAV and MP3 files")
    album_export_command.add_argument("manifest", type=Path)
    album_export_command.add_argument("destination", type=Path)
    music_command = commands.add_parser("send-to-music", help="Send finalized local MP3s to Music on macOS")
    music_command.add_argument("manifest", type=Path)
    music_command.add_argument("database", type=Path)
    library_command = commands.add_parser("library", help="Browse a selected library folder without changing it")
    library_command.add_argument("root")
    library_command.add_argument("--artist")
    library_command.add_argument("--album")
    cover_command = commands.add_parser("add-album-cover")
    cover_command.add_argument("album", type=Path)
    cover_command.add_argument("image", type=Path)
    import_command = commands.add_parser("import-library-wavs")
    import_command.add_argument("root", type=Path)
    import_command.add_argument("artist")
    import_command.add_argument("album")
    import_command.add_argument("--song", action="append", nargs=2, required=True, metavar=("SOURCE", "NAME"))
    for name, with_track in (("album-assets", False), ("track-text", True), ("track-loudness", True), ("session", False)):
        command = commands.add_parser(name)
        if name == "session":
            command.add_argument("database", type=Path)
            command.add_argument("--draft")
        command.add_argument("album", type=Path)
        command.add_argument("stage", choices=("raw", "mastered"))
        if with_track:
            command.add_argument("track")
    commands.add_parser("lyrics-draft").add_argument("--text", required=True)
    commands.add_parser("job-status").add_argument("job_dir", type=Path)
    commands.add_parser("prune-reviews").add_argument("root", type=Path)
    preset_command = commands.add_parser("legacy-presets")
    preset_command.add_argument("database", type=Path)
    preset_command.add_argument("--settings", required=True)
    commands.add_parser("catalog")
    jobs_command = commands.add_parser("jobs")
    jobs_command.add_argument("root", type=Path)
    jobs_command.add_argument("--album", type=Path)
    jobs_command.add_argument("--stage", choices=("raw", "mastered"))
    commands.add_parser("analyze").add_argument("source", type=Path)
    noise_command = commands.add_parser("noise-matches")
    noise_command.add_argument("source", type=Path)
    noise_command.add_argument("start", type=float)
    noise_command.add_argument("end", type=float)
    spectrogram_command = commands.add_parser("spectrogram")
    spectrogram_command.add_argument("source", type=Path)
    spectrogram_command.add_argument("output", type=Path)
    spectrogram_command.add_argument("--mode", choices=("log", "lin"), default="log")
    spectrogram_command.add_argument("--start", type=float)
    spectrogram_command.add_argument("--end", type=float)
    spectrogram_command.add_argument("--low", type=int, default=0)
    spectrogram_command.add_argument("--high", type=int, default=24000)
    spectrogram_command.add_argument("--width", type=int, default=1200)
    spectrogram_command.add_argument("--dynamic-range", type=int, default=120)
    audition_command = commands.add_parser("audition")
    audition_command.add_argument("source", type=Path)
    audition_command.add_argument("directory", type=Path)
    audition_command.add_argument("mode", choices=("cleanup", "tone", "eq", "noise", "noise-solo", "noise-filtered",
                                                   "noise-passage", "repair", "repair-batch"))
    audition_command.add_argument("--settings")
    audition_command.add_argument("--id", action="append", default=[])
    audition_command.add_argument("--start", type=float, default=0)
    compare_command = commands.add_parser("compare-files")
    compare_command.add_argument("first", type=Path)
    compare_command.add_argument("second", type=Path)
    compare_command.add_argument("--images", type=Path)
    convert_command = commands.add_parser("convert-file")
    convert_command.add_argument("source", type=Path)
    convert_command.add_argument("output", type=Path)
    convert_command.add_argument("--settings")
    batch_convert = commands.add_parser("convert-batch")
    batch_convert.add_argument("output", type=Path)
    batch_convert.add_argument("--settings", required=True)
    batch_master = commands.add_parser("master-batch")
    batch_master.add_argument("output", type=Path)
    batch_master.add_argument("database", type=Path)
    batch_master.add_argument("--settings", required=True)
    commands.add_parser("master-history").add_argument("database", type=Path)
    commands.add_parser("read-mp3-tags").add_argument("source", type=Path)
    tag_command = commands.add_parser("tag-files")
    tag_command.add_argument("output", type=Path)
    tag_command.add_argument("--settings", required=True)
    copy_command = commands.add_parser("copy-for-delivery")
    copy_command.add_argument("album", type=Path)
    copy_command.add_argument("destination", type=Path)
    for name in ("preflight-album", "publish-album", "save-track-text"):
        command = commands.add_parser(name)
        command.add_argument("album", type=Path)
        command.add_argument("stage", choices=("raw", "mastered"))
        if name == "save-track-text":
            command.add_argument("track")
            command.add_argument("--kind", choices=("style", "negative", "prompt", "lyrics"), required=True)
            command.add_argument("--text", required=True)
        else:
            command.add_argument("--settings")
            command.add_argument("--replace", action="store_true")
            command.add_argument("--metadata-only", action="store_true")
            if name == "publish-album":
                command.add_argument("--in-library", action="store_true")
    publish_command = commands.add_parser("publish-review")
    publish_command.add_argument("manifest", type=Path)
    publish_command.add_argument("album", type=Path)
    publish_command.add_argument("--replace", action="store_true")
    publish_command.add_argument("--in-library", action="store_true")
    publish_command.add_argument("--compact", action="store_true")
    publish_command.add_argument("--format", action="append", choices=("flac", "aac", "opus"), default=[])
    for name, target in (("organize-album", "album"), ("organize-location", "root")):
        command = commands.add_parser(name)
        command.add_argument(target, type=Path)
        command.add_argument("--apply", action="store_true")
    tone_commands = ("tone-presets", "save-tone-preset", "delete-tone-preset", "import-tone-presets", "export-tone-preset")
    for name in tone_commands:
        command = commands.add_parser(name)
        command.add_argument("database", type=Path)
        if name in ("save-tone-preset", "delete-tone-preset", "export-tone-preset"):
            command.add_argument("name")
        if name == "save-tone-preset":
            command.add_argument("--settings", required=True)
            command.add_argument("--replace", action="store_true")
        if name == "import-tone-presets":
            command.add_argument("source", type=Path)
        if name == "export-tone-preset":
            command.add_argument("output", type=Path)
    migration_commands = ("migration-preview", "migration-import", "migration-history")
    for name in migration_commands:
        command = commands.add_parser(name)
        if name != "migration-history":
            command.add_argument("source", type=Path)
        command.add_argument("database", type=Path)
        if name == "migration-history":
            command.add_argument("--kind", choices=("draft", "job", "song", "version"))
        else:
            command.add_argument("--mapping", required=True)
        if name == "migration-import":
            command.add_argument("--approval", required=True)
    archive_commands = ("archive-rename", "archive-hide", "archive-prefer", "archive-select", "archive-export")
    for name in archive_commands:
        command = commands.add_parser(name)
        command.add_argument("database", type=Path)
        command.add_argument("origin")
        if name != "archive-prefer":
            command.add_argument("kind", choices=("song", "version") if name in ("archive-rename", "archive-hide")
                                 else ("draft", "job", "song", "version"))
        command.add_argument("legacy_id")
        if name == "archive-rename":
            command.add_argument("--title", required=True)
        elif name == "archive-hide":
            command.add_argument("--restore", action="store_true")
        elif name == "archive-prefer":
            command.add_argument("--version")
        elif name == "archive-select":
            command.add_argument("--media")
        else:
            command.add_argument("relative")
            command.add_argument("destination", type=Path)
    reconciliation_commands = (
        "archive-reconcile-preview", "archive-reconcile-apply", "archive-reconcile-remove", "archive-resolve",
    )
    for name in reconciliation_commands:
        command = commands.add_parser(name)
        command.add_argument("database", type=Path)
        command.add_argument("origin")
        command.add_argument("kind", choices=("job", "song", "version"))
        command.add_argument("legacy_id")
        command.add_argument("relative")
        if name in ("archive-reconcile-preview", "archive-reconcile-apply"):
            command.add_argument("candidate", type=Path)
        if name == "archive-reconcile-apply":
            command.add_argument("--approval", required=True)
            command.add_argument("--confirm-unverified", action="store_true")
    args = parser.parse_args()
    try:
        if args.stdin_payload:
            fields = [field for field in ("settings", "draft", "text", "mapping") if getattr(args, field, None) == "-"]
            if len(fields) != 1:
                raise ValueError("Use --stdin-payload with one settings, draft, text, or mapping value of '-'")
            payload = sys.stdin.read(512_001)
            if len(payload) > 512_000:
                raise ValueError("The supplied payload is too large")
            setattr(args, fields[0], payload)
        if args.command == "library":
            result = library(args.root, args.artist, args.album)
        elif args.command == "add-album-cover":
            from sonustemper.native_library_delivery import add_cover

            result = add_cover(args.album, args.image)
        elif args.command == "import-library-wavs":
            from sonustemper.native_library_delivery import import_library_wavs

            result = import_library_wavs(args.root, args.artist, args.album, args.song)
        elif args.command == "catalog":
            result = catalog()
        elif args.command == "prune-reviews":
            from sonustemper.native_review_expiry import prune_reviews

            result = prune_reviews(args.root, (REVIEW_ID, DATABASE, MANIFEST), review_summary)
        elif args.command in migration_commands:
            from sonustemper import native_migration as migration

            if args.command == "migration-history":
                result = migration.history(args.database, args.kind)
            elif args.command == "migration-preview":
                result = migration.preview(args.source, args.database, args.mapping)
            else:
                result = migration.apply(args.source, args.database, args.mapping, args.approval)
        elif args.command in archive_commands:
            from sonustemper import native_archive_library as archive

            if args.command == "archive-prefer":
                result = archive.prefer(args.database, args.origin, args.legacy_id, args.version)
            else:
                identity = (args.database, args.origin, args.kind, args.legacy_id)
                if args.command == "archive-rename":
                    result = archive.rename(*identity, args.title)
                elif args.command == "archive-hide":
                    result = archive.visibility(*identity, not args.restore)
                elif args.command == "archive-select":
                    result = archive.select(*identity, args.media)
                else:
                    result = archive.export_media(*identity, args.relative, args.destination)
        elif args.command in reconciliation_commands:
            from sonustemper import native_archive_library as archive

            identity = (args.database, args.origin, args.kind, args.legacy_id, args.relative)
            if args.command == "archive-reconcile-preview":
                result = archive.preview_reconcile(*identity, args.candidate)
            elif args.command == "archive-reconcile-apply":
                result = archive.apply_reconcile(*identity, args.candidate, args.approval, args.confirm_unverified)
            elif args.command == "archive-reconcile-remove":
                result = archive.remove_reconcile(*identity)
            else:
                result = archive.resolve_media(*identity)
        elif args.command in tone_commands:
            from sonustemper import native_preset_store as presets

            if args.command == "tone-presets":
                result = presets.list_tones(args.database)
            elif args.command == "save-tone-preset":
                result = presets.save_tones(args.database, [{"name": args.name, "tone": json.loads(args.settings)}],
                                            replace=args.replace)
            elif args.command == "delete-tone-preset":
                result = presets.delete_tone(args.database, args.name)
            elif args.command == "import-tone-presets":
                result = presets.import_tones(args.database, args.source)
            else:
                result = presets.export_tone(args.database, args.name, args.output)
        else:
            result = run_engine(args)
        print(json.dumps(result, allow_nan=False))
        return 0
    except (OSError, RuntimeError, ValueError, sqlite3.Error, subprocess.SubprocessError) as error:
        print(str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    # Imports for delivery and rendering both resolve tools and storage.
    configure_macos_tools()
    with tempfile.TemporaryDirectory(prefix="sonustemper-engine-") as local_data:
        os.environ["DATA_DIR"] = local_data
        sys.exit(main())
