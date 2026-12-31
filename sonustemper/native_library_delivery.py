"""Explicitly writable disposable copies for testing legacy layout and delivery."""

from contextlib import closing
import json
from pathlib import Path
import os
import shutil
import sqlite3
import subprocess
import tempfile
from uuid import uuid4

from sonustemper import album_layout as layout, album_workflow as workflow
from sonustemper.native_review_exports import identity, publication_lock, rename_new


MARKER = ".sonustemper-delivery.sqlite3"
COPY_ID = "disposable-copy"


def album_directory(path):
    if path.is_symlink() or not path.is_dir():
        raise ValueError("Choose a readable album directory")
    return path.resolve(strict=True)


def copy_for_delivery(source, destination):
    source = album_directory(source)
    destination = destination.parent.resolve(strict=True) / destination.name
    if destination.is_relative_to(source) or destination.is_symlink() or destination.exists():
        raise ValueError("Choose a new disposable album folder outside the source")
    with tempfile.TemporaryDirectory(prefix=".sonustemper-copy-", dir=destination.parent) as directory:
        pending = Path(directory) / "album"
        pending.mkdir(mode=0o700)
        for root, folders, files in os.walk(source, followlinks=False):
            parent = Path(root)
            relative = parent.relative_to(source)
            target = pending / relative
            folders[:] = [name for name in folders if not name.startswith(".sonustemper-")]
            for name in folders:
                layout.child(parent, name)
                layout.child(target, name).mkdir()
            for name in files:
                if name == MARKER or name.startswith(".sonustemper-"):
                    continue
                path = layout.child(parent, name)
                if path.is_file():
                    shutil.copyfile(path, layout.child(target, name))
        workflow.record(pending / MARKER, COPY_ID, status="disposable",
                        directory_identity=identity(pending), original=str(source))
        rename_new(pending, destination)
    return {"album": str(destination), "source": str(source), "disposable": True}


def disposable_db(album):
    path = layout.child(album, MARKER)
    if path.is_file():
        try:
            with closing(sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True)) as database:
                row = database.execute("SELECT state FROM album_jobs WHERE id = ?", (COPY_ID,)).fetchone()
            state = json.loads(row[0]) if row else {}
            if state.get("status") == "disposable" and state.get("directory_identity") == identity(album):
                return path
        except (sqlite3.Error, ValueError):
            pass
    raise ValueError("First create an explicitly disposable album copy")


def preflight(album, stage, settings, metadata_only=False, replace=False):
    album = album_directory(album)
    tracks = workflow.wavs(album, stage)
    if not tracks:
        raise ValueError(f"No {stage} WAV files are available in this album")
    workflow.require_full_album(album, stage, tracks)
    cover = workflow.delivery_cover(album, settings.get("cover", ""))
    try:
        database = disposable_db(album)
    except ValueError:
        database = None
    previous = workflow.published_tracks(database, str(album)) if database else {}
    paths = {path for track in tracks for path in previous.get(track.name, {}).get("files", [])
             if not path.startswith("mastered/") or stage == "raw"}
    if not metadata_only:
        paths.update(workflow.delivery_paths(album, tracks))
        paths.update(f"clean/{track.name}" for track in tracks)
        if stage == "raw":
            paths.update(f"mastered/{track.name}" for track in tracks)
    existing = sorted(path for path in paths if workflow.publication_path(album, path).exists())
    owned = workflow.owned_outputs(album, tracks, previous)
    taggable = all(previous.get(track.name, {}).get("source") == stage and
                   f"mp3s/{previous[track.name]['mp3']}" in owned for track in tracks)
    return {
        "tracks": len(tracks), "existing": existing, "owned": sorted(owned.intersection(existing)),
        "unmanaged": sorted(set(existing) - owned), "cover": cover.name if cover else None,
        "can_update_tags": taggable, "will_replace": replace or metadata_only,
        "disposable": database is not None,
    }


