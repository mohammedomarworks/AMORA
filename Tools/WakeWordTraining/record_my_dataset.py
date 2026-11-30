#!/usr/bin/env python3
"""Fast interactive MacBook microphone collector for AMORA Candidate-09 fine-tuning.

Records ~15 positive wake-word takes ("Amora" / "Hey Amora") and 30s of real
MacBook Air hard negatives (claps, desk knocks, keyboard typing, conversational
speech, room/fan noise) at 16 kHz mono PCM16 WAV directly into:
  Tools/WakeWordTraining/data/owner-finetune/

Uses macOS CoreAudio via `ffmpeg -f avfoundation` (no sounddevice required)
with automatic RMS/peak quality checks, retry support, and direct manifest
generation compatible with Candidate-09 fine-tuning in `train.py`.
"""

import argparse
import csv
import datetime as dt
import hashlib
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

import numpy as np
import soundfile as sf

SAMPLE_RATE = 16000
TOOLS_DIR = Path(__file__).resolve().parent
DEFAULT_OUT_DIR = TOOLS_DIR / "data" / "owner-finetune"

POSITIVE_PROMPTS = [
    ("amora", "Say 'Amora' clearly at normal speaking distance"),
    ("amora", "Say 'Amora' naturally as if sitting back from the Mac"),
    ("amora", "Say 'Amora' softly / quietly"),
    ("amora", "Say 'Amora' slightly faster"),
    ("amora", "Say 'Amora' with slight emphasis on '-MO-'"),
    ("amora", "Say 'Amora' firmly / loudly"),
    ("amora", "Say 'Amora' casually mid-breath"),
    ("amora", "Say 'Amora' clearly at ~0.5m"),
    ("hey amora", "Say 'Hey Amora' naturally"),
    ("hey amora", "Say 'Hey Amora' slightly faster"),
    ("hey amora", "Say 'Hey Amora' at arm's length (~0.7m)"),
    ("hey amora", "Say 'Hey Amora' softly"),
    ("hey amora", "Say 'Hey Amora' firmly"),
    ("hey amora", "Say 'Hey Amora, open...' -> just 'Hey Amora'"),
    ("amora", "Final 'Amora' in your everyday relaxed voice"),
]

