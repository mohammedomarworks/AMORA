import csv
import hashlib
import json
from datetime import datetime, timezone
from pathlib import Path

import pytest

from amora_wakeword import pilot_review


SPEAKER_A = "pilot-spk-A"
SPEAKER_B = "pilot-spk-B"


def make_pilot(root, monkeypatch, consent_speakers=(SPEAKER_A,)):
    (root / "PILOT_ONLY_DO_NOT_TRAIN.txt").write_text("pilot only\n")
    review = root / "review"
    incoming = root / "incoming"
    review.mkdir()
    register = review / "independent-review-register.csv"
    headers = ["speaker_id", "session_id", "audio_filename", "file_size_bytes", "audio_sha256", "review_flags"]
    rows = []
    for speaker in (SPEAKER_A, SPEAKER_B):
        session = "pilot-sess-" + speaker + "-1"
        folder = incoming / speaker / session
        folder.mkdir(parents=True)
        filename = "Take-1.m4a"
        payload = (speaker + " audio bytes").encode()
        audio = folder / filename
        audio.write_bytes(payload)
        digest = hashlib.sha256(payload).hexdigest()
        rows.append({"speaker_id": speaker, "session_id": session, "audio_filename": filename,
                     "file_size_bytes": str(len(payload)), "audio_sha256": digest, "review_flags": "None"})
        consent_id = "consent-" + speaker
        (folder / "recording-log.csv").write_text(
            "audio_filename,consent_id\n" + filename + "," + consent_id + "\n")
    with register.open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=headers)
        writer.writeheader()
        writer.writerows(rows)
    ledger = []
    for speaker in consent_speakers:
        ledger.append({"consent_id": "consent-" + speaker, "speaker_id": speaker,
                       "recording": True, "local_evaluation": True, "retention_until": "2099-01-01",
                       "consent_scope_version": "amora-remote-recording-v1",
                       "consented_at_utc": "2026-01-01T00:00:00Z"})
    (root / "local-consent-ledger.jsonl").write_text("".join(json.dumps(x) + "\n" for x in ledger))
    monkeypatch.setattr(pilot_review, "_probe_duration", lambda _: 2.0)
    return root


def verified_reviewer(conflicts=(), reviewer_id="reviewer-1", authorized_items=(), reviewer_speaker_ids=()):
    return {"reviewer_id": reviewer_id, "participant_speaker_ids": list(conflicts),
            "reviewer_speaker_ids": list(reviewer_speaker_ids),
            "authorized_speaker_ids": sorted({item["speaker_id"] for item in authorized_items}),
            "authorized_recording_ids": [item["item_id"] for item in authorized_items],
            "identity_verified": True, "verified_by": "coordinator-verified-test-fixture",
            "verified_at_utc": "2026-11-01T00:00:00Z"}


def good_payload(action="APPROVE"):
    return {"phrase_confirmation": "AMORA_ONCE", "event_start_seconds": "0.42",
            "audio_quality": "ACCEPTABLE", "observations": "No issues observed", "action": action}


def test_consent_gate_exposes_only_verified_local_evaluation(tmp_path, monkeypatch):
    root = make_pilot(tmp_path, monkeypatch, consent_speakers=(SPEAKER_A,))
    queue = pilot_review.load_authorized_queue(root, today=__import__("datetime").date(2026, 11, 1))
    assert len(queue) == 1
    assert queue[0]["speaker_id"] == SPEAKER_A
    assert queue[0]["session_id"] == "pilot-sess-" + SPEAKER_A + "-1"


def test_consent_gate_fails_closed_on_wrong_scope_version(tmp_path, monkeypatch):
    root = make_pilot(tmp_path, monkeypatch)
    ledger_path = root / "local-consent-ledger.jsonl"
    consent = json.loads(ledger_path.read_text())
    consent["consent_scope_version"] = "unknown-version"
    ledger_path.write_text(json.dumps(consent) + "\n")
    assert pilot_review.load_authorized_queue(root) == []