def recover_layout(album, journal):
    moves = journal["layout"]
    applied = []
    for move in moves:
        target = layout.layout_path(album, move["target"])
        if not target.exists():
            continue
        original = layout.layout_path(album, move["source"]) if move["source"] is not None else None
        if original is not None and original.exists():
            raise ValueError(f"Cannot recover an ambiguous layout move: {move['target']}")
        applied.append(move)
    layout.rollback_layout(album, applied)


def recover(album, database):
    for job, state in workflow.job_states(database, ("running", "failed")):
        if state["status"] == "failed" and not (state.get("publication") or state.get("layout")):
            continue
        try:
            if state.get("layout"):
                recover_layout(album, state)
            if state.get("work"):
                work = layout.child(album, state["work"])
                if not work.name.startswith(".sonustemper-"):
                    raise ValueError("Invalid publication staging folder")
                if state.get("publication"):
                    if not work.is_dir():
                        raise ValueError("The publication staging folder is missing")
                    workflow.rollback_publication(album, work, state["publication"]["entries"])
                if work.is_dir():
                    shutil.rmtree(work)
        except (OSError, ValueError) as exc:
            workflow.record(database, job, status="failed", stage="Recovery needed", error=str(exc))
            raise RuntimeError("A previous delivery requires recovery") from exc
        workflow.record(database, job, status="failed", stage="Interrupted", publication=None, layout=None,
                        error="The operation stopped before completion. Retry when ready.")


def organize_album(album, apply=False):
    album = album_directory(album)
    if not apply:
        return {"dry_run": True, "moves": layout.layout_plan(album)}
    database = disposable_db(album)
    with publication_lock(album):
        recover(album, database)
        moves = layout.layout_plan(album)
        if moves:
            job = uuid4().hex
            workflow.record(database, job, status="running", stage="Organizing", layout=moves)
            try:
                layout.apply_layout(album, moves)
            except (OSError, ValueError, RuntimeError) as exc:
                workflow.record(database, job, status="failed", stage="Organize failed", error=str(exc))
                raise
            workflow.record(database, job, status="complete", stage="Organized", layout=None, moves=moves)
    return {"dry_run": False, "moves": moves}


def organize_location(root, apply=False):
    root = album_directory(root)

    def folders(directory):
        return sorted(path for path in directory.iterdir()
                      if not path.name.startswith((".", "#", "@")) and not path.is_symlink() and path.is_dir())

    planned, errors = [], []
    for artist in folders(root):
        for album in folders(artist):
            item = {"artist_folder": artist.name, "album_folder": album.name}
            try:
                moves = layout.layout_plan(album)
                if moves:
                    if apply:
                        disposable_db(album)
                    planned.append((album, {**item, "moves": moves}))
            except (OSError, ValueError) as exc:
                errors.append({**item, "error": str(exc)})
    if apply and not errors:
        for album, row in planned:
            try:
                organized = organize_album(album, True)
                row.update(applied=True, moves=organized["moves"])
            except (OSError, ValueError, RuntimeError) as exc:
                errors.append({**row, "error": str(exc)})
    return {"dry_run": not apply, "albums": [row for _, row in planned], "errors": errors}


def publish_album(album, stage, settings, *, metadata_only=False, replace=False, in_library=False):
    album = album_directory(album)
    if in_library and not metadata_only:
        raise ValueError("Finalize into the library from a reviewed render")
    database = layout.child(album, ".sonustemper-library.sqlite3") if in_library else disposable_db(album)
    with publication_lock(album):
        recover(album, database)
        tracks = workflow.wavs(album, stage)
        if not in_library:
            assessment = preflight(album, stage, settings, metadata_only, replace)
            if not metadata_only and stage == "raw" and tracks[0].parent == album:
                raise ValueError("Organize the disposable copy before delivering flat WAVs")
            if metadata_only and not assessment["can_update_tags"]:
                raise ValueError("Render the approved audio before updating its tags")
            if assessment["existing"] and not (replace or metadata_only):
                raise FileExistsError("Existing deliveries require explicit replacement approval")
        job = uuid4().hex
        previous = workflow.published_tracks(database, str(album))
        settings = {**settings, "replace": replace, "metadata_only": metadata_only, "id3_only": in_library}
        workflow.record(database, job, status="running", stage="Publishing", album_key=str(album), settings=settings)
        try:
            results = workflow.render_album(
                album, tracks, settings, lambda **changes: workflow.record(database, job, **changes), previous=previous,
            )
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
            current = workflow.record(database, job)
            workflow.record(database, job, status="failed", error=str(exc))
            if current.get("publication"):
                recover(album, database)
            raise
        return {"id": job, "album": str(album), "status": "complete", "tracks": results}


