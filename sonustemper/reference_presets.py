"""Legacy profile and voicing documents derived from reference metrics."""

from datetime import datetime


def build_profile_from_reference(metrics: dict, name: str, source_file: str | None = None) -> dict:
    target_lufs = metrics.get("I")
    if target_lufs is None:
        target_lufs = -14.0
    tp = metrics.get("TP")
    if tp is None:
        tp = -1.0
    return {
        "name": name,
        "lufs": float(target_lufs),
        "tpp": float(tp),
        "category": "Generated",
        "order": 999,
        "meta": {
            "title": name,
            "kind": "profile",
            "source_file": source_file,
            "source": "generated",
            "created_at": datetime.utcnow().strftime("%Y-%m-%d %H:%M:%S UTC"),
        },
    }

def build_voicing_from_reference(metrics: dict, name: str, source_file: str | None = None) -> dict:
    eq = []
    crest = metrics.get("crest_factor")
    if crest is not None and crest < 10:
        eq.append({"type": "peaking", "freq_hz": 250, "gain_db": -1.5, "q": 1.0})
    eq.append({"type": "highshelf", "freq_hz": 9500, "gain_db": 1.0, "q": 0.8})
    return {
        "id": name,
        "meta": {
            "title": name,
            "kind": "voicing",
            "tags": ["Generated from reference audio."],
            "source_file": source_file,
            "source": "generated",
            "created_at": datetime.utcnow().strftime("%Y-%m-%d %H:%M:%S UTC"),
        },
        "chain": {
            "eq": eq,
            "dynamics": {
                "density": 0.4,
                "transient_focus": 0.5,
                "smoothness": 0.4,
            },
            "stereo": {"width": 1.0},
        },
    }
