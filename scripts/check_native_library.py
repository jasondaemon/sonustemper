"""Verify read-only native library browsing with a disposable synthetic tree."""

import argparse
from pathlib import Path
import shutil
import sys
import tempfile

from check_native_wav_slice import ROOT, digest, invoke, write_fixture


LOCAL = "Local Library"
REMOVABLE = "Removable Library"
ARTIST = "Synthetic Artist"
NUMBERED = "Numbered Album"
LEGACY = "Legacy Album"
RAW_TRACK = "01. Source.WAV"
MASTERED_TRACK = "01. Mastered.wav"
LEGACY_TRACK = "02. Loose.wav"
REMOVABLE_TRACK = "01. Alternate.wav"
MANUAL_CHECKS = f"""\
1. In SonusTemper Settings, add both {LOCAL} and {REMOVABLE} from the fixture.
2. Confirm {LOCAL} shows the numbered and legacy albums and the expected sources.
   Select and review a source, then reopen the app to verify the locations persisted.
3. Quit, rename {REMOVABLE} in Finder, then reopen. Confirm the unavailable
   location can be handled without preventing use of {LOCAL}.
4. Quit and restore the original folder name. Reopen and confirm browsing works
   again or reconnect the location in Settings. Confirm the alternate track never
   appears under {LOCAL}, even though its artist and album names are identical.
5. Confirm {LEGACY} still contains its loose WAV and no new stage folders.
   Write any exported WAV to a separate folder outside these fixtures.
"""


def create_library_fixture(root):
    root.mkdir()
    numbered = root / LOCAL / ARTIST / NUMBERED
    raw = numbered / "00 - raw"
    raw.mkdir(parents=True)
    fixture = raw / RAW_TRACK
    write_fixture(fixture)

    mastered = numbered / "01 - mastered"
    mastered.mkdir()
    legacy = root / LOCAL / ARTIST / LEGACY
    legacy.mkdir()
    alternate = root / REMOVABLE / ARTIST / NUMBERED / "00 - raw"
    alternate.mkdir(parents=True)
    outside = root / "Outside Library" / "Outside Artist" / "Outside Album"
    outside.mkdir(parents=True)
    for destination in (
        mastered / MASTERED_TRACK,
        legacy / LEGACY_TRACK,
        alternate / REMOVABLE_TRACK,
        outside / "Outside.wav",
        raw / ".Hidden.wav",
    ):
        shutil.copyfile(fixture, destination)

    (raw / "readme.txt").write_text("Not an audio source.\n")
    (root / LOCAL / ".Hidden Artist").mkdir()
    (root / LOCAL / ARTIST / ".Hidden Album").mkdir()
    (root / LOCAL / "Linked Artist").symlink_to(outside.parent, target_is_directory=True)
    (root / LOCAL / ARTIST / "Linked Album").symlink_to(outside, target_is_directory=True)
    (raw / "Linked Track.wav").symlink_to(outside / "Outside.wav")


def snapshot(root):
    entries = {}
    for path in (root, *sorted(root.rglob("*"))):
        state = path.lstat()
        if path.is_symlink():
            contents = str(path.readlink())
        elif path.is_file():
            contents = digest(path)
        else:
            contents = None
        entries[path.relative_to(root)] = (
            state.st_mode, state.st_ino, state.st_mtime_ns, contents,
        )
    return entries


def check_sources(payload, *, raw=None, mastered=None):
    for stage, path in (("raw", raw), ("mastered", mastered)):
        assert payload[stage] == ([path.name] if path else []), payload
        sources = payload["sources"][stage]
        assert len(sources) == int(path is not None), payload
        if path:
            assert sources[0]["name"] == path.name, sources
            returned = Path(sources[0]["path"])
            assert returned.is_absolute() and returned == path, sources


def check_unchanged(root, before):
    after = snapshot(root)
    changed = [path for path in sorted(before.keys() | after.keys()) if before.get(path) != after.get(path)]
    assert not changed, f"Library browsing changed the fixture: {changed}"


def check_library(engine):
    with tempfile.TemporaryDirectory(prefix="sonustemper-native-library-qa-") as work:
        root = Path(work).resolve() / "Fixtures"
        create_library_fixture(root)
        before = snapshot(root)
        local = root / LOCAL
        removable = root / REMOVABLE
        assert invoke(engine, "library", local)["artists"] == [ARTIST]
        assert invoke(engine, "library", removable)["artists"] == [ARTIST]
        assert invoke(engine, "library", local, "--artist", ARTIST)["albums"] == [LEGACY, NUMBERED]
        assert invoke(engine, "library", removable, "--artist", ARTIST)["albums"] == [NUMBERED]

        local_listing = invoke(engine, "library", local)
        assert local_listing["album_counts"] == {ARTIST: 2}
        assert local_listing["mastered_album_counts"] == {ARTIST: 1}
        assert invoke(engine, "library", local, "--artist", ARTIST)["song_counts"] == {LEGACY: 1, NUMBERED: 1}
        assert invoke(engine, "library", removable, "--artist", ARTIST)["song_counts"] == {NUMBERED: 1}

        numbered = local / ARTIST / NUMBERED
        check_sources(
            invoke(engine, "library", local, "--artist", ARTIST, "--album", NUMBERED),
            raw=numbered / "00 - raw" / RAW_TRACK,
            mastered=numbered / "01 - mastered" / MASTERED_TRACK,
        )
        check_sources(
            invoke(engine, "library", local, "--artist", ARTIST, "--album", LEGACY),
            raw=local / ARTIST / LEGACY / LEGACY_TRACK,
        )
        check_sources(
            invoke(engine, "library", removable, "--artist", ARTIST, "--album", NUMBERED),
            raw=removable / ARTIST / NUMBERED / "00 - raw" / REMOVABLE_TRACK,
        )

        invoke(engine, "library", local, "--artist", "../Outside Library", succeeds=False)
        invoke(engine, "library", local, "--artist", "Linked Artist", succeeds=False)
        invoke(engine, "library", local, "--album", NUMBERED, succeeds=False)
        for album in ("..", "Linked Album", str(root / "Outside Library")):
            invoke(engine, "library", local, "--artist", ARTIST, "--album", album, succeeds=False)
        check_unchanged(root, before)

        # Simulate the second registered location disappearing without involving a NAS.
        removable.rename(root / "Disconnected Library")
        before = snapshot(root)
        invoke(engine, "library", removable, succeeds=False)
        assert invoke(engine, "library", local)["artists"] == [ARTIST]
        check_unchanged(root, before)

    print("Native library browsing passed layout, root isolation, path safety, and read-only checks.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog=MANUAL_CHECKS,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--engine", type=Path, help="use the bundled sonustemper-engine executable")
    mode.add_argument("--fixture", type=Path, help="create a new fixture tree for manual testing")
    args = parser.parse_args()
    if args.fixture is not None:
        create_library_fixture(args.fixture.resolve())
        print(f"Created fixture in {args.fixture}")
        print(MANUAL_CHECKS)
        return
    engine = [str(args.engine.resolve())] if args.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    check_library(engine)


if __name__ == "__main__":
    main()
