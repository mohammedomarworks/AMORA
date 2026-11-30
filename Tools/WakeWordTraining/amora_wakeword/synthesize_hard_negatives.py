"""Synthesize phonetic hard negatives using the same declared TTS voices."""

import argparse
import csv
import importlib
import json
import os
from pathlib import Path


DEFAULT_PHRASES = [
    "a more", "a moral", "amoral", "Aurora", "I'm Nora", "a mower",
    "among us", "a mirror", "Amira", "Mora", "more or less", "a motor",
]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--adapter", required=True, help="module:function adapter with synthesize(text, voice, path, rate, pitch, seed)")
    parser.add_argument("--voices", required=True)
    parser.add_argument("--phrases", help="Optional UTF-8 file, one licensed negative phrase per line")
    parser.add_argument("--output", default="data/generated-hard-negatives")
    parser.add_argument("--manifest", default="data/hard-negatives.csv")
    parser.add_argument("--seed", type=int, default=2701)
    args = parser.parse_args()
    module, function = args.adapter.split(":", 1)
    synthesize = getattr(importlib.import_module(module), function)
    voices = json.loads(Path(args.voices).read_text(encoding="utf-8"))
    phrases = [line.strip() for line in Path(args.phrases).read_text(encoding="utf-8").splitlines()
               if line.strip() and not line.lstrip().startswith("#")] if args.phrases else DEFAULT_PHRASES
    output = Path(args.output).resolve()
    output.mkdir(parents=True, exist_ok=True)
    rows = []
    index = 0
    for voice in voices:
        for field in ("voice_id", "source", "license", "license_url", "license_reviewed"):
            if not voice.get(field):
                raise ValueError("Every voice needs %s" % field)
        if str(voice["license_reviewed"]).lower() not in ("yes", "true", "approved"):
            raise ValueError("Voice license has not been reviewed: %s" % voice["voice_id"])
        if not voice["license_url"].startswith("https://"):
            raise ValueError("Voice license_url must use HTTPS: %s" % voice["voice_id"])
        for phrase in phrases:
            path = output / ("hard-negative-%05d.wav" % index)
            synthesize(phrase, voice["voice_id"], str(path), 1.0, 0.0, args.seed + index)
            if not path.is_file() or path.stat().st_size == 0:
                raise RuntimeError("TTS adapter did not create %s" % path)
            rows.append({
                "path": os.path.relpath(str(path), str(Path(args.manifest).resolve().parent)), "label": "negative", "category": "hard_negative", "speaker_id": "",
                "source": voice["source"], "license": voice["license"], "license_url": voice["license_url"],
                "source_url": voice.get("source_url", voice["license_url"]),
                "source_group_id": voice.get("source_group_id", "kokoro-voice:%s" % voice["voice_id"]),
                "source_asset_id": path.name,
                "attribution": voice.get("attribution", voice["source"]),
                "license_reviewed": voice["license_reviewed"], "event_start_seconds": "",
                "tts_engine": voice.get("tts_engine", "unspecified"),
                "tts_engine_version": voice.get("tts_engine_version", "unspecified"),
                "tts_model_revision": voice.get("tts_model_revision", "unspecified"),
            })
            index += 1
    manifest = Path(args.manifest).resolve()
    manifest.parent.mkdir(parents=True, exist_ok=True)
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        fields = ["path", "label", "category", "speaker_id", "source_group_id", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "event_start_seconds", "tts_engine", "tts_engine_version", "tts_model_revision"]
        writer = csv.DictWriter(stream, fieldnames=fields)
        writer.writeheader()
        writer.writerows(rows)
    print("Generated %d hard-negative clips; inspect pronunciations and avoid examples that actually say AMORA." % len(rows))


if __name__ == "__main__":
    main()
