"""Frozen, exact-count speaker allocation and locked-test controls."""

import csv
import argparse
import hashlib
import json
import os
import random
import re
from pathlib import Path

SPLIT_COUNTS = {"train": 20, "validation": 10, "test": 20}
PLAN_FIELDS = ("speaker_id", "split", "seed")
SPEAKER_CODE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{1,63}$")


def _sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _hash_path(path):
    return Path(str(path) + ".sha256")


def assign_speakers(speaker_ids, seed=1701):
    """Return a deterministic 20/10/20 mapping for exactly 50 unique IDs."""
    ids = [str(value).strip() for value in speaker_ids]
    if len(ids) != sum(SPLIT_COUNTS.values()):
        raise ValueError("Acceptance plan requires exactly 50 speakers (20 train, 10 validation, 20 test)")
    if any(not value for value in ids):
        raise ValueError("Speaker IDs must not be blank")
    if any(not SPEAKER_CODE.fullmatch(value) for value in ids):
        raise ValueError("Speaker IDs must be anonymous codes using letters, numbers, _ or -")
    if len(set(ids)) != len(ids):
        raise ValueError("Duplicate speaker IDs in acceptance roster")
    ranked = sorted(ids)
    random.Random(int(seed)).shuffle(ranked)
    result = {}
    offset = 0
    for split, count in SPLIT_COUNTS.items():
        result.update({speaker: split for speaker in ranked[offset:offset + count]})
        offset += count
    return result


def write_plan(speaker_ids, output_path, seed=1701):
    """Create a new immutable-by-checksum split plan; never replace an existing one."""
    output = Path(output_path)
    lock_path = _hash_path(output)
    if output.exists() or lock_path.exists():
        raise FileExistsError("Refusing to replace an existing speaker plan or its hash lock")
    assignments = assign_speakers(speaker_ids, seed)
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("x", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=PLAN_FIELDS)
        writer.writeheader()
        for speaker_id in sorted(assignments):
            writer.writerow({"speaker_id": speaker_id, "split": assignments[speaker_id], "seed": int(seed)})
    digest = _sha256(output)
    with lock_path.open("x", encoding="ascii") as stream:
        stream.write(digest + "\n")
    try:
        output.chmod(0o444)
        lock_path.chmod(0o444)
    except OSError:
        pass
    return assignments


def load_plan(plan_path):
    path = Path(plan_path)
    lock_path = _hash_path(path)
    if not lock_path.is_file():
        raise ValueError("Speaker plan has no integrity lock: %s" % path)
    expected = lock_path.read_text(encoding="ascii").strip().lower()
    actual = _sha256(path)
    if expected != actual:
        raise ValueError("Speaker plan changed after it was locked")
    with path.open("r", newline="", encoding="utf-8") as stream:
        reader = csv.DictReader(stream)
        if not set(PLAN_FIELDS).issubset(reader.fieldnames or []):
            raise ValueError("Speaker plan needs speaker_id and split columns")
        assignments = {}
        seeds = set()
        for line, row in enumerate(reader, start=2):
            speaker = (row.get("speaker_id") or "").strip()
            split = (row.get("split") or "").strip()
            if not speaker or split not in SPLIT_COUNTS:
                raise ValueError("Invalid speaker assignment on line %d" % line)
            if speaker in assignments:
                raise ValueError("Duplicate speaker ID in plan: %s" % speaker)
            assignments[speaker] = split
            if row.get("seed", "").strip():
                seeds.add(row["seed"].strip())
        if len(seeds) > 1:
            raise ValueError("Speaker plan rows disagree on the deterministic seed")
    if len(assignments) != 50:
        raise ValueError("Locked speaker plan must contain exactly 50 speakers")
    counts = {split: sum(value == split for value in assignments.values()) for split in SPLIT_COUNTS}
    if counts != SPLIT_COUNTS:
        raise ValueError("Locked speaker plan counts must be exactly 20/10/20; got %s" % counts)
    return assignments


def plan_sha256(plan_path):
    load_plan(plan_path)
    return _sha256(plan_path)


def validate_manifest_splits(rows, assignments, require_all=True):
    """Check human rows against the plan and all leakage keys across every row."""
    from .dataset import _check_speaker_disjoint

    human_rows = [row for row in rows if row.get("source") == "human_recording"]
    found = set()
    for row in human_rows:
        speaker = (row.get("speaker_id") or "").strip()
        if not speaker or speaker not in assignments:
            raise ValueError("Human speaker is absent from the locked plan: %s" % (speaker or "<blank>"))
        found.add(speaker)
        if row.get("split") != assignments[speaker]:
            raise ValueError("Speaker %s is assigned to %s but row uses %s" % (speaker, assignments[speaker], row.get("split")))
    if require_all and found != set(assignments):
        missing = sorted(set(assignments) - found)
        raise ValueError("Acceptance cohort is missing planned speakers: %s" % ", ".join(missing[:8]))
    _check_speaker_disjoint(rows)
    return True


