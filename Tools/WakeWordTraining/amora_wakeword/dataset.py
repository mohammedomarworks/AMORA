"""Manifest validation and speaker-disjoint deterministic dataset splits."""

import csv
import hashlib
from pathlib import Path

REQUIRED_FIELDS = ("path", "label", "category", "speaker_id", "source", "license", "license_url", "license_reviewed", "audio_sha256", "split")


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def load_manifest(path, require_files=True):
    manifest_path = Path(path).resolve()
    rows = []
    with manifest_path.open("r", newline="", encoding="utf-8") as stream:
        reader = csv.DictReader(stream)
        missing = set(REQUIRED_FIELDS) - set(reader.fieldnames or [])
        if missing:
            raise ValueError("Manifest missing columns: %s" % ", ".join(sorted(missing)))
        for line, row in enumerate(reader, start=2):
            for field in REQUIRED_FIELDS:
                if not (row.get(field) or "").strip():
                    raise ValueError("Line %d has blank %s" % (line, field))
            if row["label"] not in ("positive", "negative"):
                raise ValueError("Line %d label must be positive or negative" % line)
            if not row["category"].strip():
                raise ValueError("Line %d category must describe the audio type" % line)
            if row["license_reviewed"].strip().lower() not in ("yes", "true", "approved"):
                raise ValueError("Line %d has not marked its license reviewed" % line)
            if not row["license_url"].startswith("https://"):
                raise ValueError("Line %d needs an HTTPS license/provenance URL" % line)
            if row["split"] not in ("train", "validation", "test"):
                raise ValueError("Line %d split must be train, validation, or test" % line)
            row["audio_path"] = str((manifest_path.parent / row["path"]).resolve())
            if require_files and not Path(row["audio_path"]).is_file():
                raise FileNotFoundError("Line %d audio not found: %s" % (line, row["audio_path"]))
            if require_files and sha256_file(row["audio_path"]).lower() != row["audio_sha256"].strip().lower():
                raise ValueError("Line %d audio SHA-256 mismatch: %s" % (line, row["path"]))
            rows.append(row)
    _check_speaker_disjoint(rows)
    return rows


def _check_speaker_disjoint(rows):
    splits_by_speaker = {}
    splits_by_audio_hash = {}
    for row in rows:
        splits_by_speaker.setdefault(row["speaker_id"], set()).add(row["split"])
        splits_by_audio_hash.setdefault(row["audio_sha256"].strip().lower(), set()).add(row["split"])
    overlap = [speaker for speaker, splits in splits_by_speaker.items() if len(splits) > 1]
    if overlap:
        raise ValueError("Speaker leakage across splits: %s" % ", ".join(sorted(overlap)[:8]))
    duplicate_overlap = [digest for digest, splits in splits_by_audio_hash.items() if len(splits) > 1]
    if duplicate_overlap:
        raise ValueError("Identical audio files leak across splits (%d distinct hashes)" % len(duplicate_overlap))


def assign_split(speaker_id, seed=1701, train=0.8, validation=0.1):
    digest = hashlib.sha256((str(seed) + ":" + str(speaker_id)).encode("utf-8")).digest()
    bucket = int.from_bytes(digest[:8], "big") / float(2 ** 64)
    if bucket < train:
        return "train"
    if bucket < train + validation:
        return "validation"
    return "test"


def write_manifest(rows, output_path):
    path = Path(output_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fields = ["path", "label", "category", "speaker_id", "split", "source", "license", "license_url", "license_reviewed", "audio_sha256", "event_start_seconds", "tts_engine", "tts_engine_version", "tts_model_revision", "tts_rate", "pitch_semitones", "synthesis_seed", "augmentation"]
    with path.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)