NEGATIVE_PROMPTS = [
    (
        "hard_negative_transients",
        10.0,
        "10s TRANSIENTS: Clap near the mic, knock on desk, bump MacBook palm rest, cough/clear throat",
    ),
    (
        "hard_negative_speech_confusables",
        10.0,
        "10s CONFUSABLE SPEECH: Speak normal Bangla/English + 'armor, aurora, a more, tomorrow, alarm'",
    ),
    (
        "hard_negative_ambient_typing",
        10.0,
        "10s TYPING & AMBIENT: Type rapidly on keyboard + fan/room ambient background (do NOT say Amora)",
    ),
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def detect_avfoundation_audio_devices() -> list[tuple[str, str]]:
    """Return list of (index, name) tuples for macOS AVFoundation audio inputs."""
    proc = subprocess.run(
        ["ffmpeg", "-hide_banner", "-f", "avfoundation", "-list_devices", "true", "-i", ""],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    devices: list[tuple[str, str]] = []
    in_audio = False
    for line in (proc.stderr or "").splitlines():
        if "AVFoundation audio devices:" in line:
            in_audio = True
            continue
        if "AVFoundation video devices:" in line:
            in_audio = False
            continue
        if in_audio:
            m = re.search(r"\[(\d+)\]\s+(.+)$", line.strip())
            if m:
                devices.append((m.group(1), m.group(2).strip()))
    return devices


def record_clip_ffmpeg(out_path: Path, duration_s: float, device_index: str) -> None:
    """Record a single 16 kHz mono PCM16 WAV clip using macOS AVFoundation via ffmpeg."""
    out_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        "ffmpeg",
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-f",
        "avfoundation",
        "-i",
        f":{device_index}",
        "-t",
        f"{duration_s:.2f}",
        "-ac",
        "1",
        "-ar",
        str(SAMPLE_RATE),
        "-c:a",
        "pcm_s16le",
        "-y",
        str(out_path),
    ]
    subprocess.run(cmd, check=True)


def analyze_take(wav_path: Path, is_positive: bool) -> dict:
    """Compute RMS, peak, and estimated active speech onset in seconds."""
    audio, sr = sf.read(str(wav_path), dtype="float32")
    if audio.ndim > 1:
        audio = audio.mean(axis=1)
    if sr != SAMPLE_RATE:
        raise ValueError(f"Expected {SAMPLE_RATE} Hz WAV, got {sr} Hz: {wav_path}")

    rms = float(np.sqrt(np.mean(np.square(audio)))) if len(audio) else 0.0
    peak = float(np.max(np.abs(audio))) if len(audio) else 0.0

    # Estimate speech onset from 40ms subwindows (20ms hop) for positive alignment
    onset_sec = 0.0
    if is_positive and len(audio) >= 640:
        win = 640
        hop = 320
        sub_rms = np.array(
            [float(np.sqrt(np.mean(audio[o : o + win] ** 2))) for o in range(0, len(audio) - win + 1, hop)],
            dtype=np.float32,
        )
        noise_floor = float(np.percentile(sub_rms, 15)) if len(sub_rms) else 0.001
        thr = max(0.006, noise_floor * 3.0, float(np.max(sub_rms)) * 0.20)
        voiced = np.where(sub_rms >= thr)[0]
        if len(voiced) > 0:
            onset_sec = round(max(0.0, (int(voiced[0]) * hop) / float(SAMPLE_RATE) - 0.04), 3)

    return {
        "duration_s": round(len(audio) / float(SAMPLE_RATE), 3),
        "rms": rms,
        "peak": peak,
        "onset_sec": onset_sec,
    }


def _countdown(seconds: float = 0.8) -> None:
    steps = ["3...", "2...", "1...", "SPEAK!"]
    step_delay = max(0.15, seconds / 3.0)
    for idx, label in enumerate(steps):
        print(f"\r  {label:8s}", end="", flush=True)
        if idx < len(steps) - 1:
            time.sleep(step_delay)
    print()


def _record_with_retry(
    out_path: Path,
    duration_s: float,
    device_index: str,
    is_positive: bool,
    prompt_header: str,
    auto: bool,
) -> dict | None:
    while True:
        print(f"\n{prompt_header}")
        if not auto:
            resp = input("  Press ENTER to start (or type 's' to skip, 'q' to finish early): ").strip().lower()
            if resp == "q":
                return None
            if resp == "s":
                return {"skipped": True}
        _countdown(0.6 if auto else 0.75)
        print(f"  [RECORDING {duration_s:.1f}s ...]", flush=True)
        record_clip_ffmpeg(out_path, duration_s, device_index)
        stats = analyze_take(out_path, is_positive=is_positive)
        level_note = "OK"
        if stats["rms"] < 0.0015 and is_positive:
            level_note = "VERY QUIET (mic might be muted or too far)"
        elif stats["peak"] >= 0.99:
            level_note = "CLIPPED"
        print(
            f"  [SAVED] {out_path.name} | peak={stats['peak']:.3f} rms={stats['rms']:.4f}"
            + (f" onset={stats['onset_sec']:.2f}s" if is_positive else "")
            + f" [{level_note}]"
        )
        if not auto and stats["rms"] < 0.0015 and is_positive:
            retry = input("  Take was almost silent. Press 'r' to re-record, or ENTER to keep: ").strip().lower()
            if retry == "r":
                continue
        return stats


def build_manifest_rows(
    out_dir: Path,
    records: list[dict],
    speaker_id: str,
    device_name: str,
) -> list[dict]:
    manifest_rows = []
    recorded_date = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")
    for item in records:
        wav_path = Path(item["path"])
        digest = sha256_file(wav_path)
        label = item["label"]
        manifest_rows.append(
            {
                "path": str(wav_path),
                "label": label,
                "category": item["category"],
                "speaker_id": speaker_id if label == "positive" else "",
                "source_group_id": f"{speaker_id}:session-owner" if label == "positive" else f"owner-neg:{item['category']}",
                "session_id": item["session_id"],
                "split": "train",
                "source": "owner_local_recording",
                "source_url": "local-owner://macbook-mic",
                "origin_url": "local-owner://macbook-mic",
                "source_asset_id": str(wav_path.relative_to(out_dir)),
                "attribution": speaker_id,
                "license": "owner-local-training",
                "license_url": "local-owner://direct-training",
                "license_reviewed": "yes",
                "audio_sha256": digest,
                "original_audio_sha256": digest,
                "recorded_date": recorded_date,
                "event_start_seconds": f"{item.get('onset_sec', 0.0):.3f}" if label == "positive" else "",
                "microphone": device_name,
            }
        )
    return manifest_rows


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-dir", default=str(DEFAULT_OUT_DIR), help="Target directory under data/owner-finetune")
    parser.add_argument("--positives", type=int, default=15, help="Number of positive wake-word clips (default: 15)")
    parser.add_argument("--pos-seconds", type=float, default=2.4, help="Seconds per positive take (default: 2.4)")
    parser.add_argument("--negative-seconds", type=float, default=30.0, help="Total seconds of hard negatives (default: 30)")
    parser.add_argument("--device", default="auto", help="AVFoundation audio device index (default: auto -> 0)")
    parser.add_argument("--speaker-id", default="pilot-spk-OWNER", help="Speaker ID tag for balanced sampling")
    parser.add_argument("--auto", action="store_true", help="Skip Enter prompts between takes")
    args = parser.parse_args()

    if shutil.which("ffmpeg") is None:
        raise SystemExit("ERROR: ffmpeg is required for CoreAudio microphone capture (`brew install ffmpeg`).")

    devices = detect_avfoundation_audio_devices()
    if not devices:
        raise SystemExit("ERROR: No AVFoundation audio input devices found. Check macOS Microphone permission.")

    if args.device == "auto":
        device_index, device_name = devices[0]
    else:
        matches = [d for d in devices if d[0] == str(args.device)]
        device_index, device_name = matches[0] if matches else (str(args.device), f"avfoundation:{args.device}")

    out_dir = Path(args.output_dir).resolve()
    pos_dir = out_dir / "positives"
    neg_dir = out_dir / "hard_negatives"
    pos_dir.mkdir(parents=True, exist_ok=True)
    neg_dir.mkdir(parents=True, exist_ok=True)

    session_id = "owner-" + dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d-%H%M%S")
    records: list[dict] = []

    print("=" * 68)
    print("  AMORA Candidate-09 — 1-Minute Local Mic Dataset Collector")
    print("=" * 68)
    print(f"  Audio Input : [{device_index}] {device_name}")
    print(f"  Output Dir  : {out_dir}")
    print(f"  Positives   : {args.positives} takes x {args.pos_seconds:.1f}s ('Amora' / 'Hey Amora')")
    print(f"  Negatives   : {args.negative_seconds:.0f}s of real MacBook Air hard negatives")
    print("=" * 68)

    # 1. Positives
    print("\n--- PART 1: POSITIVE WAKE-WORD TAKES ---")
    for i in range(args.positives):
        phrase, prompt = POSITIVE_PROMPTS[i % len(POSITIVE_PROMPTS)]
        wav_path = pos_dir / f"pos_{i + 1:02d}.wav"
        res = _record_with_retry(
            out_path=wav_path,
            duration_s=args.pos_seconds,
            device_index=device_index,
            is_positive=True,
            prompt_header=f"[Positive {i + 1}/{args.positives}] {prompt} (phrase: '{phrase}')",
            auto=args.auto,
        )
        if res is None:
            print("Stopped positive collection early.")
            break
        if res.get("skipped"):
            continue
        records.append(
            {
                "path": str(wav_path),
                "label": "positive",
                "category": "positive",
                "phrase": phrase,
                "session_id": session_id,
                **res,
            }
        )

    # 2. Hard negatives (split evenly across the 3 prompt buckets up to --negative-seconds)
    if args.negative_seconds > 0:
        print("\n--- PART 2: REAL MACBOOK AIR HARD NEGATIVES ---")
        bucket_count = len(NEGATIVE_PROMPTS)
        per_bucket = round(args.negative_seconds / float(bucket_count), 1)
        for idx, (cat, _, prompt) in enumerate(NEGATIVE_PROMPTS):
            wav_path = neg_dir / f"neg_{idx + 1:02d}_{cat}.wav"
            res = _record_with_retry(
                out_path=wav_path,
                duration_s=per_bucket,
                device_index=device_index,
                is_positive=False,
                prompt_header=f"[Negative {idx + 1}/{bucket_count}] {prompt}",
                auto=args.auto,
            )
            if res is None:
                print("Stopped negative collection early.")
                break
            if res.get("skipped"):
                continue
            records.append(
                {
                    "path": str(wav_path),
                    "label": "negative",
                    "category": cat,
                    "session_id": session_id,
                    **res,
                }
            )

    if not records:
        print("\nNo clips recorded; manifest unchanged.")
        return 1

    manifest_rows = build_manifest_rows(out_dir, records, args.speaker_id, device_name)
    manifest_path = out_dir / "manifest.csv"
    fieldnames = list(manifest_rows[0].keys())
    with manifest_path.open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(manifest_rows)

    summary = {
        "session_id": session_id,
        "speaker_id": args.speaker_id,
        "device": device_name,
        "positives": sum(1 for r in manifest_rows if r["label"] == "positive"),
        "negatives": sum(1 for r in manifest_rows if r["label"] == "negative"),
        "manifest_path": str(manifest_path),
        "created_at_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
    }
    (out_dir / "collection-summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")

    print("\n" + "=" * 68)
    print(f"  Collection complete! Recorded {summary['positives']} positives and {summary['negatives']} negative segments.")
    print(f"  Manifest saved to: {manifest_path}")
    print("\n  Next step — fine-tune Candidate-09 locally on Apple Silicon:")
    print(
        "  Tools/WakeWordTraining/.venv/bin/python -m amora_wakeword.train "
        "--finetune-candidate09 --owner-dir data/owner-finetune --export-coreml"
    )
    print("=" * 68)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
