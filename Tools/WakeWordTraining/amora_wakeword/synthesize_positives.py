"""Generate licensed TTS positives through a user-supplied Python adapter.

The adapter exports synthesize(text, voice_id, output_path, rate, pitch). This
project intentionally bundles no voice model and makes no license claims for
third-party voices. See DATASETS_AND_LICENSES.md before using an adapter.
"""

import argparse
import hashlib
import importlib
import json
import os
import random
import re
from pathlib import Path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--adapter", required=True, help="Python import path, e.g. my_tts_adapter:synthesize")
    parser.add_argument("--voices", required=True, help="JSON list with voice_id, source_group_id, source, license")
    parser.add_argument("--output", default="data/generated-positive")
    parser.add_argument("--manifest", default="data/positives.csv")
    parser.add_argument("--rates", default="0.85,1.0,1.15")
    parser.add_argument("--pitches", default="0", help="Kokoro supports rate changes but not pitch shifting")
    parser.add_argument("--replicas", type=int, default=1, help="Use only if the licensed adapter provides stochastic variants")
    parser.add_argument("--seed", type=int, default=1701)
    args = parser.parse_args()
    module_name, function_name = args.adapter.split(":", 1)
    synthesize = getattr(importlib.import_module(module_name), function_name)
    voices = json.loads(Path(args.voices).read_text(encoding="utf-8"))
    if not voices or args.replicas < 1:
        raise ValueError("At least one reviewed voice and one replica are required")
    rates = [float(value) for value in args.rates.split(",")]
    pitches = [float(value) for value in args.pitches.split(",")]
    root = Path(args.output).resolve()
    root.mkdir(parents=True, exist_ok=True)
    rows = []
    seen_hashes = set()
    exact_duplicates = 0
    for voice in voices:
        for field in ("voice_id", "source", "license", "license_url", "license_reviewed"):
            if not voice.get(field):
                raise ValueError("Every voice needs %s" % field)
        if str(voice["license_reviewed"]).lower() not in ("yes", "true", "approved"):
            raise ValueError("Voice license has not been reviewed: %s" % voice["voice_id"])
        if not voice["license_url"].startswith("https://"):
            raise ValueError("Voice license_url must use HTTPS: %s" % voice["voice_id"])
        for rate in rates:
            for pitch in pitches:
                for replica in range(args.replicas):
                    sample_seed = args.seed + replica
                    random.seed(sample_seed)
                    voice_slug = re.sub(r"[^A-Za-z0-9_.-]+", "_", voice["voice_id"]).strip("._") or "voice"
                    filename = "%s-r%s-p%s-n%d.wav" % (
                        voice_slug, str(rate).replace(".", "_"), str(pitch).replace("-", "m").replace(".", "_"), replica,
                    )
                    path = root / filename
                    synthesize("AMORA", voice["voice_id"], str(path), rate, pitch, sample_seed)
                    if not path.is_file() or path.stat().st_size == 0:
                        raise RuntimeError("TTS adapter did not create %s" % path)
                    clip_hash = hashlib.sha256(path.read_bytes()).hexdigest()
                    if clip_hash in seen_hashes:
                        exact_duplicates += 1
                    seen_hashes.add(clip_hash)
                    rows.append({
                        "path": os.path.relpath(str(path), str(Path(args.manifest).resolve().parent)), "label": "positive", "category": "positive", "speaker_id": "",
                        "source": voice["source"], "license": voice["license"], "license_url": voice["license_url"],
                        "source_url": voice.get("source_url", voice["license_url"]),
                        "source_group_id": voice.get("source_group_id", "kokoro-voice:%s" % voice["voice_id"]),
                        "source_asset_id": filename,
                        "attribution": voice.get("attribution", voice["source"]),
                        "license_reviewed": voice["license_reviewed"],
                        "tts_engine": voice.get("tts_engine", "unspecified"),
                        "tts_engine_version": voice.get("tts_engine_version", "unspecified"),
                        "tts_model_revision": voice.get("tts_model_revision", "unspecified"),
                        "event_start_seconds": "0.0", "tts_rate": str(rate), "pitch_semitones": str(pitch),
                        "synthesis_seed": str(sample_seed),
                    })
    manifest = Path(args.manifest).resolve()
    manifest.parent.mkdir(parents=True, exist_ok=True)
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "event_start_seconds", "tts_engine", "tts_engine_version", "tts_model_revision", "tts_rate", "pitch_semitones", "synthesis_seed"]
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        import csv
        writer = csv.DictWriter(stream, fieldnames=fields)
        writer.writeheader()
        writer.writerows(rows)
    print("Generated %d speech clips (%d unique byte hashes) for %d declared voices" % (len(rows), len(seen_hashes), len(voices)))
    if exact_duplicates:
        print("WARNING: %d exact duplicate WAVs found; replicas/rate/pitch did not produce additional data." % exact_duplicates)
    print("This is generated data, not a quality result; inspect audio and license records.")


if __name__ == "__main__":
    main()
