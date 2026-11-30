import hashlib
import json

import numpy as np
import soundfile as sf

from amora_wakeword.dataset import load_manifest, write_manifest
from amora_wakeword.ingest_human_recordings import build_manifest, collect_recordings
from amora_wakeword.speaker_splits import assign_speakers, write_plan


def _sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def test_ingest_requires_consent_and_keeps_speaker_sessions_together(tmp_path):
    recording_root = tmp_path / "human-recordings"
    recording_root.mkdir()
    consent = {
        "consent_id": "consent-test-1",
        "speaker_id": "spk-test-1",
        "recording": True,
        "local_evaluation": True,
        "internal_model_training": True,
        "external_sharing": False,
    }
    (recording_root / "local-consent-ledger.jsonl").write_text(json.dumps(consent) + "\n")
    for index, session in enumerate(("session-a", "session-b")):
        folder = recording_root / "spk-test-1" / session
        folder.mkdir(parents=True)
        wav = folder / "take-001.wav"
        signal = np.random.default_rng(index).normal(0, 0.01, 24000).astype(np.float32)
        sf.write(str(wav), signal, 16000, subtype="PCM_16")
        metadata = {
            "audio_path": wav.name,
            "audio_sha256": _sha(wav),
            "label": "positive",
            "category": "positive",
            "speaker_id": "spk-test-1",
            "session_id": session,
            "consent_id": "consent-test-1",
            "microphone": "fixture mic",
            "distance": "0.5 m",
            "background_condition": "quiet",
            "review_approved": True,
            "event_start_seconds": 0.2,
        }
        wav.with_suffix(".json").write_text(json.dumps(metadata))

    assignments = assign_speakers(["spk-test-1"] + ["spk-extra-%02d" % index for index in range(49)])
    additions = collect_recordings(recording_root, tmp_path, assignments)
    assert len(additions) == 2
    assert {row["split"] for row in additions}.__len__() == 1
    assert {row["session_id"] for row in additions} == {"session-a", "session-b"}
    assert additions[0]["source_url"].startswith("local-consent://")


def test_build_manifest_adds_human_recordings_without_editing_base(tmp_path):
    base_audio = tmp_path / "negative.wav"
    sf.write(str(base_audio), np.zeros(16000, dtype=np.float32), 16000, subtype="PCM_16")
    base = tmp_path / "base.csv"
    base_row = {
        "path": base_audio.name,
        "label": "negative",
        "category": "speech",
        "speaker_id": "",
        "source_group_id": "base-source",
        "split": "train",
        "source": "fixture",
        "source_url": "https://example.test/source",
        "source_asset_id": "negative.wav",
        "attribution": "fixture",
        "license": "CC0",
        "license_url": "https://example.test/license",
        "license_reviewed": "yes",
        "audio_sha256": _sha(base_audio),
    }
    write_manifest([base_row], base)
    old_bytes = base.read_bytes()

    root = tmp_path / "human-recordings"
    speakers = ["spk-one"] + ["spk-%02d" % index for index in range(49)]
    plan_path = tmp_path / "speaker-plan.csv"
    assignments = write_plan(speakers, plan_path)
    consent_records = []
    for index, speaker in enumerate(speakers):
        session = "%s-s1" % speaker
        folder = root / "incoming" / speaker / session
        folder.mkdir(parents=True)
        consent_id = "consent-%03d" % index
        consent_records.append({"consent_id": consent_id, "speaker_id": speaker, "recording": True, "local_evaluation": True, "internal_model_training": True})
        wav = folder / "take.wav"
        sf.write(str(wav), np.random.default_rng(index + 20).normal(0, 0.01, 24000).astype(np.float32), 16000, subtype="PCM_16")
        wav.with_suffix(".json").write_text(json.dumps({
            "audio_path": wav.name,
            "audio_sha256": _sha(wav),
            "label": "positive",
            "category": "positive",
            "speaker_id": speaker,
            "session_id": session,
            "consent_id": consent_id,
            "microphone": "fixture mic",
            "distance": "0.5 m",
            "background_condition": "quiet",
            "review_approved": True,
            "event_start_seconds": 0.2,
        }))
    (root / "local-consent-ledger.jsonl").write_text("".join(json.dumps(row) + "\n" for row in consent_records))
    output = tmp_path / "with-human.csv"
    build_manifest(base, root, output, plan_path, "config.yaml")
    assert base.read_bytes() == old_bytes
    result = load_manifest(output)
    assert len(result) == 51
    human = next(row for row in result if row["source"] == "human_recording")
    assert human["speaker_id"] in assignments
    assert human["split"] == assignments[human["speaker_id"]]

    # Additional sessions from an existing speaker are accepted and remain in
    # that speaker's previously assigned split.
    folder2 = root / "incoming" / "spk-one" / "spk-one-s2"
    folder2.mkdir(parents=True)
    wav2 = folder2 / "take.wav"
    sf.write(str(wav2), np.random.default_rng(17).normal(0, 0.01, 24000).astype(np.float32), 16000, subtype="PCM_16")
    (folder2 / "take.json").write_text(json.dumps({
        "audio_path": wav2.name,
        "audio_sha256": _sha(wav2),
        "label": "positive",
        "category": "positive",
        "speaker_id": "spk-one",
        "session_id": "spk-one-s2",
        "consent_id": "consent-000",
        "microphone": "fixture mic",
        "distance": "0.5 m",
        "background_condition": "quiet",
        "review_approved": True,
        "event_start_seconds": 0.2,
    }))
    second_output = tmp_path / "with-human-again.csv"
    build_manifest(output, root, second_output, plan_path, "config.yaml")
    result2 = load_manifest(second_output)
    assert len(result2) == len(result) + 1
    human_rows = [row for row in result2 if row["source"] == "human_recording"]
    assert {row["session_id"] for row in human_rows if row["speaker_id"] == "spk-one"} == {"spk-one-s1", "spk-one-s2"}
    assert len({row["split"] for row in human_rows if row["speaker_id"] == "spk-one"}) == 1
    assert {row["split"] for row in human_rows} == set(assignments.values())
    third_output = tmp_path / "with-human-third.csv"
    build_manifest(second_output, root, third_output, plan_path, "config.yaml")
    assert len(load_manifest(third_output)) == len(result2)  # Same recording root is idempotent.
