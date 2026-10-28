"""Fetch an immutable Kokoro model/voice snapshot for local TTS generation."""

import argparse
from pathlib import Path


REPOSITORY = "hexgrad/Kokoro-82M"
REVISION = "70bb171837b48bc81a57a8f5d63ea1e655c54ab6"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", default="data/kokoro-82m-70bb171")
    args = parser.parse_args()
    from huggingface_hub import snapshot_download

    path = snapshot_download(
        repo_id=REPOSITORY,
        revision=REVISION,
        local_dir=str(Path(args.output).resolve()),
    )
    print("Repository: %s" % REPOSITORY)
    print("Immutable revision: %s" % REVISION)
    print("Snapshot: %s" % path)
    print("Set AMORA_KOKORO_MODEL_DIR to this snapshot before synthesis.")


if __name__ == "__main__":
    main()
