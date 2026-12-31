"""Prune only identity-bound expired native review work."""

from contextlib import closing, contextmanager
import fcntl
import hashlib
import json
import os
import re
import shutil
import sqlite3
import stat
from time import time

from sonustemper.native_review_exports import identity, publication_lock


WORK = re.compile(r"\.sonustemper-[a-z0-9_]{8}")
OUTPUT_FOLDERS = {"clean", "mastered", "normalized", "mp3s", "lyrics"}


def digest(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise ValueError(f"Expected a regular review file: {path.name}")
        return hashlib.file_digest(handle, "sha256").hexdigest()


def proof(job, state):
    folder = job / "album" / state["work"]
    cover = folder / "cover.jpg"
    return {"identity": identity(folder), "cover_sha256": digest(cover) if cover.is_file() else None}


def state_of(database, review_id):
    if database.is_symlink() or not database.is_file():
        return {}
    with closing(sqlite3.connect(f"{database.as_uri()}?mode=ro", uri=True)) as connection:
        row = connection.execute("SELECT state FROM album_jobs WHERE id = ?", (review_id,)).fetchone()
    value = json.loads(row[0]) if row else {}
    return value if isinstance(value, dict) else {}


def update(database, review_id, **changes):
    with closing(sqlite3.connect(database)) as connection, connection:
        connection.execute("BEGIN IMMEDIATE")
        row = connection.execute("SELECT state FROM album_jobs WHERE id = ?", (review_id,)).fetchone()
        state = json.loads(row[0])
        state.update(changes)
        connection.execute("UPDATE album_jobs SET state = ? WHERE id = ?", (json.dumps(state), review_id))


@contextmanager
def render_lock(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise ValueError("The native render claim is invalid")
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def eligible(state, now):
    expires = state.get("expires")
    return (state.get("status") == "ready" and state.get("pruned_at") is None
            and type(expires) in (int, float) and 0 < expires <= now)


def expected_files(state):
    files = {}
    for row in state["results"]:
        for relative, checksum in row["output_sha256"].items():
            pieces = relative.split("/")
            if len(pieces) != 2 or pieces[0] not in OUTPUT_FOLDERS or pieces[1] in ("", ".", ".."):
                raise ValueError("The SQLite review contains an invalid staged path")
            files[relative] = checksum
    if not any(path.startswith("normalized/") for path in files):
        raise ValueError("The SQLite review has no staged WAV")
    if state["review_work_proof"]["cover_sha256"]:
        files["cover.jpg"] = state["review_work_proof"]["cover_sha256"]
    return files


def verify_work_contents(folder, state):
    expected = expected_files(state)
    for item in folder.rglob("*"):
        relative = item.relative_to(folder).as_posix()
        if item.is_symlink():
            raise ValueError("The review work contains an unexpected symbolic link")
        if item.is_dir():
            if relative not in OUTPUT_FOLDERS:
                raise ValueError("The review work contains an untracked directory")
        elif relative not in expected or digest(item) != expected[relative]:
            raise ValueError("The review work contains an untracked or changed file")


def prune_job(job, database, names, summary, now):
    review_id, _, manifest_name = names
    with render_lock(job / ".claimed"), publication_lock(job, blocking=False):
        state = state_of(database, review_id)
        if not eligible(state, now):
            return False
        if state.get("publication"):
            raise ValueError("An export publication still requires recovery")
        ownership = state.get("review_work_proof")
        if not ownership or not WORK.fullmatch(state.get("work", "")):
            raise ValueError("No persisted native review work identity")
        album = job / "album"
        if album.is_symlink() or not album.is_dir():
            raise ValueError("The review album directory is not a regular directory")
        work = album / state["work"]
        if work.is_symlink():
            raise ValueError("The review work directory is a symbolic link")
        manifest = job / manifest_name
        manifest_digest = digest(manifest)
        pending = state.get("prune_manifest_sha256")
        if pending is not None and pending != manifest_digest:
            raise ValueError("The review manifest changed during pruning")
        if work.exists():
            if not work.is_dir() or identity(work) != ownership["identity"]:
                raise ValueError("The review work identity changed")
            if pending is None and json.loads(manifest.read_text(encoding="utf-8")) != summary(job, state):
                raise ValueError("The review manifest does not match SQLite provenance")
            # Pruning is allowed to remove only verified engine-owned files.
            verify_work_contents(work, state)
            if pending is None:
                update(database, review_id, prune_manifest_sha256=manifest_digest)
            fd = os.open(album, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                current = os.stat(state["work"], dir_fd=fd, follow_symlinks=False)
                if not stat.S_ISDIR(current.st_mode) or [current.st_dev, current.st_ino] != ownership["identity"]:
                    raise ValueError("The review work identity changed")
                shutil.rmtree(state["work"], dir_fd=fd)
            finally:
                os.close(fd)
        elif pending is None:
            raise ValueError("The review work is missing without a prune receipt")
        update(database, review_id, pruned_at=time(), prune_manifest_sha256=None)
        return True


def prune_reviews(root, names, summary):
    if root.is_symlink():
        raise ValueError("Choose the native private review directory")
    if not shutil.rmtree.avoids_symlink_attacks:
        raise RuntimeError("Safe review pruning is unavailable on this platform")
    if not root.is_dir():
        return {"pruned": 0, "paths": [], "skipped": []}
    review_id, database_name, _ = names
    now = time()
    paths, skipped = [], []
    for job in sorted(root.resolve(strict=True).iterdir()):
        if job.is_symlink() or not job.is_dir():
            continue
        database = job / database_name
        try:
            if eligible(state_of(database, review_id), now) and prune_job(job, database, names, summary, now):
                paths.append(str(job))
        except BlockingIOError:
            skipped.append({"job": str(job), "reason": "The review or export is still in use"})
        except (OSError, ValueError, TypeError, KeyError, sqlite3.Error) as exc:
            skipped.append({"job": str(job), "reason": str(exc)})
    return {"pruned": len(paths), "paths": paths, "skipped": skipped}
