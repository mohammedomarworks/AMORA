import hashlib
import json
import csv
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf

from amora_wakeword.dataset import _check_speaker_disjoint, write_manifest
from amora_wakeword.speaker_splits import (
    SPLIT_COUNTS,
    assign_speakers,
    claim_test_evaluation,
    create_test_release,
    load_plan,
    lock_test_manifest,
    validate_manifest_splits,
    verify_locked_test_manifest,
    write_plan,
)


def _sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _roster():
    return ["accept-spk-%02d" % index for index in range(50)]


def _acceptance_manifest(tmp_path):
    assignments = assign_speakers(_roster(), seed=1701)
    rows = []
    for index, (speaker, split) in enumerate(sorted(assignments.items())):
        audio_path = tmp_path / ("clip-%02d.wav" % index)
        signal = np.random.default_rng(index).normal(0.0, 0.02, 16000).astype(np.float32)
        sf.write(audio_path, signal, 16000, subtype="PCM_16")
        rows.append({
            "path": audio_path.name,
            "label": "positive",
            "category": "positive",
            "speaker_id": speaker,
            "source_group_id": "human-speaker:%s" % speaker,
            "session_id": "accept-session-%02d" % index,
            "split": split,
            "source": "human_recording",
            "source_url": "local-consent://consent-%02d" % index,
            "source_asset_id": "clip-%02d" % index,
            "attribution": "participant recording",
            "license": "participant-granted internal use",
            "license_url": "local-consent://internal-model-training",
            "license_reviewed": "yes",
            "audio_sha256": _sha(audio_path),
            "consent_id": "consent-%02d" % index,
        })
    manifest = tmp_path / "acceptance.csv"
    write_manifest(rows, manifest)
    return manifest, assignments


def test_exact_speaker_counts_are_deterministic():
    first = assign_speakers(_roster(), seed=42)
    second = assign_speakers(list(reversed(_roster())), seed=42)
    assert first == second
    assert {split: list(first.values()).count(split) for split in SPLIT_COUNTS} == SPLIT_COUNTS


def test_six_pilot_assignments_are_separate_and_sessions_are_unique():
    roster_path = Path(__file__).resolve().parents[1] / "REMOTE_RECORDING_KIT" / "PILOT_SPEAKER_SESSIONS.csv"
    with roster_path.open("r", newline="", encoding="utf-8") as stream:
        rows = list(csv.DictReader(stream))
    assert len(rows) == 6
    assert len({row["speaker_id"] for row in rows}) == 6
    sessions = [row[key] for row in rows for key in ("session_1_id", "session_2_id")]
    assert len(sessions) == 12
    assert len(set(sessions)) == 12
    assert all(row["speaker_id"].startswith("pilot-spk-") for row in rows)


def test_duplicate_ids_are_rejected():
    roster = _roster()
    roster[-1] = roster[0]
    with pytest.raises(ValueError, match="Duplicate speaker IDs"):
        assign_speakers(roster)


def test_missing_planned_speakers_are_rejected():
    assignments = assign_speakers(_roster())
    one_speaker = next(iter(assignments))
    row = {
        "speaker_id": one_speaker,
        "source": "human_recording",
        "split": assignments[one_speaker],
        "source_group_id": "group-1",
        "session_id": "session-1",
        "audio_sha256": "a" * 64,
    }
    with pytest.raises(ValueError, match="missing planned speakers"):
        validate_manifest_splits([row], assignments, require_all=True)


@pytest.mark.parametrize(
    ("first", "second", "message"),
    [
        ({"speaker_id": "speaker-a"}, {"speaker_id": "speaker-a"}, "Speaker leakage"),
        ({"source_group_id": "shared"}, {"source_group_id": "shared"}, "source group leakage"),
        ({"session_id": "shared"}, {"session_id": "shared"}, "session leakage"),
        ({"audio_sha256": "f" * 64}, {"audio_sha256": "f" * 64}, "Identical audio files leak"),
    ],
)
def test_cross_split_leakage_is_rejected(first, second, message):
    rows = []
    for index, split in enumerate(("train", "test")):
        row = {
            "speaker_id": "speaker-%d" % index,
            "source_group_id": "group-%d" % index,
            "session_id": "session-%d" % index,
            "audio_sha256": str(index) * 64,
            "split": split,
        }
        row.update(first if index == 0 else second)
        rows.append(row)
    with pytest.raises(ValueError, match=message):
        _check_speaker_disjoint(rows)


