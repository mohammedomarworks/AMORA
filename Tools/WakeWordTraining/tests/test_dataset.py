import csv
import hashlib

import numpy as np
import pytest
import soundfile as sf

from amora_wakeword.dataset import assign_split, load_manifest


def test_split_assignment_is_stable():
    first = assign_split("voice-1", seed=19)
    assert first == assign_split("voice-1", seed=19)
    assert first in ("train", "validation", "test")


def test_manifest_rejects_speaker_leakage_and_unreviewed_license(tmp_path):
    wav = tmp_path / "clip.wav"
    sf.write(str(wav), np.zeros(16000, dtype=np.float32), 16000)
    manifest = tmp_path / "manifest.csv"
    digest = hashlib.sha256(wav.read_bytes()).hexdigest()
    fields = ["path", "label", "category", "speaker_id", "split", "source", "license", "license_url", "license_reviewed", "audio_sha256"]
    rows = [
        ["clip.wav", "positive", "positive", "same-speaker", "train", "fixture", "CC0", "https://example.test/license", "yes", digest],
        ["clip.wav", "negative", "speech", "same-speaker", "test", "fixture", "CC0", "https://example.test/license", "yes", digest],
    ]
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(fields)
        writer.writerows(rows)
    with pytest.raises(ValueError, match="Speaker leakage"):
        load_manifest(manifest)


def test_manifest_requires_operator_license_review(tmp_path):
    wav = tmp_path / "clip.wav"
    sf.write(str(wav), np.zeros(16000, dtype=np.float32), 16000)
    manifest = tmp_path / "manifest.csv"
    digest = hashlib.sha256(wav.read_bytes()).hexdigest()
    fields = ["path", "label", "category", "speaker_id", "split", "source", "license", "license_url", "license_reviewed", "audio_sha256"]
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(fields)
        writer.writerow(["clip.wav", "positive", "positive", "voice-a", "train", "fixture", "unknown", "https://example.test/license", "no", digest])
    with pytest.raises(ValueError, match="not marked its license reviewed"):
        load_manifest(manifest)


def test_manifest_checks_audio_integrity_hash(tmp_path):
    wav = tmp_path / "clip.wav"
    sf.write(str(wav), np.zeros(16000, dtype=np.float32), 16000)
    manifest = tmp_path / "manifest.csv"
    fields = ["path", "label", "category", "speaker_id", "split", "source", "license", "license_url", "license_reviewed", "audio_sha256"]
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(fields)
        writer.writerow(["clip.wav", "positive", "positive", "voice-a", "train", "fixture", "CC0", "https://example.test/license", "yes", "0" * 64])
    with pytest.raises(ValueError, match="SHA-256 mismatch"):
        load_manifest(manifest)
