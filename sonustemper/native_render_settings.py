"""Translate native controls into the existing Album Studio render settings."""

import json
import math
import re

from sonustemper.album_render_filters import AI_TOOL_IDS, BUILTIN_NOISE_FILTERS, correction_chain, noise_filter_chain, voice_filters
from sonustemper.tools import bundle_root


DEFAULTS = {
    "cleanup": False,
    "preset": "none",
    "strength": 100,
    "width": None,
    "guardrails": True,
    "lufs": -16.0,
    "peak": -1.5,
    "balance": "album",
    "share_tone": False,
    "bands": None,
    "manual_bands": [],
    "eq_bypass": False,
    "voicing_enabled": True,
    "cleanup_enabled": True,
    "cleanup_version": 2,
    "noise_enabled": True,
    "repairs": [],
    "noise_selections": [],
    "noise": None,
    "voice_controls": {},
    "corrections": {},
    "track_overrides": {},
    "artist": "",
    "album_artist": "",
    "album": "",
    "year": None,
    "cover": "",
    "tags": {},
    "track_text": {},
}
PRESETS = ("none", "clean", "clarity", "punch", "warm", "wide")
TEXT_FIELDS = {"style", "negative", "prompt", "lyrics"}
TONE_FIELDS = {"preset", "strength", "width", "guardrails", "bands", "manual_bands", "eq_bypass", "voicing_enabled"}
TRACK_FIELDS = {
    "cleanup", "preset", "strength", "width", "guardrails", "bands", "manual_bands",
    "eq_bypass", "voicing_enabled", "cleanup_enabled", "cleanup_version", "noise_enabled", "repairs",
    "noise", "noise_selections", "voice_controls", "corrections",
}
BAND_TYPES = ("peaking", "peak", "bell", "lowshelf", "highshelf", "highpass", "lowpass", "notch", "bandreject", "bandpass")


def object_fields(value, keys, label):
    if not isinstance(value, dict):
        raise ValueError(f"{label} must be a JSON object")
    unknown = value.keys() - keys
    if unknown:
        raise ValueError(f"Unknown {label}: {', '.join(sorted(unknown))}")
    return value


def number(value, low, high, label):
    if type(value) not in (int, float) or not low <= value <= high:
        raise ValueError(f"{label} must be a number from {low} to {high}")
    return value


def text(value, limit, label):
    if not isinstance(value, str) or len(value) > limit or "\x00" in value:
        raise ValueError(f"{label} must be text up to {limit} characters")
    return value


def enabled(value, label):
    if type(value) is not bool:
        raise ValueError(f"{label} must be true or false")
    return value


def items(value, limit, label):
    if not isinstance(value, list) or len(value) > limit:
        raise ValueError(f"{label} must be a list of up to {limit} items")
    return value


def bands(value):
    normalized = []
    for item in items(value, 20, "EQ bands"):
        band = {"type": "peaking", "gain_db": 0, "q": 0.7, "enabled": True,
                **object_fields(item, {"type", "freq_hz", "gain_db", "q", "enabled"}, "EQ band fields")}
        if band["type"] not in BAND_TYPES:
            raise ValueError("Choose a supported EQ band type")
        number(band.get("freq_hz"), 20, 20000, "Band frequency")
        number(band["gain_db"], -24, 24, "Band gain")
        number(band["q"], 0.1, 20, "Band Q")
        enabled(band["enabled"], "Band enabled")
        normalized.append(band)
    return normalized


def distinct_id(value, ids, label):
    value = text(value, 64, label)
    if not value or value in ids:
        raise ValueError(f"{label} values must be nonempty and distinct")
    ids.add(value)


def repairs(value):
    normalized, ids = [], set()
    for item in items(value, 128, "Repairs"):
        fix = {"start": 0, "end": None, "enabled": True,
               **object_fields(item, {"id", "kind", "frequency", "amount", "start", "end", "enabled"}, "repair fields")}
        distinct_id(fix.get("id"), ids, "Repair ID")
        if fix.get("kind") not in ("rumble", "presence", "highs"):
            raise ValueError("Choose rumble, presence, or highs for a repair")
        number(fix.get("frequency"), 20, 18000, "Repair frequency")
        number(fix.get("amount"), 0, 12, "Repair amount")
        number(fix["start"], 0, 36000, "Repair start")
        enabled(fix["enabled"], "Repair enabled")
        if fix["end"] is None:
            if fix["start"] != 0:
                raise ValueError("A whole-track repair must start at zero")
        elif number(fix["end"], 0, 36000, "Repair end") - fix["start"] < 0.05:
            raise ValueError("A repair range must be at least 0.05 seconds")
        normalized.append(fix)
    return normalized


