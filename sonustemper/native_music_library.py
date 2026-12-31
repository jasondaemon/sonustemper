"""Import finalized local masters into Music and track the entries we created."""

from contextlib import closing
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import subprocess
import sys

from mutagen.id3 import ID3

from sonustemper import album_workflow
from sonustemper.album_layout import uses_library_layout
from sonustemper.native_review_exports import publication_lock
from sonustemper.tools import resolve_tool


IMPORT = '''
on run arguments
    set audioFile to POSIX file (item 1 of arguments)
    tell application id "com.apple.Music"
        set addedTrack to add audioFile
        if class of addedTrack is list then set addedTrack to item 1 of addedTrack
        return persistent ID of addedTrack
    end tell
end run
'''

UPDATE = '''
on run arguments
    set trackID to item 1 of arguments
    tell application id "com.apple.Music"
        set linkedTrack to first file track of library playlist 1 whose persistent ID is trackID
        set name of linkedTrack to item 2 of arguments
        set artist of linkedTrack to item 3 of arguments
        set album artist of linkedTrack to item 4 of arguments
        set album of linkedTrack to item 5 of arguments
        set year of linkedTrack to (item 6 of arguments) as integer
        set track number of linkedTrack to (item 7 of arguments) as integer
        set track count of linkedTrack to (item 8 of arguments) as integer
        set lyrics of linkedTrack to item 9 of arguments
    end tell
end run
'''


class MusicPermissionDenied(RuntimeError):
    pass


def music(script, *arguments):
    result = subprocess.run(["/usr/bin/osascript", "-e", script, "--", *arguments],
                            text=True, capture_output=True, timeout=90)
    if result.returncode:
        if re.search(r"\((-1743|-128)\)", result.stderr):
            raise MusicPermissionDenied("Allow SonusTemper to control Music in System Settings, then try again.")
        raise RuntimeError(result.stderr.strip() or "Music did not complete the request.")
    return result.stdout.strip()


def fingerprints(path):
    tags = ID3(path)

    def value(frame):
        return str(tags[frame]) if frame in tags else ""

    number, _, count = value("TRCK").partition("/")
    lyrics = next((str(frame.text) for frame in tags.getall("USLT")), "")
    year = (value("TDRC") or value("TYER"))[:4]
    fields = [value("TIT2"), value("TPE1"), value("TPE2"), value("TALB"),
              *(part if re.fullmatch(r"[0-9]{1,4}", part) else "0" for part in (year, number, count)), lyrics]
    audio = subprocess.run([
        resolve_tool("ffmpeg"), "-nostdin", "-v", "error", "-i", str(path),
        "-map", "0:a:0", "-c:a", "copy", "-f", "hash", "-hash", "sha256", "-",
    ], text=True, capture_output=True, check=True, timeout=60).stdout.strip()
    return audio, hashlib.sha256(json.dumps(fields).encode()).hexdigest(), fields


def send_finalized_album(album, state, database):
    if sys.platform != "darwin":
        raise ValueError("Apple Music import is available on macOS.")
    if database.is_symlink() or database.resolve().is_relative_to(album):
        raise ValueError("Choose a private application database outside the album.")
    database.parent.mkdir(parents=True, exist_ok=True)
    summary = {"added": 0, "updated": 0, "unchanged": 0, "audio_changed": 0}
    with publication_lock(album), closing(sqlite3.connect(database)) as conn:
        conn.execute("""CREATE TABLE IF NOT EXISTS music_imports (
            album TEXT, track TEXT, music_id TEXT, audio_hash TEXT, tag_hash TEXT,
            PRIMARY KEY (album, track)
        )""")
        conn.commit()
        tracks = []
        for row in state["results"]:
            relative = f"mp3s/{row['mp3']}"
            path = album_workflow.publication_path(album, relative)
            if uses_library_layout(album):
                path = album_workflow.publication_path(album, f"mp3s/{Path(row['track']).stem}.mp3")
            if not path.is_file() or album_workflow.digest(path) != row["output_sha256"][relative]:
                raise ValueError("Finalize the album again before sending its current MP3 files to Music.")
            tracks.append((row["track"], path, *fingerprints(path)))
        for track, path, audio, tags, fields in tracks:
            key = (str(album), track)
            entry = conn.execute(
                "SELECT music_id, audio_hash, tag_hash FROM music_imports WHERE album = ? AND track = ?", key
            ).fetchone()
            if entry is None:
                with conn:
                    conn.execute("INSERT INTO music_imports VALUES (?, ?, NULL, ?, ?)", (*key, audio, tags))
                try:
                    identifier = music(IMPORT, str(path))
                    if not re.fullmatch(r"[0-9A-Fa-f]{16}", identifier):
                        raise RuntimeError("Music did not return a track ID. Check Music before attempting another import.")
                except MusicPermissionDenied:
                    with conn:
                        conn.execute("DELETE FROM music_imports WHERE album = ? AND track = ?", key)
                    raise
                with conn:
                    conn.execute("UPDATE music_imports SET music_id = ? WHERE album = ? AND track = ?", (identifier, *key))
                summary["added"] += 1
                continue

            identifier, saved_audio, saved_tags = entry
            if identifier is None:
                raise RuntimeError("A previous import did not report its outcome. Check Music for the track before importing again.")
            if saved_audio != audio:
                summary["audio_changed"] += 1
            if saved_tags != tags:
                music(UPDATE, identifier, *fields)
                with conn:
                    conn.execute("UPDATE music_imports SET tag_hash = ? WHERE album = ? AND track = ?", (tags, *key))
                summary["updated"] += 1
            else:
                summary["unchanged"] += 1
    return summary