def test_session_id_cannot_be_reused_for_another_speaker():
    rows = [
        {"speaker_id": "speaker-a", "source_group_id": "group-a", "session_id": "session-shared", "audio_sha256": "a" * 64, "split": "train"},
        {"speaker_id": "speaker-b", "source_group_id": "group-b", "session_id": "session-shared", "audio_sha256": "b" * 64, "split": "train"},
    ]
    with pytest.raises(ValueError, match="session leakage.*reused by multiple speakers"):
        _check_speaker_disjoint(rows)


def test_plan_integrity_lock_detects_changes(tmp_path):
    plan_path = tmp_path / "plan.csv"
    write_plan(_roster(), plan_path, seed=5)
    assert load_plan(plan_path)
    plan_path.chmod(0o644)
    with plan_path.open("a", encoding="utf-8") as stream:
        stream.write("tamper,train\n")
    with pytest.raises(ValueError, match="changed after it was locked"):
        load_plan(plan_path)


def test_locked_manifest_detects_modification(tmp_path):
    manifest, assignments = _acceptance_manifest(tmp_path)
    plan = tmp_path / "plan.csv"
    write_plan(_roster(), plan)
    test_lock = tmp_path / "test-lock.json"
    record = lock_test_manifest(manifest, plan, test_lock)
    assert record["locked_test_speaker_count"] == 20
    assert record["threshold_tuning_allowed"] is False
    assert verify_locked_test_manifest(manifest, plan, test_lock) == record
    with pytest.raises(FileExistsError, match="Locked test record"):
        lock_test_manifest(manifest, plan, tmp_path / "second-test-lock.json")
    manifest.chmod(0o644)
    with manifest.open("a", encoding="utf-8") as stream:
        stream.write("\n")
    with pytest.raises(ValueError, match="changed after it was frozen"):
        verify_locked_test_manifest(manifest, plan, test_lock)


def test_test_release_freezes_validation_threshold_and_one_time_claim(tmp_path):
    manifest, assignments = _acceptance_manifest(tmp_path)
    plan = tmp_path / "plan.csv"
    write_plan(_roster(), plan)
    test_lock = tmp_path / "test-lock.json"
    lock_test_manifest(manifest, plan, test_lock)

    checkpoint = tmp_path / "checkpoint.pt"
    checkpoint.write_bytes(b"fixed checkpoint")
    validation_report = tmp_path / "validation.json"
    validation_report.write_text(json.dumps({
        "split": "validation",
        "manifest_sha256": "b" * 64,
        "checkpoint_sha256": _sha(checkpoint),
        "thresholds": [{"threshold": 0.8}, {"threshold": 0.9}],
    }))
    release = tmp_path / "test-release.json"
    frozen = create_test_release(validation_report, 0.9, checkpoint, manifest, plan, test_lock, release)
    assert frozen["threshold"] == 0.9
    claim = tmp_path / "test.claimed"
    with pytest.raises(ValueError, match="frozen to the validation-selected value"):
        claim_test_evaluation(release, checkpoint, manifest, test_lock, 0.8, claim)
    claim_test_evaluation(release, checkpoint, manifest, test_lock, 0.9, claim)
    with pytest.raises(ValueError, match="already been claimed"):
        claim_test_evaluation(release, checkpoint, manifest, test_lock, 0.9, claim)
    with pytest.raises(FileExistsError, match="test release"):
        create_test_release(validation_report, 0.8, checkpoint, manifest, plan, test_lock, tmp_path / "second-release.json")

