import csv
import hashlib
import json
import zipfile

import numpy as np
import soundfile as sf

from amora_wakeword.dataset import REQUIRED_FIELDS, load_manifest
from amora_wakeword.recovery import recover_manifest_with_archive


def test_archive_recovery_is_hash_verified_and_idempotent(tmp_path):
    drive = tmp_path / "drive"
    drive.mkdir()
    originals = tmp_path / "originals"
    originals.mkdir()
    rows = []
    for split in ("train", "validation", "test"):
        for label in ("positive", "negative"):
            name = "%s-%s.wav" % (split, label)
            path = originals / name
            sf.write(path, np.full(1600, 0.02 + len(rows) * 0.001, dtype=np.float32), 16000)
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            rows.append({
                "path": name,
                "label": label,
                "category": label,
                "speaker_id": "speaker-%s" % split if label == "positive" else "",
                "source_group_id": "group-%s-%s" % (split, label),
                "split": split,
                "source": "fixture",
                "source_url": "https://example.test/source",
                "source_asset_id": name,
                "attribution": "fixture attribution",
                "license": "CC0",
                "license_url": "https://example.test/license",
                "license_reviewed": "yes",
                "audio_sha256": digest,
            })
    canonical = tmp_path / "canonical.csv"
    manifest = tmp_path / "augmented.csv"
    fields = list(REQUIRED_FIELDS) + ["speaker_id"]
    for path in (canonical, manifest):
        with path.open("w", newline="", encoding="utf-8") as stream:
            writer = csv.DictWriter(stream, fieldnames=fields)
            writer.writeheader()
            writer.writerows(rows)

    archive_path = tmp_path / "prepared.zip"
    with zipfile.ZipFile(archive_path, "w") as archive:
        for path in originals.iterdir():
            archive.write(path, path.name)

    staging = drive / "RecoveryStaging" / "fixture"
    recovered, report = recover_manifest_with_archive(
        manifest, canonical, drive, archive_path, staging, expected_rows=6
    )
    assert len(load_manifest(recovered)) == 6
    assert report["missing_audio"] == 0
    assert report["unique_audio_hashes"] == 6
    recovered_again, report_again = recover_manifest_with_archive(
        manifest, canonical, drive, archive_path, staging, expected_rows=6
    )
    assert recovered_again == recovered
    assert report_again == report
    assert json.loads((staging / ("recovery-report-" + hashlib.sha256(manifest.read_bytes()).hexdigest()[:12] + ".json")).read_text()) == report
