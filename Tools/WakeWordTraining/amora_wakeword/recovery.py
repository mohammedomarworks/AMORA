"""Recover an experiment by content hash while preserving Drive source files."""

import csv
import hashlib
import json
import zipfile
from collections import Counter, defaultdict
from pathlib import Path

from .dataset import load_manifest


AUDIO_SUFFIXES = {".wav", ".flac", ".mp3", ".m4a"}
PROVENANCE_FIELDS = ("source_group_id", "source_url", "source_asset_id", "attribution")


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _read_csv(path):
    with Path(path).open(newline="", encoding="utf-8") as stream:
        return list(csv.DictReader(stream))


def _copy_checked(source, destination, expected_hash):
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        if sha256_file(destination).lower() != expected_hash.lower():
            raise FileExistsError("Staged path exists with different content; preserving it: %s" % destination)
        return
    temporary = destination.with_name(destination.name + ".partial")
    if temporary.exists():
        raise FileExistsError("Recovery partial exists; preserving it: %s" % temporary)
    digest = hashlib.sha256()
    try:
        with source() as incoming, temporary.open("xb") as outgoing:
            while True:
                block = incoming.read(1024 * 1024)
                if not block:
                    break
                digest.update(block)
                outgoing.write(block)
        if digest.hexdigest().lower() != expected_hash.lower():
            raise ValueError("Recovered bytes do not match manifest checksum: %s" % destination.name)
        temporary.replace(destination)
    except Exception:
        # Keep a partial as evidence for diagnosis; never replace a prior file.
        raise


