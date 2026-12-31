"""Local native entry points for legacy audio comparison and conversion."""

import json
import math
import os
from pathlib import Path
import shutil
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile


FORMATS = {".wav", ".mp3", ".m4a", ".aac", ".ogg", ".flac"}
SAMPLE_RATES = {32000, 44100, 48000, 88200, 96000, 176400, 192000}


def audio_file(path: Path) -> Path:
    source = path.resolve(strict=True)
    if not source.is_file():
        raise ValueError("Choose a readable audio file")
    return source


def compare_files(first: Path, second: Path, images: Path | None = None) -> dict:
    from sonustemper.album_workflow import _stamp
    from sonustemper.compare_analysis import analysis_overlay_data
    from sonustemper.master_pack import measure_astats_overall, measure_loudness
    from sonustemper.native_album_tools import audio_info, spectrogram
    from sonustemper.tools import resolve_tool

    first, second = audio_file(first), audio_file(second)

    def measure(source):
        stamp = _stamp(source)
        loudness = measure_loudness(source)
        stats = measure_astats_overall(source)
        if _stamp(source) != stamp:
            raise ValueError("Audio changed during comparison")
        if loudness.get("I") is None or loudness.get("TP") is None:
            raise ValueError(f"Could not measure loudness for {source.name}")
        return {"lufs": loudness["I"], "true_peak": loudness["TP"], "lra": loudness.get("LRA"),
                **{name: stats.get(name) for name in ("peak_level", "rms_level", "dynamic_range",
                                                     "noise_floor", "crest_factor")}}

    result = {
        "first": measure(first),
        "second": measure(second),
        "analysis": analysis_overlay_data(
            first, second, source_duration=audio_info(first)["duration_s"],
            processed_duration=audio_info(second)["duration_s"], ffmpeg=resolve_tool("ffmpeg"),
        ),
    }
    if images is not None:
        images.mkdir(mode=0o700)
        try:
            result["images"] = {
                name: spectrogram(path, images / f"{name}.png", "log", None, None, 0, 24000,
                                  1200, 120, all_audio=True)["image"]
                for name, path in (("first", first), ("second", second))
            }
        except (OSError, RuntimeError, ValueError):
            shutil.rmtree(images)
            raise
    return result


def conversion_settings(payload: str | None, suffix: str) -> dict:
    if suffix not in FORMATS:
        raise ValueError("Choose WAV, MP3, AAC, OGG or FLAC")
    values = json.loads(payload) if payload is not None else {}
    if not isinstance(values, dict):
        raise ValueError("Conversion settings must be a JSON object")
    defaults = {
        ".wav": {"sample_rate": None, "bit_depth": 24},
        ".mp3": {"bitrate": 320, "vbr": ""},
        ".m4a": {"bitrate": 256},
        ".aac": {"bitrate": 256},
        ".ogg": {"quality": 5.0},
        ".flac": {"compression": 5, "sample_rate": None, "bit_depth": None},
    }[suffix]
    if values.keys() - defaults.keys():
        raise ValueError("This output format does not support all selected settings")
    settings = {**defaults, **values}
    rate, depth = settings.get("sample_rate"), settings.get("bit_depth")
    if rate is not None and (type(rate) is not int or rate not in SAMPLE_RATES):
        raise ValueError("Choose a supported sample rate")
    depths = (16, 24, 32) if suffix == ".wav" else (16, 24)
    if depth is not None and (type(depth) is not int or depth not in depths):
        raise ValueError("Choose a supported bit depth")
    if suffix == ".wav" and depth is None:
        raise ValueError("Choose a WAV bit depth")
    if "bitrate" in settings and (type(settings["bitrate"]) is not int or
                                  not 64 <= settings["bitrate"] <= 320):
        raise ValueError("Choose a bitrate between 64 and 320 kbps")
    if "vbr" in settings and settings["vbr"] not in ("", "v0", "v2"):
        raise ValueError("Choose CBR, V0 or V2")
    if "quality" in settings and (type(settings["quality"]) not in (int, float) or
                                   not math.isfinite(settings["quality"]) or
                                   not -1 <= settings["quality"] <= 10):
        raise ValueError("Choose an OGG quality from -1 to 10")
    if "compression" in settings and (type(settings["compression"]) is not int or
                                       not 0 <= settings["compression"] <= 8):
        raise ValueError("Choose a FLAC compression level from 0 to 8")
    return settings