def test_reviewer_cannot_review_own_speaker(tmp_path, monkeypatch):
    root = make_pilot(tmp_path, monkeypatch)
    item = pilot_review.load_authorized_queue(root)[0]
    with pytest.raises(pilot_review.ReviewerConflictError):
        pilot_review.validate_review_submission(
            item, verified_reviewer(authorized_items=(item,), reviewer_speaker_ids=(SPEAKER_A,)), good_payload())


def test_audio_is_not_served_without_a_verified_independent_reviewer(tmp_path, monkeypatch):
    root = make_pilot(tmp_path, monkeypatch)
    assert len(pilot_review.load_authorized_queue(root)) == 1  # Consent is valid.
    assert pilot_review.load_reviewable_queue(root) == []  # But no reviewer has been authorized.
    registry = root / "review" / "reviewer-registry.json"
    item = pilot_review.load_authorized_queue(root)[0]
    registry.write_text(json.dumps({"schema_version": 1, "reviewers": [verified_reviewer(authorized_items=(item,))]}))
    visible = pilot_review.load_reviewable_queue(root)
    assert len(visible) == 1
    assert pilot_review.allowed_reviewers(visible[0], pilot_review.load_verified_reviewers(registry))


def test_missing_review_fields_are_rejected(tmp_path, monkeypatch):
    root = make_pilot(tmp_path, monkeypatch)
    item = pilot_review.load_authorized_queue(root)[0]
    with pytest.raises(pilot_review.ReviewGateError, match="Missing review fields"):
        pilot_review.validate_review_submission(item, verified_reviewer(authorized_items=(item,)), {"action": "APPROVE"})


def test_approval_requires_valid_human_review_and_explicit_action(tmp_path, monkeypatch):
    root = make_pilot(tmp_path, monkeypatch)
    item = pilot_review.load_authorized_queue(root)[0]
    reviewer = verified_reviewer(authorized_items=(item,))
    record = pilot_review.validate_review_submission(
        item, reviewer, good_payload(), now=datetime(2026, 11, 1, tzinfo=timezone.utc))
    assert record["review_approved"] is True
    assert record["disposition"] == "APPROVE"
    spoofed = good_payload("PENDING")
    spoofed["review_approved"] = True
    pending = pilot_review.validate_review_submission(item, reviewer, spoofed)
    assert pending["review_approved"] is False
    bad = good_payload()
    bad["phrase_confirmation"] = "UNCLEAR"
    with pytest.raises(pilot_review.ReviewGateError, match="Approval requires"):
        pilot_review.validate_review_submission(item, reviewer, bad)


def test_unconsented_item_has_no_queue_or_audio_authorization(tmp_path, monkeypatch):
    root = make_pilot(tmp_path, monkeypatch, consent_speakers=())
    queue = pilot_review.load_authorized_queue(root)
    assert queue == []
    digest = hashlib.sha256((SPEAKER_A + " audio bytes").encode()).hexdigest()
    opaque_id = hashlib.sha256((SPEAKER_A + "\0pilot-sess-" + SPEAKER_A + "-1\0Take-1.m4a\0" + digest).encode()).hexdigest()
    authorized_by_id = {item["item_id"]: item for item in queue}
    assert opaque_id not in authorized_by_id


def test_reviewer_scope_is_limited_to_exact_target_recordings(tmp_path, monkeypatch):
    root = make_pilot(tmp_path, monkeypatch, consent_speakers=(SPEAKER_A, SPEAKER_B))
    items = pilot_review.load_authorized_queue(root)
    target = next(item for item in items if item["speaker_id"] == SPEAKER_A)
    other = next(item for item in items if item["speaker_id"] == SPEAKER_B)
    reviewer = verified_reviewer((), reviewer_id="pilot-reviewer-B", authorized_items=(target,))
    registry = root / "review" / "reviewer-registry.json"
    registry.write_text(json.dumps({"schema_version": 1, "reviewers": [reviewer]}))
    visible = pilot_review.load_reviewable_queue(root)
    assert [item["item_id"] for item in visible] == [target["item_id"]]
    assert other["item_id"] not in {item["item_id"] for item in visible}
    with pytest.raises(pilot_review.ReviewGateError, match="outside this reviewer"):
        pilot_review.validate_review_submission(other, pilot_review.load_verified_reviewers(registry)[0], good_payload())