def save_track_text(album, stage, track, kind, text):
    album = album_directory(album)
    database = disposable_db(album)
    with publication_lock(album):
        recover(album, database)
        selected = next((source for source in workflow.wavs(album, stage) if source.name == track), None)
        if selected is None:
            raise ValueError("Choose a track in the selected album stage")
        saved = workflow.write_track_text(album, selected.stem, kind, text)
    return {"saved": True, "text": saved, **({"draft": workflow.lyrics_draft(saved)} if kind == "prompt" else {})}


EXTRA_FORMATS = {
    "flac": ("flac", ("-c:a", "flac", "-sample_fmt", "s32", "-compression_level", "5")),
    "aac": ("m4a", ("-c:a", "aac", "-b:a", "256k")),
    "opus": ("ogg", ("-c:a", "libopus", "-b:a", "160k", "-ar", "48000")),
}


def publish_review(album, review_job, state, *, replace=False, in_library=False, formats=None):
    album = album_directory(album)
    if in_library:
        if str(album) != state.get("source_album"):
            raise ValueError("Finalize into the original album selected for this review")
        database = layout.child(album, ".sonustemper-library.sqlite3")
    else:
        database = disposable_db(album)
    if formats is not None and not in_library:
        raise ValueError("Compact delivery requires the original library album")
    settings = state["settings"]
    stage = settings["source"]
    library_delivery = formats is not None and layout.uses_library_layout(album)
    if formats is not None and stage != "raw":
        raise ValueError("Choose Raw WAVs to finalize without overwriting an existing master source")
    outputs = [{**row, "files": list(row["files"]), "output_sha256": dict(row["output_sha256"])}
               for row in state["results"]]
    with publication_lock(album):
        recover(album, database)
        tracks = workflow.wavs(album, stage)
        workflow.require_full_album(album, stage, tracks)
        if [track.name for track in tracks] != [row["track"] for row in outputs]:
            raise ValueError("The album does not match the reviewed source tracks")
        if any(workflow.digest(track) != row["source_sha256"] for track, row in zip(tracks, outputs)):
            raise ValueError("A source track changed after review")
        if formats is None and stage == "raw" and tracks[0].parent == album:
            raise ValueError("Move loose source WAVs into the album’s 00 - raw folder before finalizing.")
        if formats is None:
            assessment = preflight(album, stage, settings, replace=replace)
            if assessment["existing"] and not replace:
                raise FileExistsError("Existing deliveries require explicit replacement approval")
        previous = workflow.published_tracks(database, str(album))
        work = Path(tempfile.mkdtemp(prefix=".sonustemper-", dir=album))
        source = layout.child(layout.child(review_job, "album"), state["work"])
        job = uuid4().hex
        workflow.record(database, job, status="running", stage="Preparing approved files", work=work.name,
                        album_key=str(album), settings=settings)

        def report(**changes):
            return workflow.record(database, job, **changes)

        try:
            for row in outputs:
                review_mp3 = row["mp3"]
                review_lyrics = f"mp3s/{Path(review_mp3).stem}.lrc"
                if library_delivery:
                    row["mp3"] = f"{Path(row['track']).stem}.mp3"
                    row["wav"] = row["track"]
                fingerprints = row["output_sha256"]
                if formats is not None:
                    fingerprints = {path: sha for path, sha in fingerprints.items()
                                    if not path.startswith(("mastered/", "clean/"))
                                    and not (library_delivery and path.startswith("lyrics/"))}
                row["output_sha256"] = {}
                for relative, digest in fingerprints.items():
                    output = relative
                    if formats is not None and relative.startswith("normalized/"):
                        output = f"mastered/{row['track']}"
                    if library_delivery and relative == f"mp3s/{review_mp3}":
                        output = f"mp3s/{row['mp3']}"
                    if library_delivery and relative == review_lyrics:
                        sidecar = workflow.publication_path(source, relative)
                        if workflow.digest(sidecar) != digest:
                            raise ValueError("The reviewed lyrics changed")
                        companion = workflow.stage_missing_lyrics(album, work, row["track"], sidecar)
                        if companion:
                            workflow.publication_path(album, companion).parent.mkdir(exist_ok=True)
                            row["output_sha256"][companion] = digest
                        continue
                    layout.child(work, output.split("/", 1)[0]).mkdir(exist_ok=True)
                    target = workflow.publication_path(work, output)
                    published = workflow.publication_path(album, output)
                    if formats is not None and published in tracks:
                        raise FileExistsError(f"Finalizing would replace a source WAV: {published.name}")
                    shutil.copyfile(workflow.publication_path(source, relative), target)
                    if workflow.digest(target) != digest:
                        raise ValueError(f"The reviewed file changed: {target.name}")
                    published.parent.mkdir(exist_ok=True)
                    row["output_sha256"][output] = digest
                    if formats is not None and output.startswith("mastered/"):
                        for codec in formats:
                            extension, options = EXTRA_FORMATS[codec]
                            folder = "ogg" if codec == "opus" else codec
                            extra = f"{folder if library_delivery else 'formats'}/{Path(row['mp3']).stem}.{extension}"
                            encoded = workflow.publication_path(work, extra)
                            encoded.parent.mkdir(exist_ok=True)
                            workflow.ffmpeg(target, encoded, *options)
                            workflow.publication_path(album, extra).parent.mkdir(exist_ok=True)
                            row["output_sha256"][extra] = workflow.digest(encoded)
                if library_delivery:
                    stem = Path(row["track"]).stem
                    fields = dict(state["requested_settings"].get("track_text", {}).get(row["track"], {}))
                    if review_lyrics in fingerprints:
                        fields["lyrics"] = workflow.publication_path(source, review_lyrics).read_text(encoding="utf-8")
                    text_files = {**workflow.TRACK_TEXT_FILES, "negative": ("negative-prompts", ".md")}
                    for kind, (folder, suffix) in text_files.items():
                        content = fields.get(kind, "")
                        if not content or content == workflow.text_asset(album, folder, stem, suffix):
                            continue
                        workflow.save_text_asset(work, folder, stem, suffix, content)
                        relative = f"{folder}/{stem}{suffix}"
                        published = workflow.publication_path(album, relative)
                        published.parent.mkdir(exist_ok=True)
                        row["output_sha256"][relative] = workflow.digest(workflow.publication_path(work, relative))
                row["files"] = list(row["output_sha256"])
                if in_library and not library_delivery:
                    relative = f"mp3s/{Path(row['mp3']).with_suffix('.lrc').name}"
                    if relative in row["output_sha256"]:
                        sidecar = workflow.publication_path(work, relative)
                        companion = workflow.stage_missing_lyrics(album, work, row["track"], sidecar)
                        if companion:
                            workflow.publication_path(album, companion).parent.mkdir(exist_ok=True)
                            row["files"].append(companion)
                            row["output_sha256"][companion] = workflow.digest(sidecar)
            stages = {relative.split("/", 1)[0] for row in outputs for relative in row["files"]}
            if formats is None:
                workflow.publish_deliveries(album, tracks, work, outputs, stages, replace, report, previous)
            else:
                paths = {path for row in outputs for path in row["files"]}
                owned = workflow.owned_outputs(album, tracks, previous)
                superseded = {path for path in owned if path.startswith(("mastered/", "mp3s/", "formats/", "ogg/", "flac/", "aac/"))}
                superseded = {path for path in superseded if workflow.publication_path(album, path) not in tracks}
                for path in paths - owned:
                    target = workflow.publication_path(album, path)
                    if path.endswith(".lrc") and target.exists() and workflow.digest(target) != workflow.digest(
                        workflow.publication_path(work, path)
                    ):
                        raise FileExistsError(f"An unmanaged lyrics file exists: {path}")
                workflow.publish(album, work, paths, superseded, replace, report, outputs)
        except (OSError, ValueError, RuntimeError) as exc:
            report(status="failed", error=str(exc))
            if report().get("publication"):
                recover(album, database)
            raise
        finally:
            if not report().get("publication"):
                shutil.rmtree(work, ignore_errors=True)
        return {"id": job, "album": str(album), "status": "complete", "tracks": outputs}