def convert_file(source: Path, output: Path, payload: str | None) -> dict:
    from sonustemper import master_pack
    from sonustemper.album_workflow import digest, ffmpeg

    source = audio_file(source)
    destination = output.parent.resolve(strict=True) / output.name
    suffix = destination.suffix.lower()
    settings = conversion_settings(payload, suffix)
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"Will not replace {destination.name}")
    with tempfile.TemporaryDirectory(prefix=".sonustemper-convert-", dir=destination.parent) as work:
        staged = Path(work) / f"Audio{suffix}"
        if suffix == ".wav":
            options = ["-c:a", f"pcm_s{settings['bit_depth']}le"]
            if sample_rate := settings["sample_rate"]:
                options.extend(["-ar", str(sample_rate)])
            ffmpeg(source, staged, *options)
        elif suffix == ".mp3":
            master_pack.make_mp3(source, staged, settings["bitrate"], settings["vbr"])
        elif suffix in (".m4a", ".aac"):
            master_pack.make_aac(source, staged, settings["bitrate"])
        elif suffix == ".ogg":
            master_pack.make_ogg(source, staged, settings["quality"])
        else:
            master_pack.make_flac(source, staged, settings["compression"],
                                  settings["sample_rate"], settings["bit_depth"])
        checksum = digest(staged)
        os.link(staged, destination)
    return {"exported_path": str(destination), "sha256": checksum}


def convert_batch(output: Path, payload: str) -> dict:
    request = json.loads(payload)
    if not isinstance(request, dict) or request.keys() != {"sources", "formats"}:
        raise ValueError("Choose audio files and output formats")
    paths, formats = request["sources"], request["formats"]
    if not isinstance(paths, list) or not 1 <= len(paths) <= 100 or not all(isinstance(path, str) for path in paths):
        raise ValueError("Choose between 1 and 100 audio files")
    if not isinstance(formats, dict) or not formats or any(f".{name}" not in FORMATS for name in formats):
        raise ValueError("Choose at least one supported output format")
    settings = {suffix: json.dumps(conversion_settings(json.dumps(options), f".{suffix}"))
                for suffix, options in formats.items()}
    sources = [audio_file(Path(path)) for path in paths]
    plan = [(source, f"{source.stem}.{suffix}", config)
            for source in sources for suffix, config in settings.items()]
    if len({name.casefold() for _, name, _ in plan}) != len(plan):
        raise ValueError("Choose source files that produce distinct output names")
    destination = output.parent.resolve(strict=True) / output.name
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"Will not replace {destination.name}")

    with tempfile.TemporaryDirectory(prefix=".sonustemper-batch-", dir=destination.parent) as work:
        prepared = Path(work)
        for source, name, config in plan:
            convert_file(source, prepared / name, config)
        destination.mkdir(mode=0o700)
        files = []
        try:
            for _, name, _ in plan:
                target = destination / name
                os.link(prepared / name, target)
                files.append(target)
        except OSError:
            for target in reversed(files):
                target.unlink(missing_ok=True)
            destination.rmdir()
            raise
    return {"files": [str(path) for path in files]}


TAG_FIELDS = {"title", "artist", "album", "album_artist", "track", "disc", "year", "genre", "comment"}


def mp3_file(path: Path) -> Path:
    from mutagen import MutagenError
    from mutagen.mp3 import MP3

    source = audio_file(path)
    if source.suffix.lower() != ".mp3":
        raise ValueError("Choose an MP3 file")
    try:
        MP3(source)
    except MutagenError as error:
        raise ValueError(f"Could not read MP3 audio: {source.name}") from error
    return source


def tagger_workspace(folder: Path):
    from sonustemper.tagger import TaggerService

    return TaggerService(folder / "library", folder / "inputs", folder / "work")


def read_mp3_tags(path: Path) -> dict:
    source = mp3_file(path)
    with tempfile.TemporaryDirectory(prefix="sonustemper-read-tags-") as work:
        return tagger_workspace(Path(work)).read_tags(source)