def recover_manifest_with_archive(
    manifest_path,
    canonical_manifest_path,
    drive_root,
    archive_path,
    staging_root,
    expected_rows=3354,
):
    """Stage audio by SHA-256 and rejoin provenance from canonical source records.

    Only new files are created below ``staging_root``. Existing Drive archives,
    manifests, reports, and staged assets are never overwritten.
    """
    manifest_path = Path(manifest_path)
    canonical_manifest_path = Path(canonical_manifest_path)
    drive_root = Path(drive_root)
    archive_path = Path(archive_path)
    staging_root = Path(staging_root)
    rows = _read_csv(manifest_path)
    canonical = _read_csv(canonical_manifest_path)
    source_manifest_sha = sha256_file(manifest_path)
    expected = {r.get("audio_sha256", "").strip().lower() for r in rows}
    if "" in expected:
        raise ValueError("Source manifest has blank audio SHA-256 values")
    audio_dir = staging_root / "audio_by_sha256"
    audio_dir.mkdir(parents=True, exist_ok=True)

    staged = {}
    for digest in expected:
        for path in audio_dir.glob(digest + ".*"):
            if path.is_file() and not path.name.endswith(".partial") and sha256_file(path).lower() == digest:
                staged[digest] = path
                break
    unresolved_audio = expected - set(staged)

    sources = {}
    if unresolved_audio:
        for path in drive_root.rglob("*"):
            if path.is_file() and path.suffix.lower() in AUDIO_SUFFIXES:
                try:
                    path.relative_to(staging_root)
                    continue
                except ValueError:
                    pass
                digest = sha256_file(path).lower()
                if digest in unresolved_audio:
                    sources.setdefault(digest, path)

    archive_sha = None
    archive_members = {}
    if unresolved_audio and archive_path.is_file():
        archive_sha = sha256_file(archive_path)
        with zipfile.ZipFile(archive_path) as archive:
            for member in archive.infolist():
                if member.is_dir() or Path(member.filename).suffix.lower() not in AUDIO_SUFFIXES:
                    continue
                with archive.open(member) as stream:
                    digest = hashlib.sha256()
                    for block in iter(lambda: stream.read(1024 * 1024), b""):
                        digest.update(block)
                key = digest.hexdigest().lower()
                if key in unresolved_audio and key not in sources:
                    archive_members.setdefault(key, member.filename)

    missing = []
    with zipfile.ZipFile(archive_path) if unresolved_audio and archive_path.is_file() else _NullContext() as archive:
        for digest in sorted(expected):
            if digest in staged:
                continue
            source = sources.get(digest)
            member = archive_members.get(digest)
            suffix = Path(source.name).suffix.lower() if source else Path(member or "audio.wav").suffix.lower()
            destination = audio_dir / (digest + suffix)
            if source is not None:
                _copy_checked(lambda p=source: p.open("rb"), destination, digest)
            elif member is not None:
                _copy_checked(lambda m=member: archive.open(m), destination, digest)
            else:
                missing.append(digest)
                continue
            staged[digest] = destination
    if missing:
        raise FileNotFoundError("Unresolved manifest audio SHA-256 values (%d): %s" % (len(missing), ", ".join(missing[:12])))

    canonical_by_hash = {r.get("audio_sha256", "").strip().lower(): r for r in canonical}
    positives_by_speaker = defaultdict(list)
    for row in canonical:
        if row.get("label") == "positive":
            positives_by_speaker[row.get("speaker_id", "")].append(row)
    exact_metadata = 0
    mixed_metadata = 0
    unresolved_provenance = []
    for row in rows:
        digest = row["audio_sha256"].strip().lower()
        row["path"] = (Path("audio_by_sha256") / staged[digest].name).as_posix()
        original = canonical_by_hash.get(digest)
        if original:
            exact_metadata += 1
            for field in PROVENANCE_FIELDS:
                row[field] = original[field]
            continue

        positive_parents = positives_by_speaker.get(row.get("speaker_id", ""), [])
        negative_sources = [
            item for item in canonical
            if item.get("label") == "negative"
            and item.get("source")
            and item["source"] in row.get("source", "")
        ]
        if not positive_parents or not negative_sources:
            unresolved_provenance.append(row.get("path", ""))
            continue
        positive_parent, negative_source = positive_parents[0], negative_sources[0]
        mixed_metadata += 1
        row["source_group_id"] = positive_parent["source_group_id"]
        row["source_url"] = positive_parent["source_url"] + "; " + negative_source["source_url"]
        row["source_asset_id"] = "sha256:" + digest
        row["attribution"] = positive_parent["attribution"] + "; mixed with: " + negative_source["attribution"]
        row["license"] = positive_parent["license"] + "; mixed with: " + negative_source["license"]
        row["license_url"] = positive_parent["license_url"] + "; " + negative_source["license_url"]
        row["license_reviewed"] = (
            "yes" if positive_parent["license_reviewed"] == negative_source["license_reviewed"] == "yes" else "no"
        )
    if unresolved_provenance:
        raise ValueError("Missing provenance for %d recovered rows: %s" % (len(unresolved_provenance), unresolved_provenance[:8]))
    if len(rows) != expected_rows:
        raise ValueError("Expected %d rows; found %d" % (expected_rows, len(rows)))

    output_manifest = staging_root / ("manifest.recovered-validated-" + source_manifest_sha[:12] + ".csv")
    if not output_manifest.exists():
        fields = list(dict.fromkeys(key for row in rows for key in row))
        with output_manifest.open("x", newline="", encoding="utf-8") as stream:
            writer = csv.DictWriter(stream, fieldnames=fields, extrasaction="ignore")
            writer.writeheader()
            writer.writerows(rows)
    validated_rows = load_manifest(output_manifest)

    split_counts = Counter((r["split"], r["label"]) for r in validated_rows)
    if not all(split_counts[(split, label)] for split in ("train", "validation", "test") for label in ("positive", "negative")):
        raise ValueError("Every split must contain positive and negative audio: %s" % dict(split_counts))
    if len({r["audio_sha256"].lower() for r in validated_rows}) != len(validated_rows):
        raise ValueError("Duplicate audio checksums found in recovered manifest")

    import soundfile as sf
    negative_hours = {}
    for split in ("train", "validation", "test"):
        seconds = sum(
            sf.info(r["audio_path"]).duration for r in validated_rows
            if r["split"] == split and r["label"] == "negative"
        )
        negative_hours[split] = round(seconds / 3600.0, 6)
    if negative_hours["validation"] <= 0 or negative_hours["test"] <= 0:
        raise ValueError("Validation and test must each have continuous negative audio")

    report = {
        "source_manifest": str(manifest_path),
        "source_manifest_sha256": source_manifest_sha,
        "canonical_manifest": str(canonical_manifest_path),
        "archive": str(archive_path),
        "archive_sha256": archive_sha,
        "staging_root": str(staging_root),
        "recovered_manifest": str(output_manifest),
        "rows": len(validated_rows),
        "exact_metadata_rejoins": exact_metadata,
        "augmentation_source_rejoins": mixed_metadata,
        "missing_audio": 0,
        "unique_audio_hashes": len({r["audio_sha256"].lower() for r in validated_rows}),
        "split_counts": {"%s/%s" % key: value for key, value in sorted(split_counts.items())},
        "negative_hours_by_split": negative_hours,
        "validator": "passed",
    }
    report_path = staging_root / ("recovery-report-" + source_manifest_sha[:12] + ".json")
    if report_path.exists():
        prior = json.loads(report_path.read_text(encoding="utf-8"))
        if archive_sha is None:
            # A complete staging directory needs no second 1.2 GB archive scan.
            report["archive_sha256"] = prior.get("archive_sha256")
        if prior != report:
            raise FileExistsError("Existing recovery report differs; preserving it: %s" % report_path)
    else:
        report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return output_manifest, report


class _NullContext:
    def __enter__(self):
        return None

    def __exit__(self, *args):
        return False
