"""Exercise standalone native Compare and Convert with disposable audio."""

import argparse
from base64 import b64decode
import hashlib
import json
import math
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import wave
from zipfile import ZipFile

from check_native_master_batch import check as check_master_batch


def fixture(path, amplitude):
    rate = 44100
    with wave.open(str(path), "wb") as audio:
        audio.setparams((2, 2, rate, 0, "NONE", "not compressed"))
        audio.writeframes(b"".join(
            struct.pack("<hh", sample, sample)
            for index in range(5 * rate)
            for sample in [round(amplitude * math.sin(2 * math.pi * 440 * index / rate))]
        ))


def checksum(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(engine, *arguments, succeeds=True):
    result = subprocess.run([*engine, *map(str, arguments)], capture_output=True, text=True, timeout=120)
    if succeeds:
        assert result.returncode == 0, result.stderr
        return json.loads(result.stdout)
    assert result.returncode != 0, result.stdout


def check(engine, directory):
    first = directory / "Reference.wav"
    second = directory / "Processed.wav"
    fixture(first, 2500)
    fixture(second, 5000)
    originals = {path: checksum(path) for path in (first, second)}
    measurements = run(engine, "compare-files", first, second, "--images", directory / "Spectrograms")
    for key in ("lufs", "true_peak"):
        difference = measurements["second"][key] - measurements["first"][key]
        assert abs(difference - 6.02) < 0.25, measurements
    assert all(measurements["first"][key] is not None for key in ("rms_level", "crest_factor", "lra"))
    series = measurements["analysis"]["series"]
    assert series["t"] and abs(series["lufs_st_delta"][-1] - 6.02) < 0.3, series
    for path in measurements["images"].values():
        assert Path(path).read_bytes().startswith(b"\x89PNG\r\n\x1a\n")

    formats = {
        "wav": {"sample_rate": 48000, "bit_depth": 24},
        "mp3": {"vbr": "v2"},
        "m4a": {"bitrate": 192},
        "aac": {"bitrate": 192},
        "ogg": {"quality": 5},
        "flac": {"sample_rate": 48000, "compression": 5, "bit_depth": 24},
    }
    for suffix, settings in formats.items():
        output = directory / f"Converted.{suffix}"
        result = run(engine, "convert-file", first, output, "--settings", json.dumps(settings))
        assert result["exported_path"] == str(output) and result["sha256"] == checksum(output)
        run(engine, "convert-file", second, output, succeeds=False)
        assert result["sha256"] == checksum(output), "Destination was replaced"

    rejected = directory / "Rejected.wav"
    run(engine, "convert-file", first, rejected, "--settings", '{"sample_rate":1}', succeeds=False)
    assert not rejected.exists()
    assert {path: checksum(path) for path in originals} == originals, "Source audio changed"
    batch = directory / "Batch"
    choices = {"sources": [str(first), str(second)], "formats": {"wav": {}, "flac": {}}}
    converted = run(engine, "convert-batch", batch, "--settings", json.dumps(choices))
    assert {Path(path).name for path in converted["files"]} == {
        "Reference.wav", "Reference.flac", "Processed.wav", "Processed.flac",
    }
    run(engine, "convert-batch", batch, "--settings", json.dumps(choices), succeeds=False)

    mp3 = directory / "Converted.mp3"
    source_checksum = checksum(mp3)
    second_mp3 = directory / "Other.mp3"
    run(engine, "convert-file", second, second_mp3)
    artwork = directory / "Cover.png"
    artwork.write_bytes(b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jAioAAAAASUVORK5CYII="
    ))
    tagged = directory / "Tagged.mp3"
    request = {
        "shared": {"album": "Disposable fixture", "artist": "Album Artist"},
        "files": [{"path": str(mp3), "tags": {"title": "First song", "track": "1/2"}}],
        "artwork_mode": "apply",
        "artwork_path": str(artwork),
    }
    assert run(engine, "tag-files", tagged, "--settings", json.dumps(request))["files"] == [str(tagged)]
    tags = run(engine, "read-mp3-tags", tagged)
    assert tags["title"] == "First song" and tags["track"] == "1/2" and tags["artwork"]["present"], tags
    matched = run(engine, "compare-files", mp3, tagged)
    assert matched["first"] == matched["second"], matched
    assert checksum(mp3) == source_checksum
    archive = directory / "Tagged.zip"
    request["files"] = [{"path": str(tagged)}, {"path": str(second_mp3)}]
    request["artwork_mode"] = "clear"
    run(engine, "tag-files", archive, "--settings", json.dumps(request))
    with ZipFile(archive) as package:
        assert set(package.namelist()) == {"Tagged.mp3", "Other.mp3"}
        unpacked = directory / "From ZIP.mp3"
        unpacked.write_bytes(package.read("Tagged.mp3"))
    assert not run(engine, "read-mp3-tags", unpacked)["artwork"]["present"]
    run(engine, "tag-files", archive, "--settings", json.dumps(request), succeeds=False)

    database = directory / "Presets.sqlite3"
    tone = {
        "preset": "album-v1/warm", "strength": 125, "stereo_width": 1.1,
        "guardrails": True, "bands": [
            {"type": "peaking", "freq_hz": 3000, "gain_db": -1.5, "q": 0.7, "enabled": True},
        ],
    }
    assert run(engine, "tone-presets", database) == {"presets": []} and not database.exists()
    saved = run(engine, "save-tone-preset", database, " Warm Vocal ", "--settings", json.dumps(tone))
    assert saved["presets"][0]["name"] == "Warm Vocal"
    assert saved["presets"][0]["tone"]["width"] == 1.1, saved
    run(engine, "save-tone-preset", database, "warm VOCAL", "--settings", json.dumps(tone), succeeds=False)
    exported = directory / "Portable Tone.json"
    run(engine, "export-tone-preset", database, "warm vocal", exported)
    imported = run(engine, "import-tone-presets", directory / "Imported.sqlite3", exported)
    assert imported == saved
    run(engine, "export-tone-preset", database, "warm vocal", exported, succeeds=False)
    assert run(engine, "delete-tone-preset", database, "Warm Vocal") == {"presets": []}

    def preset(action, kind="profile", succeeds=True, **extra):
        return run(engine, "legacy-presets", database, "--settings",
                   json.dumps({"action": action, "kind": kind, **extra}), succeeds=succeeds)

    built_in = next(item for item in preset("list")["items"] if item["origin"] == "builtin")
    name = built_in["name"]
    preset("delete", name=name, succeeds=False)
    preset("duplicate", name=name, new_name="QA Profile")
    document = json.loads(preset("read", name="qa-profile")["document"])
    document["lufs"] = -19
    preset("save", name="qa-profile", document=json.dumps(document))
    preset("move", name="qa-profile")
    assert preset("read", name="qa-profile")["origin"] == "user"
    output = directory / "Profile.json"
    preset("export", name="qa-profile", path=str(output))
    assert json.loads(output.read_text())["lufs"] == -19
    preset("import", name="QA Imported", path=str(output))
    preset("import", name="QA Imported", path=str(output), succeeds=False)
    preset("delete", name="qa-imported")
    preset("generate", kind="voicing", name="Reference voicing", path=str(first))
    voicing = json.loads(preset("read", kind="voicing", name="reference-voicing")["document"])
    assert voicing["chain"]["eq"] and voicing["meta"]["source_file"] == first.name, voicing
    assert preset("list", kind="noise")["items"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", type=Path, help="test a packaged renderer")
    arguments = parser.parse_args()
    source = Path(__file__).resolve().parents[1] / "native_wav_bridge.py"
    engine = [str(arguments.engine.resolve())] if arguments.engine else [sys.executable, str(source)]
    with tempfile.TemporaryDirectory(prefix="sonustemper-legacy-qa-") as work:
        root = Path(work).resolve()
        check(engine, root)
        batch = root / "Master batch fixture"
        batch.mkdir()
        check_master_batch(engine, batch)
    print("Native Compare, conversions, batch mastering, MP3 tagging/ZIP, and preset management passed.")


if __name__ == "__main__":
    main()
