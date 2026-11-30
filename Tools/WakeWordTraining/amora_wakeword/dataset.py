"""Manifest validation and deterministic speaker/source-group-disjoint splits."""

import csv
import hashlib
from pathlib import Path

REQUIRED_FIELDS = ("path", "label", "category", "source_group_id", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256", "split")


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
            local_consent = row["source"] == "human_recording"
            if local_consent:
                if not row["license_url"].startswith("local-consent://") or not row["source_url"].startswith("local-consent://"):
                    raise ValueError("Line %d human recording needs local consent provenance URIs" % line)
                for field in ("speaker_id", "session_id", "consent_id"):
                    if not (row.get(field) or "").strip():
                        raise ValueError("Line %d human recording needs %s provenance" % (line, field))
            else:
                if not row["license_url"].startswith("https://"):
                    raise ValueError("Line %d needs an HTTPS license/provenance URL" % line)
                if not row["source_url"].startswith(("https://", "http://")):
                    raise ValueError("Line %d needs a source URL" % line)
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
    splits_by_source_group = {}
    splits_by_session = {}
    speaker_by_session = {}
    splits_by_audio_hash = {}
    for row in rows:
        speaker_id = (row.get("speaker_id") or "").strip()
        if speaker_id and speaker_id.lower() not in ("unknown", "unavailable"):
            splits_by_speaker.setdefault(speaker_id, set()).add(row["split"])
        splits_by_source_group.setdefault(row["source_group_id"], set()).add(row["split"])
        session_id = (row.get("session_id") or "").strip()
        if session_id:
            splits_by_session.setdefault(session_id, set()).add(row["split"])
            if speaker_id:
                prior_speaker = speaker_by_session.setdefault(session_id, speaker_id)
                if prior_speaker != speaker_id:
                    raise ValueError("Recording session leakage: ID is reused by multiple speakers: %s" % session_id)
        splits_by_audio_hash.setdefault(row["audio_sha256"].strip().lower(), set()).add(row["split"])
    overlap = [speaker for speaker, splits in splits_by_speaker.items() if len(splits) > 1]
    if overlap:
        raise ValueError("Speaker leakage across splits: %s" % ", ".join(sorted(overlap)[:8]))
    group_overlap = [group for group, splits in splits_by_source_group.items() if len(splits) > 1]
    if group_overlap:
        raise ValueError("Speaker/source group leakage across splits: %s" % ", ".join(sorted(group_overlap)[:8]))
    session_overlap = [session for session, splits in splits_by_session.items() if len(splits) > 1]
    if session_overlap:
        raise ValueError("Recording session leakage across splits: %s" % ", ".join(sorted(session_overlap)[:8]))
    duplicate_overlap = [digest for digest, splits in splits_by_audio_hash.items() if len(splits) > 1]
    if duplicate_overlap:
        raise ValueError("Identical audio files leak across splits (%d distinct hashes)" % len(duplicate_overlap))


def assign_split(group_id, seed=1701, train=0.8, validation=0.1):
    digest = hashlib.sha256((str(seed) + ":" + str(group_id)).encode("utf-8")).digest()
    bucket = int.from_bytes(digest[:8], "big") / float(2 ** 64)
    if bucket < train:
        return "train"
    if bucket < train + validation:
        return "validation"
    return "test"


def write_manifest(rows, output_path):
    path = Path(output_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "session_id", "split", "source", "source_url", "origin_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256", "original_audio_sha256", "recorded_date", "event_start_seconds", "tts_engine", "tts_engine_version", "tts_model_revision", "tts_rate", "pitch_semitones", "synthesis_seed", "augmentation", "parent_audio_sha256", "segment_start_seconds", "segment_duration_seconds", "consent_id", "microphone", "distance", "accent_language", "background_condition", "review_approved"]
    with path.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)
