"""Combine curated CSVs while preserving their paths and provenance."""

import argparse
import csv
import os
import re
from pathlib import Path


FIELDS = ["path", "label", "category", "speaker_id", "source_group_id", "source", "source_url", "origin_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256", "event_start_seconds", "tts_engine", "tts_engine_version", "tts_model_revision", "tts_rate", "pitch_semitones", "synthesis_seed", "augmentation", "parent_audio_sha256", "segment_start_seconds", "segment_duration_seconds"]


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
            if not {"path", "label", "category", "speaker_id", "source", "license", "license_url", "license_reviewed"}.issubset(set(reader.fieldnames or [])):
                raise ValueError("%s lacks required provenance columns" % source)
            for row in reader:
                source_path = (source.parent / row["path"]).resolve()
                if not source_path.is_file():
                    raise FileNotFoundError(source_path)
                row["path"] = os.path.relpath(str(source_path), str(output.parent))
                row.setdefault("source_url", row.get("license_url", ""))
                row.setdefault("origin_url", row.get("source_url", ""))
                row.setdefault("source_asset_id", row.get("source", ""))
                row.setdefault("attribution", row.get("source", ""))
                if (row.get("tts_engine") or "").lower() == "kokoro":
                    match = re.search(r"\bvoice\s+([A-Za-z0-9_]+)", row.get("source", ""))
                    if not match:
                        match = re.match(r"([A-Za-z0-9_]+)-r", Path(row["path"]).name)
                    if match:
                        row["speaker_id"] = ""
                        row.setdefault("source_group_id", "kokoro-voice:%s" % match.group(1))
                if not row.get("source_group_id"):
                    if row.get("speaker_id"):
                        row["source_group_id"] = row["speaker_id"]
                    else:
                        row["source_group_id"] = "source:%s" % row.get("source_asset_id", "")
                row["audio_sha256"] = sha256_file(source_path)
                combined.append(row)
    with output.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=FIELDS, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(combined)
    print("Combined %d items into %s" % (len(combined), output))


if __name__ == "__main__":
    main()