def tag_fields(value) -> dict:
    if (not isinstance(value, dict) or value.keys() - TAG_FIELDS or
            any(item is not None and (not isinstance(item, str) or len(item) > 512)
                for item in value.values())):
        raise ValueError("Choose supported text tags of up to 512 characters")
    return value


def export_tagged_files(output: Path, payload: str) -> dict:
    from fastapi import HTTPException

    request = json.loads(payload)
    if (not isinstance(request, dict) or request.keys() -
            {"files", "shared", "artwork_mode", "artwork_path"}):
        raise ValueError("Choose a valid tag export request")
    entries = request.get("files")
    if not isinstance(entries, list) or not 1 <= len(entries) <= 200:
        raise ValueError("Choose between 1 and 200 MP3 files")
    shared = tag_fields(request.get("shared", {}))
    sources = []
    for entry in entries:
        if not isinstance(entry, dict) or entry.keys() - {"path", "tags"} or not isinstance(entry.get("path"), str):
            raise ValueError("Choose a valid MP3 path and tag values")
        sources.append((mp3_file(Path(entry["path"])), shared | tag_fields(entry.get("tags", {}))))
    if len({path.name.casefold() for path, _ in sources}) != len(sources):
        raise ValueError("Choose MP3 files with distinct names")

    artwork_mode = request.get("artwork_mode", "keep")
    artwork = None
    if artwork_mode not in ("keep", "apply", "clear"):
        raise ValueError("Choose Keep, Set or Clear artwork")
    if artwork_mode == "apply":
        artwork_path = request.get("artwork_path")
        if not isinstance(artwork_path, str):
            raise ValueError("Choose an artwork file")
        art = audio_file(Path(artwork_path))
        with art.open("rb") as picture:
            artwork = picture.read(30 * 1024 * 1024 + 1)
        if len(artwork) > 30 * 1024 * 1024 or not (artwork.startswith(b"\x89PNG\r\n\x1a\n") or
                                                  artwork.startswith(b"\xff\xd8\xff")):
            raise ValueError("Choose PNG or JPEG artwork of up to 30 MB")

    destination = output.parent.resolve(strict=True) / output.name
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"Will not replace {destination.name}")
    output_type = destination.suffix.lower()
    if output_type == ".mp3" and len(sources) != 1:
        raise ValueError("Choose a new folder or ZIP for multiple MP3s")
    if output_type not in (".mp3", ".zip", ""):
        raise ValueError("Choose a new .mp3 file, .zip archive, or folder without an extension")

    with tempfile.TemporaryDirectory(prefix=".sonustemper-tags-", dir=destination.parent) as work:
        folder = Path(work)
        service = tagger_workspace(folder)
        prepared = []
        for source, tags in sources:
            staged = service.tag_in_dir / source.name
            shutil.copyfile(source, staged)
            try:
                for key in ("track", "disc"):
                    if key in tags:
                        service._validate_trackdisc(tags[key], key)
                service.write_tags(staged, tags)
                if artwork_mode != "keep":
                    identity = service.find_id_by_path(f"mp3-temp/{source.name}")
                    if artwork is None:
                        service.clear_artwork(identity)
                    else:
                        service.set_artwork(identity, artwork, None)
            except HTTPException as error:
                raise ValueError(str(error.detail)) from error
            prepared.append(staged)

        if output_type == ".zip":
            archive = folder / "Tagged.zip"
            with ZipFile(archive, "w", compression=ZIP_DEFLATED) as package:
                for staged in prepared:
                    package.write(staged, staged.name)
            os.link(archive, destination)
            files = [destination]
        elif output_type == ".mp3":
            os.link(prepared[0], destination)
            files = [destination]
        else:
            destination.mkdir(mode=0o700)
            files = []
            try:
                for staged in prepared:
                    target = destination / staged.name
                    os.link(staged, target)
                    files.append(target)
            except OSError:
                for target in reversed(files):
                    target.unlink(missing_ok=True)
                destination.rmdir()
                raise
    return {"files": [str(path) for path in files]}