def lock_test_manifest(manifest_path, plan_path, lock_path):
    """Freeze a fully populated acceptance manifest; both files are create-only."""
    from .dataset import load_manifest

    manifest = Path(manifest_path)
    lock = Path(lock_path)
    issued_path = Path(str(manifest) + ".test-lock-issued")
    if lock.exists() or issued_path.exists():
        raise FileExistsError("Locked test record already exists: %s" % lock)
    assignments = load_plan(plan_path)
    rows = load_manifest(manifest, require_files=True)
    validate_manifest_splits(rows, assignments, require_all=True)
    test_speakers = {speaker for speaker, split in assignments.items() if split == "test"}
    if len(test_speakers) != 20:
        raise ValueError("Locked test must have exactly 20 speakers")
    record = {
        "schema_version": 1,
        "manifest_sha256": _sha256(manifest),
        "speaker_plan_sha256": plan_sha256(plan_path),
        "locked_test_speaker_count": len(test_speakers),
        "threshold_tuning_allowed": False,
        "evaluation_limit": 1,
    }
    lock.parent.mkdir(parents=True, exist_ok=True)
    with lock.open("x", encoding="utf-8") as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
    with issued_path.open("x", encoding="ascii") as stream:
        stream.write(_sha256(lock) + "\n")
    lock.chmod(0o444)
    issued_path.chmod(0o444)
    manifest.chmod(0o444)
    return record


def verify_locked_test_manifest(manifest_path, plan_path, lock_path):
    from .dataset import load_manifest

    manifest = Path(manifest_path)
    record = json.loads(Path(lock_path).read_text(encoding="utf-8"))
    issued_path = Path(str(manifest) + ".test-lock-issued")
    if not issued_path.is_file() or _sha256(lock_path) != issued_path.read_text(encoding="ascii").strip():
        raise ValueError("Locked-test record changed or is not the unique lock for this manifest")
    if record.get("threshold_tuning_allowed") is not False or record.get("evaluation_limit") != 1:
        raise ValueError("Invalid locked-test policy record")
    if record.get("manifest_sha256") != _sha256(manifest):
        raise ValueError("Locked test manifest changed after it was frozen")
    if record.get("speaker_plan_sha256") != plan_sha256(plan_path):
        raise ValueError("Speaker plan differs from the locked-test record")
    rows = load_manifest(manifest, require_files=True)
    validate_manifest_splits(rows, load_plan(plan_path), require_all=True)
    return record


def create_test_release(validation_report_path, threshold, checkpoint_path, manifest_path, plan_path, test_lock_path, release_path):
    """Freeze the validation-selected threshold and bind it to one locked test run."""
    from .dataset import load_manifest

    release_path = Path(release_path)
    integrity_path = _hash_path(release_path)
    issued_path = Path(str(test_lock_path) + ".release-issued")
    if release_path.exists() or integrity_path.exists() or issued_path.exists():
        raise FileExistsError("Refusing to overwrite a test release")
    validation = json.loads(Path(validation_report_path).read_text(encoding="utf-8"))
    if validation.get("split") != "validation":
        raise ValueError("Threshold must come from a validation report")
    available = {float(item["threshold"]) for item in validation.get("thresholds", [])}
    threshold = float(threshold)
    if threshold not in available:
        raise ValueError("Chosen threshold is not present in the validation report")
    lock = verify_locked_test_manifest(manifest_path, plan_path, test_lock_path)
    rows = load_manifest(manifest_path, require_files=True)
    test_speakers = {row["speaker_id"] for row in rows if row.get("source") == "human_recording" and row["split"] == "test"}
    if len(test_speakers) != 20:
        raise ValueError("Locked test must contain exactly 20 planned speakers")
    checkpoint = Path(checkpoint_path)
    if validation.get("checkpoint_sha256") != _sha256(checkpoint):
        raise ValueError("Validation report was not produced by the checkpoint being frozen")
    release = {
        "schema_version": 1,
        "threshold": threshold,
        "validation_report_sha256": _sha256(validation_report_path),
        "validation_manifest_sha256": validation.get("manifest_sha256"),
        "checkpoint_sha256": _sha256(checkpoint),
        "test_manifest_sha256": lock["manifest_sha256"],
        "test_lock_sha256": _sha256(test_lock_path),
        "speaker_plan_sha256": lock["speaker_plan_sha256"],
        "threshold_source": "validation",
        "evaluation_limit": 1,
    }
    release_path.parent.mkdir(parents=True, exist_ok=True)
    with release_path.open("x", encoding="utf-8") as stream:
        json.dump(release, stream, indent=2, sort_keys=True)
        stream.write("\n")
    with integrity_path.open("x", encoding="ascii") as stream:
        stream.write(_sha256(release_path) + "\n")
    with issued_path.open("x", encoding="ascii") as stream:
        stream.write(_sha256(release_path) + "\n")
    release_path.chmod(0o444)
    integrity_path.chmod(0o444)
    issued_path.chmod(0o444)
    return release


