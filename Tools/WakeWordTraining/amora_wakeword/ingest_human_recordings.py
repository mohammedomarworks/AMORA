"""Merge consented, reviewed local recordings into a new validated manifest."""

import argparse
import csv
import json
import os
import shutil
import subprocess
import re
from pathlib import Path

import soundfile as sf

from .config import load_config
from .dataset import load_manifest, sha256_file, write_manifest
from .speaker_splits import SPLIT_COUNTS, load_plan, validate_manifest_splits


REQUIRED_METADATA = (
    "label", "category", "speaker_id", "session_id", "consent_id",
    "microphone", "distance", "background_condition", "review_approved",
)

ACCEPTED_SUFFIXES = {".wav", ".flac", ".ogg", ".oga", ".mp3", ".m4a", ".aac", ".caf"}
CODE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{1,63}$")


def _canonical_wav(original, normalized_path):
    """Create a mono 16 kHz PCM WAV beside intake data; keep original immutable."""
    original = Path(original)
    normalized_path = Path(normalized_path)
    if original.suffix.lower() not in ACCEPTED_SUFFIXES:
        raise ValueError("Unsupported audio format: %s" % original.name)
    normalized_path.parent.mkdir(parents=True, exist_ok=True)
    if normalized_path.exists():
        return normalized_path
    if original.suffix.lower() in (".wav", ".flac", ".ogg", ".oga"):
        try:
            audio, rate = sf.read(str(original), dtype="float32", always_2d=True)
            if audio.size == 0 or rate < 8000 or rate > 96000:
                raise ValueError("Invalid or empty audio: %s" % original)
            import numpy as np
            from scipy.signal import resample_poly
            import math
            mono = np.mean(audio, axis=1, dtype=np.float32)
            if rate != 16000:
                divisor = math.gcd(int(rate), 16000)
                mono = resample_poly(mono, 16000 // divisor, int(rate) // divisor).astype(np.float32)
            sf.write(str(normalized_path), mono, 16000, format="WAV", subtype="PCM_16")
        except Exception as exc:
            normalized_path.unlink(missing_ok=True)
            raise ValueError("Cannot decode audio file %s: %s" % (original, exc)) from exc
    else:
        ffmpeg = shutil.which("ffmpeg")
        if ffmpeg:
            command = [ffmpeg, "-nostdin", "-v", "error", "-i", str(original), "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-y", str(normalized_path)]
        else:
            afconvert = shutil.which("afconvert")
            if not afconvert:
                raise RuntimeError("ffmpeg (or macOS afconvert) is required to convert %s" % original.suffix)
            command = [afconvert, "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(original), str(normalized_path)]
        result = subprocess.run(command, capture_output=True, text=True)
        if result.returncode:
            normalized_path.unlink(missing_ok=True)
            raise ValueError("Cannot decode audio file %s: %s" % (original, result.stderr.strip()))
    try:
        info = sf.info(str(normalized_path))
        if info.samplerate != 16000 or info.channels != 1 or info.subtype != "PCM_16" or info.frames == 0:
            raise ValueError("Conversion did not produce nonempty mono 16 kHz PCM-16 WAV: %s" % normalized_path)
    except Exception:
        normalized_path.unlink(missing_ok=True)
        raise
    return normalized_path


def collect_recordings(recording_root, manifest_parent, assignments):
    root = Path(recording_root).resolve()
    parent = Path(manifest_parent).resolve()
    ledger_path = root / "local-consent-ledger.jsonl"
    if not ledger_path.is_file():
        raise FileNotFoundError("Local consent ledger not found: %s" % ledger_path)
    consents = {}
    with ledger_path.open(encoding="utf-8") as stream:
        for line in stream:
            if line.strip():
                item = json.loads(line)
                consents[item["consent_id"]] = item
    rows = []
    seen_original_audio = set()
    seen_canonical_audio = set()
    entries = []
    for sidecar in sorted(root.rglob("*.json")):
        if sidecar == ledger_path:
            continue
        entries.append((sidecar, json.loads(sidecar.read_text(encoding="utf-8"))))
    for log_path in sorted(root.rglob("recording-log.csv")):
        with log_path.open("r", newline="", encoding="utf-8-sig") as stream:
            reader = csv.DictReader(stream)
            for line, item in enumerate(reader, start=2):
                if not any((value or "").strip() for value in item.values()):
                    continue
                item["audio_path"] = item.pop("audio_filename", "")
                item["label"] = item.get("label") or "positive"
                item["category"] = item.get("category") or "positive"
                item["phrase"] = item.get("phrase") or "AMORA"
                entries.append((log_path, item))
    for sidecar, metadata in entries:
        missing = [field for field in REQUIRED_METADATA if not str(metadata.get(field, "")).strip()]
        if missing:
            raise ValueError("%s missing metadata: %s" % (sidecar, ", ".join(missing)))
        if str(metadata["review_approved"]).lower() not in ("true", "yes", "approved"):
            raise ValueError("Recording is not independently reviewed: %s" % sidecar)
        consent = consents.get(metadata["consent_id"])
        if not consent or not all(consent.get(key) is True for key in ("recording", "local_evaluation", "internal_model_training")):
            raise ValueError("Required explicit consent is missing for %s" % sidecar)
        if metadata["speaker_id"] != consent.get("speaker_id"):
            raise ValueError("Speaker code does not match local consent ledger: %s" % sidecar)
        audio = sidecar.parent / metadata.get("audio_path", sidecar.with_suffix(".wav").name)
        if not audio.is_file():
            raise FileNotFoundError(audio)
        if audio.resolve().parent != sidecar.parent.resolve():
            raise ValueError("Audio must be in the same intake folder as its metadata sidecar: %s" % sidecar)
        digest = sha256_file(audio)
        if metadata.get("audio_sha256") and digest.lower() != metadata["audio_sha256"].lower():
            raise ValueError("Audio checksum mismatch: %s" % audio)
        if digest in seen_original_audio:
            raise ValueError("Duplicate recording checksum in human recording set: %s" % audio)
        seen_original_audio.add(digest)
        label = metadata["label"]
        category = metadata["category"]
        if label not in ("positive", "negative"):
            raise ValueError("Invalid label in %s" % sidecar)
        if (label == "positive" and category != "positive") or (label == "negative" and category not in ("hard_negative", "phonetic_confusable")):
            raise ValueError("Label/category mismatch in %s" % sidecar)
        if label == "positive" and metadata.get("event_start_seconds", "") == "":
            raise ValueError("Reviewed positive needs event_start_seconds: %s" % sidecar)
        if label == "positive":
            try:
                onset = float(metadata["event_start_seconds"])
            except (TypeError, ValueError) as exc:
                raise ValueError("Positive event_start_seconds must be numeric: %s" % sidecar) from exc
            if onset < 0:
                raise ValueError("Positive event onset cannot be negative: %s" % sidecar)
        speaker_id = str(metadata["speaker_id"]).strip()
        session_id = str(metadata["session_id"]).strip()
        if not speaker_id or not session_id:
            raise ValueError("Speaker and session codes must not be blank")
        if not CODE.fullmatch(speaker_id) or not CODE.fullmatch(session_id):
            raise ValueError("Speaker/session IDs must be anonymous codes using letters, numbers, _ or -: %s" % sidecar)
        if speaker_id not in assignments:
            raise ValueError("Speaker ID is not in the frozen acceptance plan: %s" % speaker_id)
        phrase = str(metadata.get("phrase", "AMORA")).strip()
        if not phrase or (label == "positive" and phrase.upper() != "AMORA"):
            raise ValueError("Positive recording phrase must be exactly AMORA: %s" % sidecar)
        normalized = _canonical_wav(audio, root / "normalized" / speaker_id / session_id / (audio.stem + "-" + digest[:12] + ".wav"))
        normalized_digest = sha256_file(normalized)
        if normalized_digest in seen_canonical_audio:
            raise ValueError("Duplicate decoded audio content in human recording set: %s" % audio)
        seen_canonical_audio.add(normalized_digest)
        if label == "positive":
            duration = sf.info(str(normalized)).duration
            if onset >= duration:
                raise ValueError("Positive event onset must fall within the recording: %s" % sidecar)
        rows.append({
            "path": os.path.relpath(normalized, parent),
            "label": label,
            "category": category,
            "speaker_id": speaker_id,
            "source_group_id": "human-speaker:%s" % speaker_id,
            "session_id": session_id,
            "split": assignments[speaker_id],
            "source": "human_recording",
            "source_url": "local-consent://%s" % metadata["consent_id"],
            "source_asset_id": "%s/%s" % (speaker_id, audio.stem),
            "attribution": "Participant recording; pseudonymous speaker code only",
            "license": "participant-granted local evaluation and internal model training",
            "license_url": "local-consent://internal-model-training",
            "license_reviewed": "yes",
            "audio_sha256": normalized_digest,
            "original_audio_sha256": digest,
            "recorded_date": metadata.get("recorded_date", metadata.get("recorded_at_utc", "")),
            "event_start_seconds": metadata.get("event_start_seconds", ""),
            "consent_id": metadata["consent_id"],
            "microphone": metadata["microphone"],
            "distance": metadata["distance"],
            "accent_language": metadata.get("accent_language", ""),
            "background_condition": metadata["background_condition"],
            "review_approved": "yes",
        })
    if not rows:
        raise ValueError("No approved human recordings found under %s" % root)
    return rows


def build_manifest(base_manifest, recording_root, output_manifest, split_plan, config_path="config.yaml"):
    base = Path(base_manifest).resolve()
    output = Path(output_manifest).resolve()
    if output == base:
        raise ValueError("Output manifest must be new; the source manifest is never overwritten")
    if output.exists():
        raise FileExistsError("Refusing to overwrite existing manifest: %s" % output)
    if output.parent != base.parent:
        raise ValueError("Keep output beside the source manifest so existing relative audio paths remain valid")
    resolved_root = Path(recording_root).resolve()
    if (resolved_root / "PILOT_ONLY_DO_NOT_TRAIN.txt").exists() or next(resolved_root.rglob("PILOT_ONLY_DO_NOT_TRAIN.txt"), None):
        raise ValueError("Pilot recordings are excluded from the acceptance manifest workflow")
    config = load_config(config_path)
    configured_counts = config["project"].get("human_acceptance_speaker_counts")
    if configured_counts != SPLIT_COUNTS:
        raise ValueError("config.yaml human acceptance speaker counts must be exactly 20/10/20")
    assignments = load_plan(split_plan)
    rows = load_manifest(base, require_files=True)
    additions = collect_recordings(recording_root, output.parent, assignments)
    existing_by_hash = {}
    for row in rows:
        digest = row.get("audio_sha256", "").strip().lower()
        if digest:
            existing_by_hash[digest] = row
    new_additions = []
    for addition in additions:
        prior = existing_by_hash.get(addition["audio_sha256"].lower())
        if prior:
            if prior.get("source") != "human_recording" or prior.get("speaker_id") != addition["speaker_id"] or prior.get("session_id") != addition["session_id"]:
                raise ValueError("Audio checksum already exists with conflicting provenance: %s" % addition["audio_sha256"])
            continue  # Same recording root can be safely reprocessed without duplicating rows.
        new_additions.append(addition)
    additions = new_additions
    existing_by_speaker = {}
    for row in rows:
        speaker = (row.get("speaker_id") or "").strip()
        if speaker:
            existing_by_speaker.setdefault(speaker, []).append(row)
    for addition in additions:
        prior_rows = existing_by_speaker.get(addition["speaker_id"], [])
        if prior_rows and any(
            row.get("source") != "human_recording"
            or row.get("source_group_id") != addition["source_group_id"]
            or row.get("split") != addition["split"]
            for row in prior_rows
        ):
            raise ValueError("Human speaker ID conflicts with existing speaker/source assignment: %s" % addition["speaker_id"])
    merged = rows + additions
    # Validate group/speaker/session/hash split separation before writing anything.
    validate_manifest_splits(merged, assignments, require_all=True)
    write_manifest(merged, output)
    checked = load_manifest(output, require_files=True)
    print("Wrote %d rows (%d new human recordings) to %s" % (len(checked), len(additions), output))
    for split in ("train", "validation", "test"):
        split_rows = [row for row in additions if row["split"] == split]
        print("New human rows %-10s %d speakers, %d clips" % (split, len({r['speaker_id'] for r in split_rows}), len(split_rows)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-manifest", required=True)
    parser.add_argument("--recording-root", default="data/human-recordings")
    parser.add_argument("--output", required=True, help="New path beside --base-manifest; existing files are never replaced")
    parser.add_argument("--split-plan", required=True, help="Hash-locked 20/10/20 human speaker plan")
    parser.add_argument("--config", default="config.yaml")
    args = parser.parse_args()
    build_manifest(args.base_manifest, args.recording_root, args.output, args.split_plan, args.config)


if __name__ == "__main__":
    main()
