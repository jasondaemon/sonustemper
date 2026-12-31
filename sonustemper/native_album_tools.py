"""Native process entry points for Album Studio inspection and auditions."""

import json
from pathlib import Path
import subprocess
import tempfile

from sonustemper import album_cleanup, album_workflow, spectral_cleanup
from sonustemper.album_render_filters import noise_filter_chain
from sonustemper.native_render_settings import resolve_settings, track_processing
from sonustemper.tools import resolve_tool


AUDITIONS = ("cleanup", "tone", "eq", "noise", "noise-solo", "noise-filtered", "noise-passage", "repair", "repair-batch")


def audio_source(source):
    source = source.resolve(strict=True)
    if source.suffix.lower() != ".wav" or not source.is_file():
        raise ValueError("Select a readable WAV")
    return source


def audio_info(source):
    result = subprocess.run([resolve_tool("ffprobe"), "-v", "error", "-print_format", "json",
                             "-show_format", "-show_streams", str(source)],
                            capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise ValueError("Could not read the WAV sample rate and duration")
    info = json.loads(result.stdout)
    audio = next((stream for stream in info.get("streams", []) if stream.get("codec_type") == "audio"), {})
    try:
        duration = float(info.get("format", {}).get("duration", 0))
        rate = int(audio.get("sample_rate", 0))
        channels = int(audio.get("channels", 0))
    except (TypeError, ValueError):
        raise ValueError("Could not read the WAV sample rate and duration") from None
    if rate <= 0 or not 0 < duration < float("inf") or channels <= 0:
        raise ValueError("Could not read the WAV sample rate and duration")
    return {"duration_s": duration, "sample_rate": rate, "channels": channels}


def analyze(source):
    source = audio_source(source)
    info = audio_info(source)
    analysis = album_cleanup.analyze(source, info["sample_rate"], info["duration_s"])
    return {**info, **analysis, "noise_regions": [item for item in analysis["findings"] if "method" in item]}


def noise_matches(source, start, end):
    if not 0 <= start < end <= 36000 or not 0.3 <= end - start <= 10:
        raise ValueError("Select 0.3 to 10 seconds of steady fuzz to search for")
    return {"findings": spectral_cleanup.detect(audio_source(source), (start, end))}


def spectrogram(source, output, mode, start, end, low, high, width, dynamic_range, *, all_audio=False):
    source = source.resolve(strict=True) if all_audio else audio_source(source)
    if not source.is_file():
        raise ValueError("Choose a readable audio file")
    output = output.parent.resolve(strict=True) / output.name
    if output.suffix.lower() != ".png":
        raise ValueError("Choose a PNG spectrogram path")
    if output.exists() or output.is_symlink():
        raise FileExistsError(f"Will not replace {output.name}")
    if not 40 <= dynamic_range <= 160 or width not in (1200, 2400, 4800, 8192):
        raise ValueError("Unsupported spectrogram width or dynamic range")
    clip = []
    if start is not None or end is not None:
        if start is None or end is None or not 0 <= start < end <= 36000 or end - start < 0.009:
            raise ValueError("Choose a valid spectrogram passage")
        if not 0 <= low < high <= 24000 or high - low < 100:
            raise ValueError("Choose a valid spectrogram frequency range")
        width, height, mode = 720, 192, "lin"
        clip = ["-ss", f"{start:.3f}", "-t", f"{end - start:.3f}"]
    else:
        height = 384
    bounds = ":fscale=log:start=20:stop=20000" if mode == "log" else ":fscale=lin"
    if clip and (low, high) != (0, 24000):
        bounds += f":start={low}:stop={high}"
    filters = (f"aresample=48000,showspectrumpic=s={width}x{height}:mode=combined:"
               f"scale={mode}:legend=disabled:color=viridis:drange={dynamic_range}{bounds}")
    with tempfile.TemporaryDirectory(prefix=".spectrogram-", dir=output.parent) as folder:
        candidate = Path(folder) / "image.png"
        result = subprocess.run([resolve_tool("ffmpeg"), "-nostdin", "-v", "error", *clip, "-i", str(source),
                                 "-lavfi", filters, "-frames:v", "1", str(candidate)],
                                capture_output=True, text=True, timeout=120)
        if result.returncode or not candidate.is_file():
            raise RuntimeError(result.stderr.strip()[-600:] or "Could not create the spectrogram")
        output.hardlink_to(candidate)
    return {"image": str(output), "width": width, "height": height}


def audition(source, directory, mode, request, ids, cursor):
    source = audio_source(source)
    request = track_processing(request, source.name)
    data = resolve_settings(request, "raw")
    if data["repair_chain"] is None and mode not in ("noise", "noise-solo", "noise-filtered", "noise-passage"):
        raise ValueError("Enable the repair-before-EQ chain to audition this stage")
    directory.mkdir(mode=0o700, exist_ok=True)
    directory = directory.resolve(strict=True)
    if any(directory.iterdir()):
        raise ValueError("Choose a fresh, empty audition directory")
    if mode == "cleanup":
        output = directory / "cleanup.wav"
        album_workflow.render_cleanup_audio(source, output, data)
        return {"audio": str(output)}
    if mode == "noise-filtered":
        if not (data["noise_chain"] or data["spectral_noise"]):
            raise ValueError("Enable at least one noise selection first")
        output = directory / "filtered.wav"
        album_workflow.process_album_track(source, output, {
            "noise_chain": data["noise_chain"],
            "spectral_noise": data["spectral_noise"],
        })
        return {"audio": str(output)}

    def paths(*sides):
        return {side: str(directory / f"{side}.wav") for side in sides}

    if mode in ("tone", "eq"):
        on = resolve_settings({**request, "eq_bypass": False}, "raw") if mode == "eq" else data
        off = resolve_settings({**request, "eq_bypass": True}, "raw") if mode == "eq" else {
            "repair_chain": {**on["repair_chain"], "tone": ""},
        }
        if on["repair_chain"]["tone"] == off["repair_chain"]["tone"]:
            raise ValueError("Enable tone or an EQ band before comparing")
        levels = album_workflow.compare_tone(source, off, on, directory, match_stereo=mode == "tone")
        return {**levels, **paths("before", "after")}

    if mode in ("noise", "noise-solo", "noise-passage"):
        if len(ids) != 1:
            raise ValueError("Choose one noise selection")
        selected = next((item for item in request["noise_selections"] if item["id"] == ids[0] and item["enabled"]), None)
        if not selected:
            raise ValueError("Enable this noise selection before auditioning it")
        if mode == "noise-passage":
            return preview_noise_passage(source, directory, request, selected)
        if mode == "noise-solo":
            output = directory / "noise.wav"
            album_workflow.process_track(source, output, "", noise_filter_chain({**selected, "mode": "solo"}))
            return {"audio": str(output)}
        request = {**request, "noise_enabled": True}
        without = resolve_settings({**request, "noise_selections": [item for item in request["noise_selections"]
                                                                     if item["id"] != selected["id"]]}, "raw")
        album_workflow.compare_noise(source, without, resolve_settings(request, "raw"), directory)
        return paths("before", "after", "removed")

    fixes = {fix["id"]: fix for fix in data["repair_chain"]["fixes"]}
    if not ids or any(repair not in fixes for repair in ids):
        raise ValueError("Enable a repair before auditioning it")
    if mode == "repair-batch":
        album_workflow.compare_song_repairs(source, data, set(ids), directory)
        return paths("before", "after")
    if len(ids) != 1 or not 0 <= cursor <= 36000:
        raise ValueError("Choose one repair and a valid playhead")
    fix = fixes[ids[0]]
    duration = audio_info(source)["duration_s"]
    if fix["start"] >= duration:
        raise ValueError("The repair starts beyond the end of the track")
    if fix["end"] is not None and not fix["start"] <= cursor < fix["end"]:
        cursor = fix["start"]
    start = max(0, min(duration, cursor) - 1)
    before, after = album_workflow.compare_repair(source, data, fix["id"], start, min(9, duration - start))
    (directory / "before.wav").write_bytes(before)
    (directory / "after.wav").write_bytes(after)
    return {**paths("before", "after"), "start": start}


def preview_noise_passage(source, directory, request, selected):
    """Preview a bounded draft excerpt without rendering or updating the album."""
    if selected["apply_scope"] != "selection":
        raise ValueError("Choose a time and frequency region for passage preview")
    start = selected["t0_sec"]
    end = min(selected["t1_sec"], start + 12, audio_info(source)["duration_s"])
    if end - start < 0.01:
        raise ValueError("The selection is outside the track")
    local = {**selected, "t0_sec": 0, "t1_sec": end - start}
    wet = resolve_settings({**request, "noise_enabled": True, "noise_selections": [local]}, "raw")
    solo = directory / "solo.wav"
    with tempfile.TemporaryDirectory(prefix=".passage-", dir=directory) as scratch:
        clip = Path(scratch) / source.name
        subprocess.run([
            resolve_tool("ffmpeg"), "-nostdin", "-v", "error", "-ss", f"{start:.9f}",
            "-i", str(source), "-t", f"{end - start:.9f}", "-map", "0:a:0",
            "-map_metadata", "-1", "-c:a", "pcm_f32le", str(clip),
        ], check=True, capture_output=True, timeout=30)
        album_workflow.process_album_track(clip, directory / "after.wav", {
            "noise_chain": wet["noise_chain"], "spectral_noise": wet["spectral_noise"],
        })
        solo_options = {**local, "mode": "solo", "apply_scope": "global",
                        "hp_hz": 0, "lp_hz": 0, "afftdn_strength": 0}
        album_workflow.process_track(clip, solo, "", noise_filter_chain(solo_options))
        clip.rename(directory / "before.wav")
    return {"start": start, "audio": str(solo),
            **{side: str(directory / f"{side}.wav") for side in ("before", "after")}}