def noise_selections(value):
    defaults = {"enabled": True, "band_depth_db": 18, "afftdn_strength": 0, "hp_hz": 0, "lp_hz": 0,
                "apply_scope": "selection", "t0_sec": 0, "t1_sec": 0, "method": "legacy", "label": None}
    normalized, ids = [], set()
    for item in items(value, 24, "Noise selections"):
        selection = {**defaults, **object_fields(item, defaults.keys() | {"id", "f_low", "f_high"}, "noise selection fields")}
        distinct_id(selection.get("id"), ids, "Noise selection ID")
        enabled(selection["enabled"], "Noise selection enabled")
        low = number(selection.get("f_low"), 20, 20000, "Noise low frequency")
        high = number(selection.get("f_high"), 20, 20000, "Noise high frequency")
        if high <= low:
            raise ValueError("Noise high frequency must exceed low frequency")
        for key, maximum in (("band_depth_db", 30), ("afftdn_strength", 1), ("hp_hz", 20000), ("lp_hz", 20000),
                             ("t0_sec", 36000), ("t1_sec", 36000)):
            number(selection[key], 0, maximum, key)
        if selection["method"] not in ("legacy", "spectral", "profile") or selection["label"] not in (None, "quiet_fuzz", "narrow_tone"):
            raise ValueError("Choose a supported noise method or label")
        scope = selection["apply_scope"]
        if scope not in ("global", "selection") or (selection["method"] == "profile" and scope != "selection"):
            raise ValueError("A noise profile needs a selected time range")
        if scope == "selection" and selection["t1_sec"] - selection["t0_sec"] < 0.01:
            raise ValueError("A noise selection must be at least 0.01 seconds")
        normalized.append(selection)
    return normalized


def validate_voice(value):
    voice = object_fields(value, {"bypass", "deesser", "vocal_smooth", "deharsh"}, "voice control fields")
    if "bypass" in voice:
        enabled(voice["bypass"], "Voice bypass")
    for key, limits in (("deesser", (3000, 10000, -12)), ("vocal_smooth", (4500, 4500, -6)),
                        ("deharsh", (1500, 6000, -6))):
        if key not in voice:
            continue
        setting = object_fields(voice[key], {"enabled", "freq_hz", "amount_db"}, f"{key} fields")
        enabled(setting.get("enabled", False), key)
        number(setting.get("freq_hz", limits[0]), *limits[:2], key)
        number(setting.get("amount_db", 0), limits[2], 0, key)
    return voice


def validate_corrections(value):
    corrections = object_fields(value, AI_TOOL_IDS - {"ai_platform_safe"}, "correction filters")
    normalized = {}
    for key, entry in corrections.items():
        item = {"enabled": True, "value": 0, "options": {},
                **object_fields(entry, {"enabled", "value", "options"}, f"{key} fields")}
        enabled(item["enabled"], key)
        number(item["value"], -24, 100, key)
        if not isinstance(item["options"], dict) or any(
            type(option) not in (bool, float, int) or (type(option) is float and not math.isfinite(option))
            or (type(option) is int and abs(option) > 100000)
            for option in item["options"].values()
        ):
            raise ValueError(f"{key} options must be finite numbers or booleans")
        normalized[key] = item
    return normalized


def validate_processing(settings):
    for key in ("cleanup", "guardrails", "eq_bypass", "voicing_enabled", "cleanup_enabled", "noise_enabled"):
        if type(settings[key]) is not bool:
            raise ValueError(f"{key} must be true or false")
    if settings["preset"] not in PRESETS and (not isinstance(settings["preset"], str)
            or not re.fullmatch(r"(?:album-v1|builtin)/[A-Za-z0-9_-]+", settings["preset"])):
        raise ValueError("Choose a supported tone preset")
    if type(settings["strength"]) is not int or not 0 <= settings["strength"] <= 200:
        raise ValueError("strength must be an integer from 0 to 200")
    if type(settings["cleanup_version"]) is not int or settings["cleanup_version"] not in (1, 2):
        raise ValueError("Choose a supported cleanup chain version")
    if settings["width"] is not None:
        number(settings["width"], 0.5, 1.5, "Stereo width")
    if settings["bands"] is not None:
        settings["bands"] = bands(settings["bands"])
    settings["manual_bands"] = bands(settings["manual_bands"])
    settings["repairs"] = repairs(settings["repairs"])
    settings["noise_selections"] = noise_selections(settings["noise_selections"])
    if isinstance(settings["noise"], dict) and settings["noise"].get("id") == "legacy-noise":
        settings["noise"] = noise_selections([settings["noise"]])[0]
        if settings["noise"]["method"] != "legacy":
            raise ValueError("Choose legacy processing for legacy noise")
    elif settings["noise"] is not None:
        legacy = object_fields(settings["noise"], {"f_low", "f_high", "band_depth_db", "afftdn_strength",
                                                    "hp_hz", "lp_hz", "apply_scope", "apply_to_selection",
                                                    "t0_sec", "t1_sec", "start_sec", "end_sec"}, "legacy noise fields")
        enabled(legacy.get("apply_to_selection", False), "Legacy noise selection")
        settings["noise"] = noise_selections([{
            "id": "legacy-noise",
            **{key: value for key, value in legacy.items()
               if key not in ("apply_scope", "apply_to_selection", "start_sec", "end_sec")},
            "apply_scope": "selection" if legacy.get("apply_to_selection") else legacy.get("apply_scope", "global"),
            "t0_sec": legacy.get("t0_sec", legacy.get("start_sec", 0)),
            "t1_sec": legacy.get("t1_sec", legacy.get("end_sec", 0)),
        }])[0]
    settings["voice_controls"] = validate_voice(settings["voice_controls"])
    settings["corrections"] = validate_corrections(settings["corrections"])
    return settings


