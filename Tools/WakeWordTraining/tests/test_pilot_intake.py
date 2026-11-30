import csv
import hashlib
import json
import shutil
import subprocess
import tempfile
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf

from amora_wakeword.pilot_intake import REQUIRED_LOG_FIELDS, _decode_info, validate_pilot


def test_pilot_validator_required_fields_match_canonical_log_template():
    template = Path(__file__).parents[1] / "REMOTE_RECORDING_KIT" / "recording-log.csv"
    with template.open(newline="", encoding="utf-8") as stream:
        fields = next(csv.reader(stream))

    assert fields == [
        "audio_filename", "speaker_id", "session_id", "phrase", "microphone",
        "distance", "accent_language", "background_condition", "recorded_date",
        "review_approved", "event_start_seconds", "consent_id", "audio_sha256",
    ]
    assert set(REQUIRED_LOG_FIELDS).issubset(fields)


def test_pilot_validator_reports_missing_logs_consent_and_session_counts(tmp_path):
    pilot = tmp_path / "pilot"
    pilot.mkdir()
    (pilot / "PILOT_ONLY_DO_NOT_TRAIN.txt").write_text("pilot only\n")
    audio_root = pilot / "staging" / "collection"
    speaker_ids = ["pilot-spk-%02d" % i for i in range(6)]
    roster = tmp_path / "roster.csv"
    with roster.open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(["speaker_id", "session_1_id", "session_2_id"])
        for i, speaker in enumerate(speaker_ids):
            writer.writerow([speaker, "session-%d-a" % i, "session-%d-b" % i])

    session = audio_root / speaker_ids[0] / "session-0-a"
    session.mkdir(parents=True)
    samples = (np.sin(np.arange(32000) * 2 * np.pi * 440 / 16000) * 0.2).astype(np.float32)
    sf.write(session / "recording.m4a.wav", samples, 16000)

    report = validate_pilot(pilot, audio_root, roster)

    assert report["recordings_received"] == 1
    assert report["recordings_accepted"] == 0
    assert report["recordings_rejected"] == 0
    assert report["recordings_pending"] == 1
    assert report["session_counts"]["pilot-spk-00/session-0-a"] == 1
    assert report["missing_logs"] and len(report["missing_logs"]) == 12
    assert report["ledger_errors"] == ["local-consent-ledger.jsonl is missing"]
    assert any("recording log row is missing" in issue for issue in report["records"][0]["issues"])
    assert "sample_rate_hz" in report["records"][0]["technical"]


def test_quality_flags_are_review_items_not_automatic_rejections(tmp_path):
    pilot = tmp_path / "pilot"
    pilot.mkdir()
    (pilot / "PILOT_ONLY_DO_NOT_TRAIN.txt").write_text("pilot only\n")
    (pilot / "CONSENT.txt").write_text("consent evidence is present for this fixture\n")
    speaker_ids = ["pilot-spk-%02d" % i for i in range(6)]
    roster = tmp_path / "roster.csv"
    with roster.open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(["speaker_id", "session_1_id", "session_2_id"])
        for i, speaker in enumerate(speaker_ids):
            writer.writerow([speaker, "session-%d-a" % i, "session-%d-b" % i])

    audio_root = pilot / "incoming"
    session = audio_root / speaker_ids[0] / "session-0-a"
    session.mkdir(parents=True)
    audio = session / "recording.wav"
    tone = (np.sin(np.arange(24000) * 2 * np.pi * 440 / 16000) * 0.2).astype(np.float32)
    samples = np.concatenate([tone, np.zeros(32000, dtype=np.float32)])
    sf.write(audio, samples, 16000)
    checksum = hashlib.sha256(audio.read_bytes()).hexdigest()
    consent_id = "consent-fixture-0"
    (pilot / "local-consent-ledger.jsonl").write_text(json.dumps({
        "consent_id": consent_id,
        "speaker_id": speaker_ids[0],
        "recording": True,
        "local_evaluation": True,
        "internal_model_training": True,
    }) + "\n")

    headers = [
        "audio_filename", "speaker_id", "session_id", "phrase", "microphone",
        "distance", "accent_language", "background_condition", "recorded_date",
        "review_approved", "event_start_seconds", "consent_id", "audio_sha256",
    ]
    with (session / "recording-log.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=headers)
        writer.writeheader()
        writer.writerow({
            "audio_filename": audio.name,
            "speaker_id": speaker_ids[0],
            "session_id": "session-0-a",
            "phrase": "AMORA",
            "microphone": "fixture mic",
            "distance": "normal",
            "accent_language": "Not provided",
            "background_condition": "quiet",
            "recorded_date": "2026-01-01",
            "review_approved": "true",
            "event_start_seconds": "0.2",
            "consent_id": consent_id,
            "audio_sha256": checksum,
        })

    report = validate_pilot(pilot, audio_root, roster)
    record = report["records"][0]
    assert report["recordings_accepted"] == 1
    assert report["recordings_rejected"] == 0
    assert report["recordings_pending"] == 0
    assert report["recordings_flagged_for_review"] == 1
    assert any("duration outside" in flag for flag in record["review_flags"])
    assert any("20% samples below -60 dBFS" in flag for flag in record["review_flags"])
    assert record["accepted"] is True


def test_pilot_validator_refuses_root_without_pilot_sentinel(tmp_path):
    root = tmp_path / "not-pilot"
    root.mkdir()
    roster = tmp_path / "roster.csv"
    roster.write_text("speaker_id,session_1_id,session_2_id\n")

    try:
        validate_pilot(root, root / "stage", roster)
    except ValueError as exc:
        assert "sentinel" in str(exc)
    else:
        raise AssertionError("expected pilot-only sentinel guard")


def test_pilot_audio_decoder_uses_ffmpeg_for_m4a(tmp_path):
    ffmpeg = shutil.which("ffmpeg") or ("/opt/homebrew/bin/ffmpeg" if Path("/opt/homebrew/bin/ffmpeg").is_file() else None)
    if not ffmpeg:
        pytest.skip("FFmpeg is not installed")
    samples = (np.sin(np.arange(32000) * 2 * np.pi * 440 / 16000) * 0.2).astype(np.float32)
    source = tmp_path / "fixture.wav"
    encoded = tmp_path / "fixture.m4a"
    sf.write(source, samples, 16000)
    subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-i", str(source), "-c:a", "aac", "-b:a", "96k", "-n", str(encoded)], check=True)

    with tempfile.TemporaryDirectory() as temp_dir:
        info = _decode_info(encoded, temp_dir)

    assert info["sample_rate_hz"] == 16000
    assert info["channels"] == 1
    assert info["source_sample_rate_hz"] == 16000
    assert info["duration_seconds"] == pytest.approx(2.0, abs=0.05)
    assert info["rms_dbfs"] > -50
