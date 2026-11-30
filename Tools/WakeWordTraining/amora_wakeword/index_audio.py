"""Index an already-downloaded audio tree into provenance-aware manifest rows."""

import argparse
import csv
import os
import re
from pathlib import Path


EXTENSIONS = {".wav", ".flac", ".ogg", ".aiff", ".aif"}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("root", help="Extracted or curated audio directory")
    parser.add_argument("output_csv")
    parser.add_argument("--label", choices=("positive", "negative"), required=True)
    parser.add_argument("--category", required=True, help="speech, music, silence, environmental, household, etc.")
    parser.add_argument("--source", required=True)
    parser.add_argument("--source-url", required=True, help="Exact source page or source-asset URL")
    parser.add_argument("--attribution", required=True)
    parser.add_argument("--license", required=True)
    parser.add_argument("--license-url", required=True)
    parser.add_argument("--license-reviewed", choices=("yes", "no"), default="no")
    parser.add_argument("--speaker-depth", type=int, default=1,
                        help="Number of path components below root that form a disjoint source_group_id; 0 groups each file separately")
    parser.add_argument("--speaker-regex", help="Optional regex applied to each filename; capture group 1 is the speaker/group ID")
    parser.add_argument("--event-start-seconds", type=float, default=0.0)
    args = parser.parse_args()
    root = Path(args.root).resolve()
    output = Path(args.output_csv).resolve()
    if args.speaker_depth < 0:
        parser.error("--speaker-depth must be nonnegative")
    if not args.license_url.startswith("https://"):
        parser.error("--license-url must use HTTPS")
    if args.license_reviewed != "yes":
        parser.error("Review source and license terms before indexing this audio")
    files = sorted(path for path in root.rglob("*") if path.is_file() and path.suffix.lower() in EXTENSIONS)
    if not files:
        raise ValueError("No supported audio files found under %s" % root)
    output.parent.mkdir(parents=True, exist_ok=True)
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "source", "source_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "event_start_seconds"]
    with output.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields)
        writer.writeheader()
        for path in files:
            relative = path.relative_to(root)
            if args.speaker_regex:
                match = re.search(args.speaker_regex, path.name)
                if not match or not match.groups():
                    raise ValueError("speaker regex must match and contain capture group 1: %s" % path.name)
                speaker_id = match.group(1)
                source_group_id = "speaker:%s" % speaker_id
            elif args.speaker_depth == 0:
                speaker_id = ""
                source_group_id = "source:%s" % relative.as_posix()
            else:
                group = relative.parts[:args.speaker_depth]
                speaker_id = ""
                source_group_id = "source:%s" % "/".join(group)
            writer.writerow({
                "path": os.path.relpath(str(path), str(output.parent)),
                "label": args.label,
                "category": args.category,
                "speaker_id": speaker_id,
                "source_group_id": source_group_id,
                "source": args.source,
                "source_url": args.source_url,
                "source_asset_id": relative.as_posix(),
                "attribution": args.attribution,
                "license": args.license,
                "license_url": args.license_url,
                "license_reviewed": args.license_reviewed,
                "event_start_seconds": args.event_start_seconds if args.label == "positive" else "",
            })
    print("Indexed %d audio files from %s into %s" % (len(files), root, output))


if __name__ == "__main__":
    main()