def track_map(value, label):
    if not isinstance(value, dict) or len(value) > 100:
        raise ValueError(f"{label} must map up to 100 track names to settings")
    for name in value:
        if not name.lower().endswith(".wav") or "/" in name or "\\" in name or "\x00" in name:
            raise ValueError(f"Invalid track name in {label}")
    return value.items()


def parse_settings(payload: str | None) -> dict:
    if payload is not None and len(payload) > 512_000:
        raise ValueError("Album settings are too large")
    changes = json.loads(payload) if payload is not None else {}
    settings = validate_processing({**DEFAULTS, **object_fields(changes, DEFAULTS.keys(), "render settings")})
    if settings["balance"] not in ("album", "track"):
        raise ValueError("Choose album or track loudness")
    enabled(settings["share_tone"], "Shared album tone")
    number(settings["lufs"], -70, -5, "Target loudness")
    number(settings["peak"], -9, 0, "True peak ceiling")
    for key in ("artist", "album_artist", "album", "cover"):
        text(settings[key], 200, key)
    year = settings["year"]
    if year is not None and (type(year) is not int or not 1 <= year <= 9999):
        raise ValueError("Year must be an integer from 1 to 9999")
    for label, keys, limit in (("tags", {"title", "number"}, 200), ("track_text", TEXT_FIELDS, 30000)):
        for _, fields in track_map(settings[label], label):
            for key, value in object_fields(fields, keys, label).items():
                text(value, limit, key)
    for _, fields in track_map(settings["track_overrides"], "track overrides"):
        validate_processing({**settings, **object_fields(fields, TRACK_FIELDS, "track override fields")})
    return settings


def resolve_settings(request: dict, stage: str) -> dict:
    from sonustemper import album_cleanup, master_pack

    name = request["preset"]
    strength = request["strength"]
    width = request["width"]
    curated = name != "none" and not name.startswith("builtin/")
    chain = {}
    if name != "none":
        folder = "album-voicings" if curated else "voicings"
        path = bundle_root() / "assets" / "presets" / folder / f"{name.split('/', 1)[-1]}.json"
        if not path.is_file():
            raise ValueError(f"Tone preset asset is unavailable: {name}")
        chain = json.loads(path.read_text(encoding="utf-8"))["chain"]
    if curated:
        # Match the curated EQ bypass and width interpolation in Album Studio.
        width = width if width is not None else chain.get("stereo", {}).get("width", 1)
        width = 1 + (width - 1) * strength / 100
        if round(width, 3) == 1:
            chain.pop("stereo", None)
            width = None
    if request["bands"] is not None:
        chain["eq"] = [band for band in request["bands"] if band["enabled"]]
    if request["eq_bypass"] or (curated and strength == 0):
        chain["eq"] = []
    mastering = master_pack._voicing_filters_from_json(
        {"chain": chain}, strength, width, True, request["guardrails"],
        max_strength_pct=200 if curated else 100,
    )
    manual = [] if request["eq_bypass"] else [master_pack._eq_filter_for_band(band, 1)
                                             for band in request["manual_bands"] if band["enabled"]]
    tone = ",".join(filter(None, [mastering if request["voicing_enabled"] else "", *manual]))
    fixes = request["repairs"] if request["cleanup_enabled"] else []
    if request["cleanup"] and request["cleanup_enabled"]:
        quick_fix = {"id": "native-rumble", "kind": "rumble", "frequency": 45.0,
                     "amount": 2.0, "start": 0.0, "end": None, "enabled": True}
        fixes = [quick_fix, *(fix for fix in fixes if fix["id"] != quick_fix["id"])]
    fixes = [{**fix, "filter": album_cleanup.repair_filter(fix)} for fix in fixes if fix["enabled"] and fix["amount"] > 0]
    modern = request["cleanup_version"] == 2
    corrections = {**request["corrections"]}
    if modern:
        corrections["ai_platform_safe"] = {"enabled": False}
    if modern and "ai_deglass" in corrections:
        deglass = corrections["ai_deglass"]
        corrections["ai_deglass"] = {**deglass, "options": {**deglass["options"], "afftdn_strength": 0}}
    correction = correction_chain(corrections) if request["cleanup_enabled"] else ""
    voice = voice_filters(request["voice_controls"])
    noise = [selection for selection in request["noise_selections"] if selection["enabled"] and request["noise_enabled"]]
    if request["noise_enabled"] and not request["noise_selections"] and request["noise"]:
        noise = [request["noise"]]
    return {
        "source": stage,
        "balance": request["balance"],
        "lufs": request["lufs"],
        "peak": request["peak"],
        "year": request["year"],
        "filters": ",".join(filter(None, [correction, *(voice if request["voicing_enabled"] else []), tone])),
        "repair_chain": {"global": ",".join(filter(None, [correction, *(voice if request["cleanup_enabled"] else [])])),
                         "fixes": fixes, "tone": tone} if modern else None,
        "noise_chain": album_cleanup.combine_noise_chains([noise_filter_chain(item) for item in noise if item["method"] == "legacy"]),
        "spectral_noise": [item for item in noise if item["method"] != "legacy"],
    }