def add_cover(album, image):
    album = album_directory(album)
    suffix = image.suffix.lower()
    if image.is_symlink() or not image.is_file() or suffix not in {".jpg", ".jpeg", ".png"}:
        raise ValueError("Choose a JPEG or PNG cover image")
    if image.name.startswith((".", "#", "@")):
        raise ValueError("Choose a cover image with a visible filename")
    folder = layout.stage_dir(album, "images") if layout.uses_library_layout(album) else album
    target = layout.child(folder, image.name)
    with tempfile.TemporaryDirectory(prefix=".cover-", dir=album) as directory:
        candidate = Path(directory) / image.name
        shutil.copyfile(image, candidate)
        with candidate.open("rb") as handle:
            header = handle.read(8)
        expected = b"\x89PNG\r\n\x1a\n" if suffix == ".png" else b"\xff\xd8\xff"
        if not header.startswith(expected):
            raise ValueError("The image contents do not match its JPEG or PNG extension")
        workflow.delivery_cover(candidate.parent, candidate.name)
        workflow.artwork_jpeg(candidate, Path(directory) / ".validated.jpg")
        with publication_lock(album):
            folder.mkdir(exist_ok=True)
            if target.is_file() and workflow.digest(target) == workflow.digest(candidate):
                return {"name": target.name, "path": str(target)}
            rename_new(candidate, target)
    return {"name": target.name, "path": str(target)}


