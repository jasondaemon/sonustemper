#!/usr/bin/env python3
"""Exercise standalone mastering with synthetic files and disposable outputs."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]


def run(engine, *arguments, succeeds=True):
    result = subprocess.run([*engine, *map(str, arguments)], capture_output=True, text=True)
    if succeeds:
        assert result.returncode == 0, result.stderr
        return json.loads(result.stdout)
    assert result.returncode != 0, result.stdout
    return result.stderr


def tone(path, frequency, amplitude):
    subprocess.run([
        "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi",
        "-i", f"aevalsrc={amplitude}*sin(2*PI*{frequency}*t):s=48000:d=4",
        "-ac", "2", str(path),
    ], check=True)


def measured(path):
    process = subprocess.run([
        "ffmpeg", "-hide_banner", "-nostats", "-i", str(path),
        "-af", "loudnorm=print_format=json", "-f", "null", "-",
    ], capture_output=True, text=True, check=True)
    analysis = json.loads(re.findall(r"\{[^{}]+\}", process.stderr)[-1])
    return float(analysis["input_i"]), float(analysis["input_tp"])


def digest(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def check(engine, workspace):
    first = workspace / "01 Source.wav"
    second = workspace / "02 Source.flac"
    tone(first, 440, 0.04)
    tone(second, 660, 0.13)
    inputs = {path.resolve(): digest(path) for path in (first, second)}
    output = workspace / "Mastered"
    database = workspace / "private" / "Studio.sqlite3"
    formats = {
        "wav": {"bit_depth": 16, "sample_rate": 44_100},
        "mp3": {"vbr": "v2"},
        "m4a": {"bitrate": 192},
        "aac": {"bitrate": 192},
        "ogg": {"quality": 4},
        "flac": {"compression": 4},
    }
    request = {"sources": [str(first), str(second)], "formats": formats,
               "preset": "builtin/warm-glue", "lufs": -18, "peak": -1}
    job = run(engine, "master-batch", output, database, "--settings", json.dumps(request))
    assert job["status"] == "complete" and Path(job["destination"]) == output.resolve()
    assert len(job["tracks"]) == 2 and len(list(output.iterdir())) == len(formats) * 2
    assert abs(job["tracks"][0]["original"]["lufs"] - job["tracks"][1]["original"]["lufs"]) > 8
    for track in job["tracks"]:
        source = Path(track["source"])
        assert track["source_sha256"] == inputs[source] == digest(source)
        assert {item["format"] for item in track["renditions"]} == formats.keys()
        for rendition in track["renditions"]:
            path = Path(rendition["path"])
            assert path.parent == output.resolve() and digest(path) == rendition["sha256"]
            inspected = subprocess.run([
                "ffprobe", "-v", "error", "-select_streams", "a:0", "-show_streams",
                "-of", "json", str(path),
            ], capture_output=True, text=True, check=True)
            stream, = json.loads(inspected.stdout)["streams"]
            if rendition["format"] == "wav":
                assert stream["codec_name"] == "pcm_s16le" and int(stream["sample_rate"]) == 44_100
                lufs, peak = measured(path)
                assert abs(lufs + 18) < 0.3 and peak <= -0.9, (lufs, peak)
                assert rendition["metrics"] == track["mastered"]
    assert run(engine, "master-history", database)["jobs"] == [job]

    original_outputs = {path: digest(path) for path in output.iterdir()}
    rejected = run(engine, "master-batch", output, database, "--settings", json.dumps(request), succeeds=False)
    assert "Will not replace" in rejected
    assert {path: digest(path) for path in output.iterdir()} == original_outputs

    broken = workspace / "corrupt.wav"
    broken.write_bytes(b"invalid waveform fixture")
    incomplete = workspace / "Incomplete"
    partial = {**request, "sources": [str(first), str(broken)], "formats": {"wav": {}}}
    run(engine, "master-batch", incomplete, database, "--settings", json.dumps(partial), succeeds=False)
    assert not incomplete.exists()
    assert run(engine, "master-history", database)["jobs"] == [job]
    assert {path: digest(path) for path in inputs} == inputs

    with sqlite3.connect(database) as connection:
        connection.execute("UPDATE native_master_batches SET receipt=? WHERE id=?",
                           (json.dumps({**job, "status": "publishing"}), job["id"]))
    assert run(engine, "master-history", database)["jobs"] == [job]
    print("Native batch mastering passed: independent loudness, six formats, hashes, no overwrite and receipt recovery.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", type=Path, help="Run the packaged renderer")
    args = parser.parse_args()
    engine = [str(args.engine.resolve())] if args.engine else [sys.executable, str(ROOT / "native_wav_bridge.py")]
    with tempfile.TemporaryDirectory(prefix="sonustemper-native-master-check-") as directory:
        check(engine, Path(directory).resolve())


if __name__ == "__main__":
    main()
