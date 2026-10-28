"""Combine curated CSVs while preserving their paths and provenance."""

import argparse
import csv
import os
from pathlib import Path


FIELDS = ["path", "label", "category", "speaker_id", "source", "license", "license_url", "license_reviewed", "audio_sha256", "event_start_seconds", "tts_engine", "tts_engine_version", "tts_model_revision", "tts_rate", "pitch_semitones", "synthesis_seed", "augmentation"]


def sha256_file(path):
    import hashlib
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output_csv")
    parser.add_argument("input_csv", nargs="+")
    args = parser.parse_args()
    output = Path(args.output_csv).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    combined = []
    for input_value in args.input_csv:
        source = Path(input_value).resolve()
        with source.open("r", newline="", encoding="utf-8") as stream:
            reader = csv.DictReader(stream)
            if not set(FIELDS[:8]).issubset(set(reader.fieldnames or [])):
                raise ValueError("%s lacks required provenance columns" % source)
            for row in reader:
                source_path = (source.parent / row["path"]).resolve()
                if not source_path.is_file():
                    raise FileNotFoundError(source_path)
                row["path"] = os.path.relpath(str(source_path), str(output.parent))
                row["audio_sha256"] = sha256_file(source_path)
                combined.append(row)
    with output.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=FIELDS, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(combined)
    print("Combined %d items into %s" % (len(combined), output))


if __name__ == "__main__":
    main()
