"""Consent-gated, local-only microphone recording for human AMORA data."""

import argparse
import datetime as dt
import hashlib
import json
import re
import uuid
from pathlib import Path

import numpy as np
import soundfile as sf


SAMPLE_RATE = 16000
CODE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{1,63}$")


def _yes(prompt):
    return input(prompt + " [yes/no]: ").strip().lower() in ("yes", "y")


def _sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _required_code(prompt):
    value = input(prompt).strip()
    if not CODE.fullmatch(value):
        raise ValueError("Use a non-identifying code (letters, numbers, _ or - only).")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default="data/human-recordings")
    parser.add_argument("--clips", type=int, default=10)
    parser.add_argument("--seconds", type=float, default=3.0)
    parser.add_argument("--label", choices=("positive", "negative"), default="positive")
    parser.add_argument("--category", default="positive", help="For negatives, use hard_negative or phonetic_confusable.")
    parser.add_argument("--phrase", default="AMORA", help="Exact phrase for this take; do not include a real name.")
    args = parser.parse_args()
    if args.clips < 1 or args.seconds < 0.5:
        parser.error("--clips must be positive and --seconds must be at least 0.5")
    if args.label == "positive" and args.category != "positive":
        parser.error("Positive recordings must use category=positive")
    if args.label == "negative" and args.category not in ("hard_negative", "phonetic_confusable"):
        parser.error("Negative category must be hard_negative or phonetic_confusable")

    print("Recordings stay on this Mac. Names/contact details are neither requested nor stored.")
    if not _yes("Do you consent to recording these clips?"):
        raise SystemExit("Recording stopped: recording consent not granted.")
    if not _yes("Do you consent to local evaluation of these clips?"):
        raise SystemExit("Recording stopped: local evaluation consent not granted.")
    if not _yes("Do you separately grant use of these clips to train an internal AMORA model?"):
        raise SystemExit("Recording stopped: model-training consent not granted.")
    if not _yes("Do you separately grant uploading or external sharing of recordings? Answer no to keep them local."):
        external_sharing = False
    else:
        external_sharing = True

    speaker = _required_code("Non-identifying speaker code (stable across sessions)")
    mic = input("Microphone/device description (no serial number): ").strip()
    distance = input("Speaking distance (e.g. 0.5 m): ").strip()
    accent = input("Optional broad accent/language label (or leave blank): ").strip()
    environment = input("Background condition (quiet, speech, music, household, outdoor, etc.): ").strip()
    if not all((mic, distance, environment)):
        raise ValueError("Microphone, distance, and background condition are required.")

    try:
        import sounddevice as sd
    except ImportError as exc:
        raise SystemExit("Microphone recording requires the optional 'sounddevice' dependency.") from exc

    root = Path(args.root).resolve()
    session = "session-" + uuid.uuid4().hex[:12]
    folder = root / speaker / session
    folder.mkdir(parents=True, exist_ok=False)
    now = dt.datetime.now(dt.timezone.utc)
    consent_id = "consent-" + uuid.uuid4().hex
    consent = {
        "consent_id": consent_id,
        "speaker_id": speaker,
        "consented_at_utc": now.isoformat(),
        "recording": True,
        "local_evaluation": True,
        "internal_model_training": True,
        "external_sharing": external_sharing,
        "retention_until": input("Retention end date (YYYY-MM-DD or 'until withdrawal'): ").strip(),
        "consent_scope_version": "amora-local-recording-v1",
    }
    ledger = root / "local-consent-ledger.jsonl"
    ledger.parent.mkdir(parents=True, exist_ok=True)
    with ledger.open("a", encoding="utf-8") as stream:
        stream.write(json.dumps(consent, sort_keys=True) + "\n")

    for index in range(args.clips):
        input("Press Enter to record clip %d/%d; then say: %s " % (index + 1, args.clips, args.phrase))
        audio = sd.rec(round(args.seconds * SAMPLE_RATE), samplerate=SAMPLE_RATE, channels=1, dtype="float32")
        sd.wait()
        wav_path = folder / ("take-%03d.wav" % (index + 1))
        # Exclusive creation protects earlier takes if a session directory was copied unexpectedly.
        with wav_path.open("xb") as stream:
            sf.write(stream, np.asarray(audio[:, 0], dtype=np.float32), SAMPLE_RATE, format="WAV", subtype="PCM_16")
        print("Reviewing the take now.")
        sd.play(audio, SAMPLE_RATE)
        sd.wait()
        approved = _yes("Did an independent reviewer confirm the label/pronunciation and audio quality?")
        onset = ""
        if args.label == "positive":
            onset = input("Reviewed event onset in seconds (blank if unknown): ").strip()
            if onset:
                onset = float(onset)
                if not 0 <= onset < args.seconds:
                    raise ValueError("Event onset must fall within the recording.")
        metadata = {
            "schema_version": 1,
            "audio_path": wav_path.name,
            "audio_sha256": _sha256(wav_path),
            "sample_rate_hz": SAMPLE_RATE,
            "label": args.label,
            "category": args.category,
            "phrase": args.phrase,
            "speaker_id": speaker,
            "session_id": session,
            "consent_id": consent_id,
            "consent_scope_version": consent["consent_scope_version"],
            "recorded_at_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
            "microphone": mic,
            "distance": distance,
            "accent_language": accent,
            "background_condition": environment,
            "review_approved": approved,
            "event_start_seconds": onset,
            "external_sharing_allowed": external_sharing,
        }
        sidecar = wav_path.with_suffix(".json")
        with sidecar.open("x", encoding="utf-8") as stream:
            json.dump(metadata, stream, indent=2)
            stream.write("\n")
        print("Saved %s (%s)." % (wav_path, "approved for ingestion" if approved else "retained pending review"))


if __name__ == "__main__":
    main()
