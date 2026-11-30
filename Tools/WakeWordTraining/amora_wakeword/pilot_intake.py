"""Read-only, consent-gated validator for the six-speaker AMORA pilot intake.

This tool is intentionally separate from the acceptance importer. It never
creates manifests, normalizes audio in the intake tree, or writes to inputs.
"""

import argparse
import csv
import hashlib
import json
import math
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

import numpy as np
import soundfile as sf

SUPPORTED = {".wav", ".flac", ".ogg", ".oga", ".mp3", ".m4a", ".aac", ".caf"}
REQUIRED_LOG_FIELDS = ("audio_filename", "speaker_id", "session_id", "phrase", "microphone", "distance", "background_condition", "recorded_date")
REQUIRED_CONSENT = ("recording", "local_evaluation", "internal_model_training")


class AudioDecodeError(ValueError):
    def __init__(self, message, metadata=None):
        super().__init__(message)
        self.metadata = metadata or {}


def _sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _read_roster(path):
    with Path(path).open(newline="", encoding="utf-8-sig") as stream:
        rows = list(csv.DictReader(stream))
    roster = {}
    for row in rows:
        speaker = row["speaker_id"].strip()
        sessions = [row["session_1_id"].strip(), row["session_2_id"].strip()]
        if not speaker or len(set(sessions)) != 2 or speaker in roster:
            raise ValueError("Roster has blank or duplicate speaker/session assignments")
        roster[speaker] = sessions
    if len(roster) != 6:
        raise ValueError("Pilot roster must contain exactly six speakers")
    return roster


