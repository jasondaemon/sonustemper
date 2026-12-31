"""Shared FFmpeg filters for web and native album restoration."""

import math


BUILTIN_NOISE_FILTERS = [
    {
        "title": "Hum 60Hz + Harmonics",
        "noise": {
            "f_low": 55.0,
            "f_high": 70.0,
            "band_depth_db": -24.0,
            "afftdn_strength": 0.15,
            "hp_hz": None,
            "lp_hz": None,
            "mode": "remove",
        },
        "tags": ["Hum removal", "60Hz"],
    },
    {
        "title": "Hiss Reduction",
        "noise": {
            "f_low": 8000.0,
            "f_high": 16000.0,
            "band_depth_db": -14.0,
            "afftdn_strength": 0.45,
            "hp_hz": None,
            "lp_hz": 16000.0,
            "mode": "remove",
        },
        "tags": ["Hiss", "High-end noise"],
    },
    {
        "title": "Gentle Denoise",
        "noise": {
            "f_low": 200.0,
            "f_high": 12000.0,
            "band_depth_db": -10.0,
            "afftdn_strength": 0.25,
            "hp_hz": 70.0,
            "lp_hz": 16000.0,
            "mode": "remove",
        },
        "tags": ["Light cleanup"],
    },
    {
        "title": "Heavy Denoise",
        "noise": {
            "f_low": 200.0,
            "f_high": 14000.0,
            "band_depth_db": -18.0,
            "afftdn_strength": 0.65,
            "hp_hz": 70.0,
            "lp_hz": 15000.0,
            "mode": "remove",
        },
        "tags": ["Aggressive cleanup"],
    },
    {
        "title": "Rumble Removal",
        "noise": {
            "f_low": 20.0,
            "f_high": 80.0,
            "band_depth_db": -18.0,
            "afftdn_strength": 0.1,
            "hp_hz": 80.0,
            "lp_hz": None,
            "mode": "remove",
        },
        "tags": ["Low-end rumble"],
    },
]


AI_TOOL_IDS = {
    "ai_deglass",
    "ai_vocal_smooth",
    "ai_bass_tight",
    "ai_transient_soften",
    "ai_reverb_reduce",
    "ai_platform_safe",
}


def noise_filter_chain(payload: dict) -> tuple[str, bool]:
    mode = (payload.get("mode") or "remove").strip().lower()
    f_low = payload.get("f_low")
    f_high = payload.get("f_high")
    if not isinstance(f_low, (int, float)) or not isinstance(f_high, (int, float)):
        raise ValueError("missing_band")
    f_low = max(20.0, min(20000.0, float(f_low)))
    f_high = max(20.0, min(20000.0, float(f_high)))
    if f_high <= f_low:
        raise ValueError("invalid_band")
    filters: list[str] = []
    if mode == "solo":
        filters.append(f"highpass=f={f_low:g}")
        filters.append(f"lowpass=f={f_high:g}")
    else:
        center = (f_low + f_high) * 0.5
        bandwidth = max(f_high - f_low, 1.0)
        q_val = center / bandwidth
        q_val = max(0.3, min(10.0, q_val))
        depth = payload.get("band_depth_db")
        if not isinstance(depth, (int, float)):
            depth = -18.0
        depth = -abs(float(depth))
        filters.append(f"equalizer=f={center:g}:t=q:w={q_val:.3f}:g={depth:.1f}")
    hp = payload.get("hp_hz")
    if isinstance(hp, (int, float)) and hp > 0:
        hp = max(20.0, min(20000.0, float(hp)))
        filters.append(f"highpass=f={hp:g}")
    lp = payload.get("lp_hz")
    if isinstance(lp, (int, float)) and lp > 0:
        lp = max(20.0, min(20000.0, float(lp)))
        filters.append(f"lowpass=f={lp:g}")
    strength = payload.get("afftdn_strength")
    if isinstance(strength, (int, float)):
        strength = max(0.0, min(1.0, float(strength)))
        if strength > 0.01:
            nr = 24.0 * strength
            filters.append(f"afftdn=nr={nr:.2f}:nf=-25")
    chain = ",".join(filters)
    apply_scope = (payload.get("apply_scope") or "").strip().lower()
    apply_selection = bool(payload.get("apply_to_selection")) or apply_scope == "selection"
    t0 = payload.get("t0_sec") if payload.get("t0_sec") is not None else payload.get("start_sec")
    t1 = payload.get("t1_sec") if payload.get("t1_sec") is not None else payload.get("end_sec")
    if apply_selection and isinstance(t0, (int, float)) and isinstance(t1, (int, float)) and t1 > t0:
        t0 = float(t0)
        t1 = float(t1)
        fade = min(0.05, (t1 - t0) / 2)
        rise = f"(t-{t0:.9f})/{fade:.9f}"
        fall = f"({t1:.9f}-t)/{fade:.9f}"
        wet_expr = (
            f"clip(min({rise}\\,{fall})\\,0\\,1)"
        )
        if mode == "solo":
            graph = (
                f"[0:a]{chain}[wet];"
                f"[wet]volume='{wet_expr}':eval=frame[out]"
            )
            return graph, True
        dry_expr = f"1-{wet_expr}"
        graph = (
            f"[0:a]asplit=2[dry][wet];"
            f"[wet]{chain}[wetf];"
            f"[wetf]volume='{wet_expr}':eval=frame[wetv];"
            f"[dry]volume='{dry_expr}':eval=frame[dryv];"
            f"[dryv][wetv]amix=inputs=2:normalize=0[out]"
        )
        return graph, True
    return chain, False