def import_library_wavs(root, artist, album_name, songs):
    root = album_directory(root)
    for name in (artist, album_name, *(title for _, title in songs)):
        if name.startswith((".", "#", "@")) or not name.strip() or name.strip() != name:
            raise ValueError("Use a visible artist, album and song name")
        layout.child(root, name)
    artist_dir = layout.child(root, artist)
    album = layout.child(artist_dir, album_name)
    names = [title + ".wav" for _, title in songs]
    if len({name.casefold() for name in names}) != len(names):
        raise ValueError("Song names must be unique")
    sources = [Path(path) for path, _ in songs]
    if any(path.suffix.lower() != ".wav" or path.is_symlink() or not path.is_file() for path in sources):
        raise ValueError("Choose readable WAV files")
    artist_dir.mkdir(exist_ok=True)
    try:
        album.mkdir()
        new_album = True
    except FileExistsError:
        new_album = False
    with publication_lock(album):
        if new_album:
            for stage, folder in layout.LIBRARY_FOLDERS.items():
                if stage not in {"flac", "aac"}:
                    layout.child(album, folder).mkdir(exist_ok=True)
        if layout.flat_raw(album):
            raise ValueError("Organize the album's existing loose WAVs before adding songs")
        raw = layout.stage_dir(album, "raw")
        existing = {path.name.casefold() for path in raw.iterdir()} if raw.exists() else set()
        if any(name.casefold() in existing for name in names):
            raise FileExistsError("A song with that name already exists in the album")
        raw.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".import-", dir=album) as directory:
            staged = Path(directory)
            for source, name in zip(sources, names):
                shutil.copyfile(source, staged / name)
            added = []
            try:
                for name in names:
                    target = layout.child(raw, name)
                    rename_new(staged / name, target)
                    added.append(target)
            except OSError:
                for target in added:
                    target.unlink()
                raise
    return {"imported": len(names)}