def track_processing(request, name):
    override = request["track_overrides"].get(name, {})
    effective = {**request, **override}
    if request["share_tone"]:
        effective.update({field: request[field] for field in TONE_FIELDS})
    if "noise" in override and "noise_selections" not in override:
        effective["noise_selections"] = []
    return validate_processing(effective)


def render_settings(request, stage, tracks):
    data = resolve_settings(request, stage)
    for name in ("artist", "album_artist", "album", "cover", "tags"):
        data[name] = request[name]
    for key in ("track_overrides", "tags", "track_text"):
        if request[key].keys() - set(tracks):
            raise ValueError(f"{key} contains an unknown track")
    for source, target in (("filters", "track_filters"), ("repair_chain", "track_repairs"), ("noise_chain", "track_noise"),
                           ("spectral_noise", "track_spectral_noise")):
        data[target] = {}
    for name in request["track_overrides"]:
        resolved = resolve_settings(track_processing(request, name), stage)
        data["track_filters"][name] = resolved["filters"]
        data["track_repairs"][name] = resolved["repair_chain"]
        data["track_noise"][name] = resolved["noise_chain"]
        data["track_spectral_noise"][name] = resolved["spectral_noise"]
    return data


def catalog():
    root = bundle_root() / "assets" / "presets"
    presets = []
    for kind, folder in (("album-v1", "album-voicings"), ("builtin", "voicings")):
        for path in sorted((root / folder).glob("*.json")):
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data.get("chain"), dict):
                meta = data.get("meta", {})
                presets.append({"id": f"{kind}/{path.stem}", "title": meta.get("title", path.stem),
                                "description": meta.get("description", ""), "chain": data["chain"]})
    profiles = []
    for path in sorted((root / "profiles").glob("*.json")):
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data.get("lufs"), (float, int)) and isinstance(data.get("tpp"), (float, int)):
            profiles.append({"id": f"builtin/{path.stem}", "title": data.get("meta", {}).get("title", path.stem),
                             "category": data.get("category", ""), "lufs": data["lufs"], "peak": min(0, data["tpp"])})
    noise_presets = {}

    def add_noise_preset(identifier, title, noise):
        fields = {key: noise[key] for key in ("f_low", "f_high", "band_depth_db", "afftdn_strength", "hp_hz", "lp_hz")
                  if type(noise.get(key)) in (int, float)}
        if "band_depth_db" in fields:
            fields["band_depth_db"] = abs(fields["band_depth_db"])
        resolved = noise_selections([{"id": identifier, "apply_scope": "global", **fields}])[0]
        fields = {key: resolved[key] for key in ("f_low", "f_high", "band_depth_db", "afftdn_strength", "hp_hz", "lp_hz")}
        noise_presets[identifier] = {"id": f"builtin/{identifier}", "title": title, "noise": fields}

    for seed in BUILTIN_NOISE_FILTERS:
        title = seed["title"]
        identifier = re.sub(r"[^A-Za-z0-9._-]+", "_", title).strip("_")
        add_noise_preset(identifier, title, seed["noise"])
    for path in sorted((root / "noise_filters").glob("*.json")):
        try:
            asset = json.loads(path.read_text(encoding="utf-8"))
            add_noise_preset(path.stem, asset.get("meta", {}).get("title", path.stem), asset["noise"])
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            continue
    return {"presets": presets, "profiles": profiles,
            "noise_presets": sorted(noise_presets.values(), key=lambda item: item["title"].casefold())}
