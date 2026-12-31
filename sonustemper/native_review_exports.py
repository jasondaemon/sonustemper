"""Transactional publication of an already reviewed native delivery."""

from contextlib import contextmanager
import ctypes
import errno
import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import stat
import sys
import tempfile
from time import time


def identity(path):
    info = path.lstat()
    if stat.S_ISLNK(info.st_mode):
        raise ValueError(f"Unexpected symbolic link: {path.name}")
    return [info.st_dev, info.st_ino]


def rename_new(source, target):
    """Publish atomically on supported Apple silicon and Linux filesystems."""
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        rename = libc.renamex_np
        rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
        arguments = (os.fsencode(source), os.fsencode(target), 0x00000004)  # RENAME_EXCL
    elif sys.platform.startswith("linux"):
        rename = libc.renameat2
        rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
        arguments = (-100, os.fsencode(source), -100, os.fsencode(target), 1)  # AT_FDCWD, RENAME_NOREPLACE
    else:
        raise OSError(errno.ENOTSUP, "Exclusive export rename is unavailable on this platform")
    rename.restype = ctypes.c_int
    if rename(*arguments) != 0:
        failure = ctypes.get_errno()
        if failure in (errno.EEXIST, errno.ENOTEMPTY):
            raise FileExistsError(f"Will not replace {target.name}")
        raise OSError(failure, os.strerror(failure), str(target))


@contextmanager
def publication_lock(job, *, blocking=True):
    fd = os.open(job / ".publication.lock", os.O_RDONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "rb") as handle:
        flags = fcntl.LOCK_EX if blocking else fcntl.LOCK_EX | fcntl.LOCK_NB
        fcntl.flock(handle, flags)
        yield


def validate_outputs(destination, expected):
    for relative, checksum in expected.items():
        path = destination / relative if relative else destination
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
            if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                raise ValueError(f"Expected a reviewed file: {path.name}")
            if hashlib.file_digest(source, "sha256").hexdigest() != checksum:
                raise ValueError(f"The exported file changed before recovery: {path.name}")


def receipt(journal):
    destination = Path(journal["destination"])
    return {
        "destination": str(destination),
        "exported_at": time(),
        "files": {str(destination / key if key else destination): value for key, value in journal["files"].items()},
    }


def recover_publication(report, state):
    journal = state.get("publication")
    if not journal:
        return state

    destination = Path(journal["destination"])
    staging = Path(journal["staging"])
    completed = None
    error = "The export stopped before completion. Export the review again."
    try:
        # A formerly staged inode appearing at the target proves rename succeeded.
        if journal.get("prepared_identity") and destination.exists() and identity(destination) == journal["prepared_identity"]:
            validate_outputs(destination, journal["files"])
            completed = receipt(journal)
            error = None
    except (OSError, ValueError) as exc:
        error = f"Review export recovery needs attention: {exc}"
    try:
        if not staging.name.startswith(".sonustemper-export-") or staging.parent != destination.parent:
            raise ValueError("Invalid export staging folder")
        if staging.exists() and identity(staging) == journal["staging_identity"]:
            shutil.rmtree(staging)
    except (OSError, ValueError) as exc:
        error = f"Review export recovery needs attention: {exc}"
    exports = [*state.get("exports", [])]
    if completed is not None:
        exports.append(completed)
    return report(publication=None, exports=exports, last_export_error=error)


def publish_review(job, destination, entries, *, album, report):
    """Copy and verify all files; reveal the complete delivery in one rename."""
    with publication_lock(job):
        state = recover_publication(report, report())
        if destination.exists() or destination.is_symlink():
            raise FileExistsError(f"Will not replace {destination.name}")
        staging = Path(tempfile.mkdtemp(prefix=".sonustemper-export-", dir=destination.parent))
        journal = {
            "destination": str(destination),
            "staging": str(staging),
            "staging_identity": identity(staging),
            "files": {path.name if album else "": checksum for path, checksum in entries},
        }
        report(publication=journal, last_export_error=None)
        pending = staging / "delivery"
        try:
            if album:
                pending.mkdir(mode=0o700)
            for path, checksum in entries:
                output = pending / path.name if album else pending
                with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
                    if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                        raise ValueError(f"Expected a reviewed file: {path.name}")
                    with output.open("xb") as copied:
                        shutil.copyfileobj(source, copied)
                        copied.flush()
                        os.fsync(copied.fileno())
                with output.open("rb") as copied:
                    if hashlib.file_digest(copied, "sha256").hexdigest() != checksum:
                        raise ValueError(f"The reviewed file changed: {path.name}. Render it again.")
            journal["prepared_identity"] = identity(pending)
            report(publication=journal)
            rename_new(pending, destination)
        except (OSError, ValueError) as exc:
            recover_publication(report, report())
            report(last_export_error=str(exc))
            raise
        result = receipt(journal)
        # Leave the journal in place if recording fails. The next opener can
        # recognize and adopt the exact published inode without repeating it.
        staging.rmdir()
        report(publication=None, exports=[*state.get("exports", []), result], last_export_error=None)
        return result