def _ai_opt_bool(opts: dict, key: str, default: bool = False) -> bool:
    raw = opts.get(key)
    if isinstance(raw, bool):
        return raw
    if isinstance(raw, (int, float)):
        return bool(raw)
    if isinstance(raw, str):
        return raw.strip().lower() in {"1", "true", "yes", "on"}
    return default


def _ai_opt_float(opts: dict, key: str, default: float | None = None) -> float | None:
    raw = opts.get(key)
    if isinstance(raw, (int, float)):
        return float(raw)
    return default


def correction_filter(tool_id: str, value: float, options: dict | None) -> str:
    tool = (tool_id or "").strip().lower()
    if tool in {"original", "none", ""}:
        return ""
    if tool not in AI_TOOL_IDS:
        raise ValueError("invalid_tool")
    opts = options if isinstance(options, dict) else {}
    filters: list[str] = []
    try:
        value = float(value)
    except Exception:
        value = 0.0

    if tool == "ai_deglass":
        shelf_freq = _ai_opt_float(opts, "shelf_hz", 11000.0) or 11000.0
        shelf_freq = max(6000.0, min(18000.0, shelf_freq))
        filters.append(f"treble=g={value:.2f}:f={shelf_freq:.0f}:w=0.7")
        if value <= -2.0:
            lp_hz = 20000.0 - ((min(6.0, abs(value)) - 2.0) / 4.0) * 6000.0
            lp_hz = max(14000.0, min(20000.0, lp_hz))
            filters.append(f"lowpass=f={lp_hz:.0f}")
        afftdn = _ai_opt_float(opts, "afftdn_strength")
        if afftdn is None and value < 0:
            afftdn = min(0.6, (abs(value) / 6.0) * 0.5)
        afftdn = max(0.0, min(1.0, afftdn or 0.0))
        if afftdn > 0.01 and value < 0:
            nr = 24.0 * afftdn
            filters.append(f"afftdn=nr={nr:.2f}:nf=-25")

    elif tool == "ai_vocal_smooth":
        center = _ai_opt_float(opts, "center_hz", 4500.0) or 4500.0
        center = max(2500.0, min(8000.0, center))
        filters.append(f"equalizer=f={center:.0f}:t=q:w=1.2:g={value:.2f}")
        if value <= -3.0:
            s_freq = _ai_opt_float(opts, "s_hz", 7500.0) or 7500.0
            s_freq = max(5500.0, min(11000.0, s_freq))
            depth = min(1.0, (abs(value) - 3.0) / 3.0)
            s_gain = -0.5 - (1.5 * depth)
            filters.append(f"equalizer=f={s_freq:.0f}:t=q:w=2.0:g={s_gain:.2f}")

    elif tool == "ai_bass_tight":
        mud_freq = _ai_opt_float(opts, "mud_hz", 220.0) or 220.0
        mud_freq = max(120.0, min(400.0, mud_freq))
        if value < 0:
            hp_hz = 30.0 + (abs(value) / 6.0) * 50.0
            hp_hz = max(30.0, min(80.0, hp_hz))
            filters.append(f"highpass=f={hp_hz:.0f}")
            mud_gain = -3.0 * (abs(value) / 6.0)
            filters.append(f"equalizer=f={mud_freq:.0f}:t=q:w=1.0:g={mud_gain:.2f}")
        elif value > 0:
            hp_hz = 25.0 + (value / 6.0) * 10.0
            filters.append(f"highpass=f={hp_hz:.0f}")
            punch_gain = 3.0 * (value / 6.0)
            filters.append(f"bass=g={punch_gain:.2f}:f=90:w=0.7")

    elif tool == "ai_transient_soften":
        if value < 0:
            depth = min(6.0, abs(value))
            presence_gain = -0.3 - (1.2 * (depth / 6.0))
            shelf_gain = -0.3 - (1.5 * (depth / 6.0))
            filters.append(f"equalizer=f=3200:t=q:w=1.0:g={presence_gain:.2f}")
            filters.append(f"treble=g={shelf_gain:.2f}:f=8000:w=0.7")
            ratio = 1.8 + (depth / 6.0) * 1.2
            threshold = -18.0 - (depth / 6.0) * 6.0
            filters.append(f"acompressor=threshold={threshold:.1f}dB:ratio={ratio:.2f}:attack=20:release=250:makeup=1")
        elif value > 0:
            lift = min(4.0, value)
            presence_gain = 1.5 * (lift / 4.0)
            filters.append(f"equalizer=f=3200:t=q:w=1.0:g={presence_gain:.2f}")

    elif tool == "ai_reverb_reduce":
        side_enabled = _ai_opt_bool(opts, "enable_side_reduction")
        mid_enabled = _ai_opt_bool(opts, "enable_mid_suppress")
        gate_enabled = _ai_opt_bool(opts, "enable_tail_gate")
        low_enabled = _ai_opt_bool(opts, "enable_low_cut")
        high_enabled = _ai_opt_bool(opts, "enable_high_cut")

        side_pct = _ai_opt_float(opts, "side_reduction_pct", 0.0) or 0.0
        side_pct = max(0.0, min(40.0, side_pct))
        if side_enabled and side_pct > 0.1:
            slev = 1.0 - (side_pct / 100.0)
            filters.append(f"stereotools=mlev=1.0:slev={slev:.3f}")

        mid_db = _ai_opt_float(opts, "mid_suppress_db", 0.0) or 0.0
        mid_db = max(-6.0, min(0.0, mid_db))
        mid_freq = _ai_opt_float(opts, "mid_freq_hz", 1800.0) or 1800.0
        mid_freq = max(800.0, min(3000.0, mid_freq))
        if mid_enabled and mid_db < -0.05:
            filters.append(f"equalizer=f={mid_freq:.0f}:t=q:w=0.8:g={mid_db:.2f}")

        if gate_enabled:
            threshold = _ai_opt_float(opts, "gate_threshold_db", -38.0) or -38.0
            threshold = max(-55.0, min(-25.0, threshold))
            ratio = _ai_opt_float(opts, "gate_ratio", 2.5) or 2.5
            ratio = max(1.5, min(4.0, ratio))
            filters.append(f"agate=threshold={threshold:.1f}dB:ratio={ratio:.2f}:attack=5:release=200")

        if low_enabled:
            low_cut = _ai_opt_float(opts, "low_cut_hz", 120.0) or 120.0
            low_cut = max(60.0, min(220.0, low_cut))
            filters.append(f"highpass=f={low_cut:.0f}")

        if high_enabled:
            high_cut = _ai_opt_float(opts, "high_cut_hz", 9500.0) or 9500.0
            high_cut = max(6000.0, min(14000.0, high_cut))
            filters.append(f"lowpass=f={high_cut:.0f}")

    elif tool == "ai_platform_safe":
        target_i = max(-18.0, min(-10.0, value))
        tp = -1.2
        if target_i > -12.0:
            tp = -1.0
        if target_i <= -16.0:
            tp = -1.4
        filters.append(f"loudnorm=I={target_i:.1f}:TP={tp:.1f}:LRA=11")
        limit = math.pow(10.0, tp / 20.0)
        limit = max(0.0625, min(1.0, limit))
        filters.append(f"alimiter=limit={limit:.3f}")

    return ",".join(filters)


