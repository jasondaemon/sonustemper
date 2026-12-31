"""Generate disposable full-length stereo songs for native Studio profiling."""

import argparse
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="new library folder")
    parser.add_argument("--ffmpeg", default="ffmpeg", help="FFmpeg executable")
    args = parser.parse_args()
    root = args.root.resolve()
    root.mkdir()
    raw = root / "Fixture Artist" / "Interaction QA" / "00 - raw"
    raw.mkdir(parents=True)
    tone = "0.12*sin(2*PI*440*t)+0.08*sin(2*PI*1000*t)"
    noise = "between(t,30,60)*0.1*sin(2*PI*4200*t)"
    for filename, seconds, level in (("01. Quiet.wav", 180, 0.45), ("02. Peaky.wav", 240, 1.0)):
        left = f"{level}*({tone})+{noise}+between(t,90,90.005)*0.65"
        right = f"{level}*0.4*({tone})+0.25*({noise})"
        expression = f"aevalsrc=exprs='{left}|{right}':s=48000:d={seconds}:c=stereo"
        subprocess.run([args.ffmpeg, "-nostdin", "-v", "error", "-f", "lavfi", "-i", expression,
                        "-c:a", "pcm_s24le", "-n", str(raw / filename)], check=True)
    print(root)


if __name__ == "__main__":
    main()