def _decode_info(audio, temp_dir):
    """Decode to a disposable analysis WAV and return technical/quality facts."""
    audio = Path(audio)
    if audio.suffix.lower() not in SUPPORTED:
        raise ValueError("unsupported format %s" % audio.suffix.lower())
    if audio.stat().st_size == 0:
        raise ValueError("empty file")
    metadata = {}
    afinfo = shutil.which("afinfo")
    if afinfo:
        probe = subprocess.run([afinfo, str(audio)], capture_output=True, text=True)
        if probe.returncode == 0:
            match = re.search(r"Data format:\s*(\d+) ch,\s*(\d+) Hz,\s*([^\s]+)", probe.stdout)
            duration = re.search(r"estimated duration:\s*([0-9.]+) sec", probe.stdout)
            if match:
                metadata.update({"channels": int(match.group(1)), "sample_rate_hz": int(match.group(2)), "codec": match.group(3)})
            if duration:
                metadata["duration_seconds"] = round(float(duration.group(1)), 4)
    decoded = Path(temp_dir) / (hashlib.sha256(str(audio).encode()).hexdigest() + ".wav")
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg and Path("/opt/homebrew/bin/ffmpeg").is_file():
        ffmpeg = "/opt/homebrew/bin/ffmpeg"
    afconvert = shutil.which("afconvert")
    if audio.suffix.lower() in (".wav", ".flac", ".ogg", ".oga"):
        source, rate = sf.read(str(audio), dtype="float32", always_2d=True)
        if source.size == 0 or rate < 8000 or rate > 96000:
            raise ValueError("empty or unsupported sample rate")
        sf.write(str(decoded), source, rate, format="WAV", subtype="FLOAT")
    elif ffmpeg:
        proc = subprocess.run(
            [ffmpeg, "-nostdin", "-v", "error", "-xerror", "-i", str(audio),
             "-map", "0:a:0", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
             "-f", "wav", "-n", str(decoded)],
            capture_output=True, text=True,
        )
        if proc.returncode:
            raise AudioDecodeError("FFmpeg audio decoder failed: %s" % proc.stderr.strip(), metadata)
    elif afconvert:
        proc = subprocess.run([afconvert, "-f", "WAVE", "-d", "LEI16", "-c", "1", str(audio), str(decoded)], capture_output=True, text=True)
        if proc.returncode:
            raise AudioDecodeError("macOS audio decoder failed: %s" % proc.stderr.strip(), metadata)
    else:
        raise AudioDecodeError("ffmpeg (or macOS afconvert) is required for %s" % audio.suffix.lower(), metadata)
    data, rate = sf.read(str(decoded), dtype="float32", always_2d=True)
    if data.size == 0 or not np.isfinite(data).all():
        raise ValueError("decoded audio is empty or contains non-finite samples")
    info = sf.info(str(decoded))
    mono16 = data.mean(axis=1, dtype=np.float32)
    # Resample only in memory for a stable PCM-content duplicate check.
    from scipy.signal import resample_poly
    divisor = math.gcd(int(rate), 16000)
    if rate != 16000:
        mono16 = resample_poly(mono16, 16000 // divisor, int(rate) // divisor).astype(np.float32)
    pcm = np.clip(np.rint(mono16 * 32767.0), -32768, 32767).astype("<i2").tobytes()
    peak = float(np.max(np.abs(data)))
    rms = float(np.sqrt(np.mean(np.square(data), dtype=np.float64)))
    clipped = float(np.mean(np.abs(data) >= 0.999))
    return {
        "duration_seconds": round(len(data) / rate, 4),
        "sample_rate_hz": int(rate),
        "source_sample_rate_hz": metadata.get("sample_rate_hz", int(rate)),
        "source_channels": metadata.get("channels", int(info.channels)),
        "channels": int(info.channels),
        "peak": round(peak, 6),
        "rms_dbfs": round(20 * math.log10(max(rms, 1e-12)), 2),
        "clipped_fraction": round(clipped, 6),
        "near_silence_fraction_below_minus_60dbfs": round(float(np.mean(np.abs(data) < 0.001)), 6),
        "decoded_pcm_sha256": hashlib.sha256(pcm).hexdigest(),
    }


def validate_pilot(pilot_root, audio_root, roster_path):
    pilot_root = Path(pilot_root).resolve()
    audio_root = Path(audio_root).resolve()
    sentinel = pilot_root / "PILOT_ONLY_DO_NOT_TRAIN.txt"
    if not sentinel.is_file():
        raise ValueError("Pilot sentinel is missing; refusing to inspect this root")
    if audio_root == pilot_root or pilot_root not in audio_root.parents:
        raise ValueError("Audio root must be a child of the pilot-only root")
    roster = _read_roster(roster_path)
    ledger_path = pilot_root / "local-consent-ledger.jsonl"
    consents = {}
    ledger_errors = []
    if ledger_path.is_file():
        for lineno, raw in enumerate(ledger_path.read_text(encoding="utf-8").splitlines(), 1):
            if not raw.strip():
                continue
            try:
                row = json.loads(raw)
                consents[row["consent_id"]] = row
            except Exception as exc:
                ledger_errors.append("Ledger line %d: %s" % (lineno, exc))
    else:
        ledger_errors.append("local-consent-ledger.jsonl is missing")

    log_data = {}
    logs_missing = []
    for speaker, sessions in roster.items():
        for session in sessions:
            session_dir = audio_root / speaker / session
            log_path = session_dir / "recording-log.csv"
            if not log_path.is_file():
                logs_missing.append("%s/%s/recording-log.csv" % (speaker, session))
                continue
            try:
                with log_path.open(newline="", encoding="utf-8-sig") as stream:
                    reader = csv.DictReader(stream)
                    for row in reader:
                        filename = (row.get("audio_filename") or "").strip()
                        if filename:
                            log_data[(speaker, session, filename)] = row
            except Exception as exc:
                ledger_errors.append("Unreadable log %s: %s" % (log_path, exc))

    files = sorted(
        p for p in audio_root.rglob("*")
        if p.is_file()
        and p.name.lower() != "recording-log.csv"
        and "consent" not in p.name.lower()
        and p.suffix.lower() not in {".csv", ".json", ".txt", ".pdf", ".doc", ".docx", ".md", ".markdown"}
    )
    records = []
    exact_hashes = {}
    decoded_hashes = {}
    with tempfile.TemporaryDirectory(prefix="amora-pilot-audio-audit-") as temp_dir:
        for audio in files:
            rel = audio.relative_to(audio_root)
            speaker = rel.parts[0] if len(rel.parts) >= 3 else ""
            session = rel.parts[1] if len(rel.parts) >= 3 else ""
            issues = []
            hard_failures = []
            pending_reasons = []
            review_flags = []
            if speaker not in roster:
                message = "speaker folder is not in pilot roster"
                issues.append(message)
                hard_failures.append(message)
            elif session not in roster[speaker]:
                message = "session folder is not assigned to this speaker"
                issues.append(message)
                hard_failures.append(message)
            if audio.suffix.lower() not in SUPPORTED:
                message = "unsupported format"
                issues.append(message)
                hard_failures.append(message)
            digest = ""
            technical = {}
            try:
                digest = _sha256(audio)
                exact_hashes.setdefault(digest, []).append(str(rel))
                technical = _decode_info(audio, temp_dir)
                decoded_hashes.setdefault(technical["decoded_pcm_sha256"], []).append(str(rel))
                if technical["duration_seconds"] < 1.0 or technical["duration_seconds"] > 3.0:
                    review_flags.append("duration outside the requested approximate 1–3 second range")
                if technical["rms_dbfs"] < -55:
                    review_flags.append("very low signal level; possible silence")
                if technical["clipped_fraction"] > 0.001:
                    review_flags.append("possible clipping")
                elif technical["peak"] >= 0.999:
                    review_flags.append("near-full-scale peak; listen for distortion")
                if technical["near_silence_fraction_below_minus_60dbfs"] > 0.2:
                    review_flags.append("more than 20% samples below -60 dBFS")
            except Exception as exc:
                technical = getattr(exc, "metadata", {})
                message = "audio decode/integrity failure: %s" % exc
                issues.append(message)
                hard_failures.append(message)
            row = log_data.get((speaker, session, audio.name))
            if row is None:
                message = "recording log row is missing for this filename"
                issues.append(message)
                pending_reasons.append(message)
            else:
                for field in REQUIRED_LOG_FIELDS:
                    value = (row.get(field) or "").strip()
                    if not value or value.lower() in ("not provided", "pending"):
                        message = "recording log field %s is not provided" % field
                        issues.append(message)
                        pending_reasons.append(message)
                if row.get("speaker_id", "").strip() != speaker:
                    message = "log speaker ID does not match folder"
                    issues.append(message)
                    hard_failures.append(message)
                if row.get("session_id", "").strip() != session:
                    message = "log session ID does not match folder"
                    issues.append(message)
                    hard_failures.append(message)
                phrase = (row.get("phrase") or "").strip()
                if phrase.lower() in ("", "not provided", "pending"):
                    message = "spoken phrase is not verified"
                    issues.append(message)
                    pending_reasons.append(message)
                elif phrase.upper() != "AMORA":
                    message = "log phrase is not AMORA"
                    issues.append(message)
                    hard_failures.append(message)
                checksum = (row.get("audio_sha256") or "").strip().lower()
                if checksum and digest and checksum != digest:
                    message = "log checksum does not match original audio"
                    issues.append(message)
                    hard_failures.append(message)
                consent_id = (row.get("consent_id") or "").strip()
                consent = consents.get(consent_id)
                if not consent or consent.get("speaker_id") != speaker or not all(consent.get(key) is True for key in REQUIRED_CONSENT):
                    message = "matching eligible consent record is missing or invalid"
                    issues.append(message)
                    pending_reasons.append(message)
                if (row.get("review_approved") or "").strip().lower() not in ("true", "yes", "approved"):
                    message = "independent review approval is missing"
                    issues.append(message)
                    pending_reasons.append(message)
            speaker_consent_evidence = [
                path for path in pilot_root.rglob("*")
                if path.is_file()
                and "consent" in path.name.lower()
                and (speaker in path.parts or speaker in path.name)
            ]
            if not (pilot_root / "CONSENT.txt").is_file() and not speaker_consent_evidence:
                message = "participant consent evidence not found locally for speaker"
                issues.append(message)
                pending_reasons.append(message)
            records.append({
                "path": str(rel), "speaker_id": speaker, "session_id": session,
                "sha256": digest, "technical": technical,
                "accepted": not hard_failures and not pending_reasons,
                "rejected": bool(hard_failures),
                "pending": not hard_failures and bool(pending_reasons),
                "issues": issues, "hard_failures": hard_failures,
                "pending_reasons": pending_reasons, "review_flags": review_flags,
            })

    for groups, label in ((exact_hashes, "exact duplicate original audio"), (decoded_hashes, "duplicate decoded PCM audio")):
        for paths in groups.values():
            if len(paths) > 1:
                pathset = set(paths)
                for record in records:
                    if record["path"] in pathset:
                        record["issues"].append(label + ": " + ", ".join(paths))
                        record["accepted"] = False
                        record["rejected"] = True
                        record["pending"] = False
                        record["hard_failures"].append(label + ": " + ", ".join(paths))

    expected = {(speaker, session) for speaker, sessions in roster.items() for session in sessions}
    counts = {"%s/%s" % key: 0 for key in sorted(expected)}
    for record in records:
        key = "%s/%s" % (record["speaker_id"], record["session_id"])
        if key in counts:
            counts[key] += 1
    missing_audio = {key: max(0, 5 - count) for key, count in counts.items() if count < 5}
    excess_audio = {key: count - 5 for key, count in counts.items() if count > 5}
    consent_forms = sorted({str(p.relative_to(pilot_root)) for p in pilot_root.rglob("*consent*") if p.is_file()})
    return {
        "pilot_root": str(pilot_root), "audio_root": str(audio_root),
        "expected_speakers": 6, "speaker_ids": sorted(roster),
        "expected_sessions": 12, "recordings_expected": 60,
        "recordings_received": len(files), "recordings_accepted": sum(r["accepted"] for r in records),
        "recordings_rejected": sum(r["rejected"] for r in records),
        "recordings_pending": sum(r["pending"] for r in records),
        "recordings_flagged_for_review": sum(bool(r["review_flags"]) for r in records),
        "session_counts": counts, "missing_audio_counts": missing_audio,
        "excess_audio_counts": excess_audio, "missing_logs": logs_missing,
        "ledger_errors": ledger_errors, "consent_forms_found": consent_forms,
        "records": records,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pilot-root", required=True)
    parser.add_argument("--audio-root", required=True)
    parser.add_argument("--roster", default="REMOTE_RECORDING_KIT/PILOT_SPEAKER_SESSIONS.csv")
    args = parser.parse_args()
    result = validate_pilot(args.pilot_root, args.audio_root, args.roster)
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if result["recordings_rejected"] == 0 and result["recordings_pending"] == 0 and not result["missing_logs"] and not result["ledger_errors"] else 2


if __name__ == "__main__":
    raise SystemExit(main())