def correction_chain(settings: dict | None) -> str:
    if not isinstance(settings, dict):
        settings = {}
    order = [
        "ai_reverb_reduce",
        "ai_bass_tight",
        "ai_vocal_smooth",
        "ai_deglass",
        "ai_transient_soften",
        "ai_platform_safe",
    ]
    chains: list[str] = []
    for tool_id in order:
        entry = settings.get(tool_id, {})
        if not isinstance(entry, dict):
            entry = {"value": entry}
        enabled = entry.get("enabled")
        if enabled is False:
            continue
        value = entry.get("value")
        if value is None:
            value = entry.get("strength")
            value = float(value) if isinstance(value, (int, float)) else 0.0
        if value == 0 and tool_id not in {"ai_platform_safe", "ai_reverb_reduce"}:
            continue
        options = entry.get("options") if isinstance(entry.get("options"), dict) else {}
        chain = correction_filter(tool_id, value, options)
        if chain:
            chains.append(chain)
    return ",".join(chains)


def voice_filters(voice_controls: dict) -> list[str]:
    voice_bypass = False
    if isinstance(voice_controls, dict):
        voice_bypass = bool(voice_controls.get("bypass"))
    def clamp(val, min_v, max_v):
        try:
            num = float(val)
        except Exception:
            return min_v
        return max(min_v, min(max_v, num))
    voice_filters = []
    if isinstance(voice_controls, dict) and not voice_bypass:
        deesser = voice_controls.get("deesser") if isinstance(voice_controls.get("deesser"), dict) else {}
        vocal = voice_controls.get("vocal_smooth") if isinstance(voice_controls.get("vocal_smooth"), dict) else {}
        deharsh = voice_controls.get("deharsh") if isinstance(voice_controls.get("deharsh"), dict) else {}
        if deesser.get("enabled"):
            freq = clamp(deesser.get("freq_hz"), 3000.0, 10000.0)
            amount = clamp(deesser.get("amount_db"), -12.0, 0.0)
            if amount < 0:
                voice_filters.append(f"equalizer=f={freq:g}:width_type=q:width=2.0:g={amount:g}")
        if vocal.get("enabled"):
            amount = clamp(vocal.get("amount_db"), -6.0, 0.0)
            if amount < 0:
                voice_filters.append(f"equalizer=f=4500:width_type=q:width=1.2:g={amount:g}")
        if deharsh.get("enabled"):
            freq = clamp(deharsh.get("freq_hz"), 1500.0, 6000.0)
            amount = clamp(deharsh.get("amount_db"), -6.0, 0.0)
            if amount < 0:
                voice_filters.append(f"equalizer=f={freq:g}:width_type=q:width=1.5:g={amount:g}")
    return voice_filters