def claim_test_evaluation(release_path, checkpoint_path, manifest_path, test_lock_path, requested_threshold, claim_path):
    """Authorize exactly one test run; claim is exclusive and spent before scoring."""
    release_path = Path(release_path)
    expected_lock = _hash_path(release_path)
    if not expected_lock.is_file() or _sha256(release_path) != expected_lock.read_text(encoding="ascii").strip():
        raise ValueError("Test release is missing or changed after freezing")
    issued_path = Path(str(test_lock_path) + ".release-issued")
    if not issued_path.is_file() or _sha256(release_path) != issued_path.read_text(encoding="ascii").strip():
        raise ValueError("This release was not the single authorization issued for the locked test set")
    release = json.loads(release_path.read_text(encoding="utf-8"))
    if _sha256(checkpoint_path) != release["checkpoint_sha256"]:
        raise ValueError("Checkpoint differs from the validation-selected test release")
    if _sha256(manifest_path) != release["test_manifest_sha256"]:
        raise ValueError("Test manifest differs from the locked-test release")
    if _sha256(test_lock_path) != release["test_lock_sha256"]:
        raise ValueError("Locked-test record differs from the validation release")
    lock = json.loads(Path(test_lock_path).read_text(encoding="utf-8"))
    if lock.get("manifest_sha256") != release["test_manifest_sha256"] or lock.get("threshold_tuning_allowed") is not False:
        raise ValueError("Locked-test policy does not match the frozen release")
    if float(requested_threshold) != float(release["threshold"]):
        raise ValueError("Test threshold is frozen to the validation-selected value")
    claim = Path(claim_path)
    claim.parent.mkdir(parents=True, exist_ok=True)
    try:
        descriptor = os.open(str(claim), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o444)
    except FileExistsError as exc:
        raise ValueError("Locked test evaluation has already been claimed; do not rerun or retune") from exc
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        json.dump({"release_sha256": _sha256(release_path), "status": "claimed"}, stream, sort_keys=True)
        stream.write("\n")
    return release


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    plan_parser = commands.add_parser("create-plan", help="Create the fixed 20/10/20 plan from 50 speaker IDs")
    plan_parser.add_argument("--speaker-ids", required=True, help="CSV with a speaker_id column")
    plan_parser.add_argument("--output", required=True, help="New plan CSV; an adjacent .sha256 lock is written")
    plan_parser.add_argument("--seed", type=int, default=1701)
    lock_parser = commands.add_parser("lock-test", help="Lock a completed 50-speaker acceptance manifest")
    lock_parser.add_argument("--manifest", required=True)
    lock_parser.add_argument("--plan", required=True)
    lock_parser.add_argument("--output", required=True, help="New locked-test JSON record")
    release_parser = commands.add_parser("freeze-release", help="Bind a validation threshold to a one-time test run")
    release_parser.add_argument("--validation-report", required=True)
    release_parser.add_argument("--threshold", type=float, required=True)
    release_parser.add_argument("--checkpoint", required=True)
    release_parser.add_argument("--manifest", required=True)
    release_parser.add_argument("--plan", required=True)
    release_parser.add_argument("--test-lock", required=True)
    release_parser.add_argument("--output", required=True)
    args = parser.parse_args()
    if args.command == "create-plan":
        with Path(args.speaker_ids).open("r", newline="", encoding="utf-8-sig") as stream:
            reader = csv.DictReader(stream)
            if "speaker_id" not in (reader.fieldnames or []):
                raise ValueError("Speaker roster CSV must have a speaker_id column")
            ids = [row["speaker_id"] for row in reader]
        assign = write_plan(ids, args.output, args.seed)
        print("Wrote exact plan: 20 train, 10 validation, 20 test (%d speakers)" % len(assign))
    elif args.command == "lock-test":
        lock_test_manifest(args.manifest, args.plan, args.output)
        print("Locked the test manifest. Do not edit it or use test outcomes to tune.")
    elif args.command == "freeze-release":
        create_test_release(args.validation_report, args.threshold, args.checkpoint, args.manifest, args.plan, args.test_lock, args.output)
        print("Wrote immutable one-time test release; threshold is frozen to validation.")


if __name__ == "__main__":
    main()
