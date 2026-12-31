"""Verify private review expiry and filtered-noise audition with synthetic audio."""

import argparse
from contextlib import closing
import fcntl
import json
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile
from time import time

from check_native_wav_slice import ROOT, digest, invoke, write_fixture


def edit_state(job, **changes):
    with closing(sqlite3.connect(job / "review.sqlite3")) as database, database:
        (encoded,) = database.execute("SELECT state FROM album_jobs WHERE id = 'native-wav'").fetchone()
        state = json.loads(encoded)
        state.update(changes)
        database.execute("UPDATE album_jobs SET state = ? WHERE id = 'native-wav'", (json.dumps(state),))
    return state


def check_expiry(engine, root, original):
    jobs = root / "Reviews"
    jobs.mkdir()
    job = jobs / "Expired"
    review = invoke(engine, "render", original, job)
    export = root / "published.wav"
    invoke(engine, "export", job / "review.json", export)
    old_export = digest(export)
    old_source = digest(original)
    state = edit_state(job, expires=time() - 1)
    work = job / "album" / state["work"]
    assert work.is_dir()
    assert invoke(engine, "jobs", jobs)["jobs"][0]["status"] == "expired"
    assert work.is_dir(), "A history read must not prune review work"

    unknown = work / "user-owned.wav"
    shutil.copyfile(original, unknown)
    assert invoke(engine, "prune-reviews", jobs)["pruned"] == 0
    assert unknown.is_file(), "Untracked user files must remain"
    unknown.unlink()
    link = work / "outside.wav"
    link.symlink_to(original)
    assert invoke(engine, "prune-reviews", jobs)["pruned"] == 0 and link.is_symlink()
    link.unlink()
    renamed = work.with_name("saved-for-proof-check")
    work.rename(renamed)
    shutil.copytree(renamed, work)
    assert invoke(engine, "prune-reviews", jobs)["pruned"] == 0 and work.is_dir()
    shutil.rmtree(work)
    renamed.rename(work)
    with (job / ".claimed").open("r") as claimed:
        fcntl.flock(claimed, fcntl.LOCK_EX)
        assert invoke(engine, "prune-reviews", jobs)["pruned"] == 0
        assert work.is_dir()
    with (job / ".publication.lock").open("r") as publishing:
        fcntl.flock(publishing, fcntl.LOCK_EX)
        assert invoke(engine, "prune-reviews", jobs)["pruned"] == 0
        assert work.is_dir()
    edit_state(job, publication={"pending": True})
    assert invoke(engine, "prune-reviews", jobs)["pruned"] == 0
    edit_state(job, publication=None)

    fresh = jobs / "Fresh"
    fresh_review = invoke(engine, "render", original, fresh)
    manifest = job / "review.json"
    old_manifest = digest(manifest)
    result = invoke(engine, "prune-reviews", jobs)
    assert result["pruned"] == 1 and result["paths"] == [str(job)], result
    assert not work.exists() and Path(review["original_wav"]).is_file()
    assert Path(fresh_review["reviewed_wav"]).is_file()
    assert digest(manifest) == old_manifest and digest(export) == old_export and digest(original) == old_source
    current = invoke(engine, "job-status", job)
    assert current["status"] == "expired" and current["pruned_at"] and current["exports"], current
    invoke(engine, "export", manifest, root / "wrong.wav", succeeds=False)
    assert invoke(engine, "prune-reviews", jobs)["pruned"] == 0

    state = edit_state(fresh, expires=time() - 1, review_work_proof=None)
    fresh_work = fresh / "album" / state["work"]
    assert invoke(engine, "prune-reviews", jobs)["pruned"] == 0
    assert fresh_work.is_dir(), "An older review without work identity requires explicit handling"
    stat = fresh_work.stat()
    edit_state(fresh, review_work_proof={"identity": [stat.st_dev, stat.st_ino], "cover_sha256": None})
    edit_state(fresh, prune_manifest_sha256=digest(fresh / "review.json"))
    shutil.rmtree(fresh_work)
    assert invoke(engine, "prune-reviews", jobs)["pruned"] == 1
    assert invoke(engine, "job-status", fresh)["pruned_at"]


def check_noise(engine, root, source):
    catalog = invoke(engine, "catalog")["noise_presets"]
    assert {item["title"] for item in catalog} >= {"Hiss Reduction", "Gentle Denoise", "Rumble Removal"}
    assert all(item["noise"]["band_depth_db"] >= 0 for item in catalog)
    selections = [
        {"id": "first", "f_low": 420, "f_high": 460, "apply_scope": "global", "method": "legacy"},
        {"id": "second", "f_low": 630, "f_high": 680, "apply_scope": "global", "method": "spectral"},
    ]

    def render(label, settings):
        return digest(Path(invoke(engine, "audition", source, root / label, "noise-filtered",
                                  "--settings", json.dumps(settings))["audio"]))

    plain = render("Filtered", {"noise_selections": selections})
    other_controls = render("Mixed", {
        "noise_selections": selections, "preset": "warm", "cleanup": True,
        "voice_controls": {"deharsh": {"enabled": True, "freq_hz": 4000, "amount_db": -4}},
    })
    assert plain == other_controls, "Filtered noise audition included unrelated processing"
    assert plain != render("One", {"noise_selections": selections[:1]})
    assert plain == render("Disabled", {"noise_selections": [*selections, {
        "id": "off", "enabled": False, "f_low": 100, "f_high": 300, "apply_scope": "global",
    }]})
    invoke(engine, "audition", source, root / "None", "noise-filtered", "--settings",
           json.dumps({"noise_selections": selections, "noise_enabled": False}), succeeds=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", type=Path, help="Use the bundled sonustemper-engine executable")
    options = parser.parse_args()
    engine = [str(options.engine.resolve())] if options.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    with tempfile.TemporaryDirectory(prefix="sonustemper-expiry-") as directory:
        root = Path(directory).resolve()
        input_wav = root / "Test.wav"
        write_fixture(input_wav)
        check_expiry(engine, root, input_wav)
        check_noise(engine, root, input_wav)
    print("Verified locked expiry, ignored unowned files, preserved receipts, and isolated filtered-noise preview.")


if __name__ == "__main__":
    main()
