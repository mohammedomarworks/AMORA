"""Download a single explicitly licensed asset and verify an expected digest."""

import argparse
import hashlib
import os
import tempfile
import urllib.request
from pathlib import Path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("url", help="HTTPS URL from the dataset's official source")
    parser.add_argument("output")
    checksums = parser.add_mutually_exclusive_group(required=True)
    checksums.add_argument("--sha256", help="Expected SHA-256 published by the asset owner")
    checksums.add_argument("--md5", help="Expected official MD5; use only if the publisher supplies no SHA-256")
    parser.add_argument("--license", required=True, help="License identifier recorded into sidecar provenance JSON")
    parser.add_argument("--source", required=True, help="Dataset name and source page")
    args = parser.parse_args()
    if not args.url.startswith("https://"):
        parser.error("Only HTTPS downloads are accepted")
    expected = args.sha256 or args.md5
    algorithm = "sha256" if args.sha256 else "md5"
    if len(expected) != (64 if algorithm == "sha256" else 32):
        parser.error("Expected %s digest has the wrong length" % algorithm.upper())
    target = Path(args.output)
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        parser.error("refusing to overwrite existing output: %s" % target)
    sidecar = target.with_suffix(target.suffix + ".provenance.txt")
    if sidecar.exists():
        parser.error("refusing to overwrite existing sidecar: %s" % sidecar)
    digest = hashlib.sha256()
    secondary = hashlib.new(algorithm)
    temp_path = None
    try:
        with urllib.request.urlopen(args.url, timeout=60) as response:
            if not response.geturl().startswith("https://"):
                raise ValueError("Download redirected away from HTTPS")
            with tempfile.NamedTemporaryFile(dir=str(target.parent), delete=False) as temp:
                temp_path = temp.name
                total = 0
                while True:
                    block = response.read(1024 * 1024)
                    if not block:
                        break
                    temp.write(block)
                    digest.update(block)
                    secondary.update(block)
                    total += len(block)
                    if total % (100 * 1024 * 1024) < len(block):
                        print("Downloaded %.1f MiB" % (total / (1024.0 * 1024.0)), flush=True)
        observed = digest.hexdigest()
        observed_selected = secondary.hexdigest()
        if observed_selected.lower() != expected.lower():
            raise ValueError("%s mismatch: expected %s, got %s" % (algorithm, expected, observed_selected))
        os.replace(temp_path, str(target))
        temp_path = None
        sidecar.write_text("source=%s\nurl=%s\nlicense=%s\n%s=%s\nsha256=%s\n" % (
            args.source, args.url, args.license, algorithm, observed_selected, observed,
        ), encoding="utf-8")
        print("Verified %s (%s)" % (target, observed))
    finally:
        if temp_path and os.path.exists(temp_path):
            os.remove(temp_path)


if __name__ == "__main__":
    main()
