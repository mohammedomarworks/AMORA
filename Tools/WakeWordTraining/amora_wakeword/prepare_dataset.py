"""Assign reproducible speaker-disjoint splits to a curated input manifest."""

import argparse
import csv
import os
from pathlib import Path

from .config import load_config
from .dataset import assign_split, sha256_file, write_manifest


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("input_csv", help="Curated CSV with path,label,source_group_id,source,license")
    parser.add_argument("output_csv", help="Output CSV, normally data/manifest.csv")
    parser.add_argument("--config", default="config.yaml")
    parser.add_argument("--seed", type=int)
    parser.add_argument("--train", type=float)
    parser.add_argument("--validation", type=float)
    args = parser.parse_args()
    config = load_config(args.config)
    seed = args.seed if args.seed is not None else int(config["project"]["seed"])
    train_fraction = args.train if args.train is not None else float(config["project"]["split"]["train"])
    validation_fraction = args.validation if args.validation is not None else float(config["project"]["split"]["validation"])
    if train_fraction <= 0 or validation_fraction <= 0 or train_fraction + validation_fraction >= 1:
        raise ValueError("train and validation proportions must be positive and sum to less than 1")
    source = Path(args.input_csv).resolve()
    output = Path(args.output_csv).resolve()
    rows = []
    with source.open("r", newline="", encoding="utf-8") as stream:
        reader = csv.DictReader(stream)
        required = {"path", "label", "category", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed"}
        if not required.issubset(set(reader.fieldnames or [])):
            raise ValueError("Input columns required: %s" % ", ".join(sorted(required)))
        for row in reader:
            audio_path = (source.parent / row["path"]).resolve()
            if not audio_path.is_file():
                raise FileNotFoundError(audio_path)
            if row["label"] not in ("positive", "negative"):
                raise ValueError("label must be positive or negative")
            if not row["category"].strip():
                raise ValueError("Every audio item needs an audio category")
            if not row["license"].strip() or not row["source"].strip():
                raise ValueError("Every audio item needs source and license provenance")
            if row["license_reviewed"].strip().lower() not in ("yes", "true", "approved"):
                raise ValueError("Unreviewed license for %s; do not train until reviewed" % row["path"])
            if not row["license_url"].startswith("https://"):
                raise ValueError("Each item needs an HTTPS license URL")
            if not row.get("source_group_id"):
                if row.get("speaker_id"):
                    row["source_group_id"] = row["speaker_id"]
                else:
                    row["source_group_id"] = "source:%s" % row["source_asset_id"]
            row["path"] = os.path.relpath(str(audio_path), str(output.parent))
            row["audio_sha256"] = sha256_file(audio_path)
            row["split"] = assign_split(row["source_group_id"], seed, train_fraction, validation_fraction)
            rows.append(row)
    counts = {}
    for row in rows:
        key = "%s/%s" % (row["split"], row["label"])
        counts[key] = counts.get(key, 0) + 1
    for split in ("train", "validation", "test"):
        if any(not counts.get("%s/%s" % (split, label), 0) for label in ("positive", "negative")):
            raise ValueError(
                "%s split lacks a class after speaker grouping; add more independent speakers/sources "
                "or adjust split proportions" % split
            )
    write_manifest(rows, output)
    print("Wrote %d rows to %s" % (len(rows), output))
    for key in sorted(counts):
        print("%s: %d" % (key, counts[key]))


if __name__ == "__main__":
    main()
