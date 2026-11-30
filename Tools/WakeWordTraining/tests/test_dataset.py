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
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "split", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256"]
    rows = [
        ["clip.wav", "positive", "positive", "same-speaker", "speaker:same-speaker", "train", "fixture", "https://example.test/source", "clip.wav", "fixture", "CC0", "https://example.test/license", "yes", digest],
        ["clip.wav", "negative", "speech", "same-speaker", "speaker:same-speaker", "test", "fixture", "https://example.test/source", "clip.wav", "fixture", "CC0", "https://example.test/license", "yes", digest],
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
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "split", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256"]
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(fields)
        writer.writerow(["clip.wav", "positive", "positive", "voice-a", "voice-a", "train", "fixture", "https://example.test/source", "clip.wav", "fixture", "unknown", "https://example.test/license", "no", digest])
    with pytest.raises(ValueError, match="not marked its license reviewed"):
        load_manifest(manifest)


def test_unknown_speaker_uses_source_group_without_inventing_speaker_id(tmp_path):
    wav = tmp_path / "clip.wav"
    sf.write(str(wav), np.zeros(16000, dtype=np.float32), 16000)
    manifest = tmp_path / "manifest.csv"
    digest = hashlib.sha256(wav.read_bytes()).hexdigest()
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "split", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256"]
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(fields)
        writer.writerow(["clip.wav", "negative", "speech", "", "recording:book-1", "test", "fixture", "https://example.test/source", "book-1", "fixture", "CC0", "https://example.test/license", "yes", digest])
    assert load_manifest(manifest)[0]["speaker_id"] == ""


def test_manifest_rejects_source_group_leakage_without_speaker_ids(tmp_path):
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "split", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256"]
    rows = []
    for name, split in (("first.wav", "train"), ("second.wav", "test")):
        wav = tmp_path / name
        sf.write(str(wav), np.random.default_rng(1).normal(0, 0.01, 16000).astype(np.float32), 16000)
        rows.append([name, "negative", "speech", "", "source:book-recording-1", split, "fixture", "https://example.test/source", name, "fixture", "CC0", "https://example.test/license", "yes", hashlib.sha256(wav.read_bytes()).hexdigest()])
    manifest = tmp_path / "manifest.csv"
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(fields)
        writer.writerows(rows)
    with pytest.raises(ValueError, match="Speaker/source group leakage"):
        load_manifest(manifest)


def test_manifest_rejects_session_leakage(tmp_path):
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "session_id", "split", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256"]
    rows = []
    for index, split in enumerate(("train", "test")):
        name = "clip-%d.wav" % index
        wav = tmp_path / name
        sf.write(str(wav), np.zeros(16000, dtype=np.float32), 16000)
        rows.append([name, "negative", "speech", "speaker-%d" % index, "source-%d" % index, "same-session", split, "fixture", "https://example.test/source", name, "fixture", "CC0", "https://example.test/license", "yes", hashlib.sha256(wav.read_bytes()).hexdigest()])
    manifest = tmp_path / "manifest.csv"
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(fields)
        writer.writerows(rows)
    with pytest.raises(ValueError, match="session leakage"):
        load_manifest(manifest)


def test_manifest_checks_audio_integrity_hash(tmp_path):
    wav = tmp_path / "clip.wav"
    sf.write(str(wav), np.zeros(16000, dtype=np.float32), 16000)
    manifest = tmp_path / "manifest.csv"
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "split", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256"]
    with manifest.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(fields)
        writer.writerow(["clip.wav", "positive", "positive", "voice-a", "voice-a", "train", "fixture", "https://example.test/source", "clip.wav", "fixture", "CC0", "https://example.test/license", "yes", "0" * 64])
    with pytest.raises(ValueError, match="SHA-256 mismatch"):
        load_manifest(manifest)
