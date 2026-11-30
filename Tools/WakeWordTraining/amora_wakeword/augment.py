"""Create noisy/reverberant training-only positives from licensed manifests."""

import argparse
import csv
import hashlib
import os
import random
from pathlib import Path

import numpy as np
import soundfile as sf
from scipy.signal import fftconvolve

from .audio import load_mono_16k
from .dataset import sha256_file


def mix_at_snr(clean, noise, snr_db, rng):
    if len(noise) < len(clean):
        repeats = int(np.ceil(len(clean) / float(max(1, len(noise)))))
        noise = np.tile(noise, repeats)
    start = rng.randint(0, len(noise) - len(clean) + 1)
    noise = noise[start:start + len(clean)]
    clean_rms = np.sqrt(np.mean(clean ** 2) + 1e-12)
    noise_rms = np.sqrt(np.mean(noise ** 2) + 1e-12)
    scaled = noise * (clean_rms / (noise_rms * (10 ** (snr_db / 20.0))))
    result = clean + scaled
    peak = np.max(np.abs(result))
    return (result / max(1.0, peak)).astype(np.float32)


def convolve_room(clean, impulse):
    if not len(impulse):
        return clean
    impulse = impulse / max(1e-8, np.sqrt(np.sum(impulse ** 2)))
    reverberated = fftconvolve(clean, impulse, mode="full")[:len(clean)]
    return reverberated.astype(np.float32)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", default="data/manifest.csv")
    parser.add_argument("--noise-manifest", required=True, help="Licensed negative WAVs with speaker_id/source/license")
    parser.add_argument("--rir-manifest", help="Optional local licensed impulse response WAV manifest")
    parser.add_argument("--output", default="data/augmented")
    parser.add_argument("--output-manifest", help="Output manifest path; refuses to overwrite an existing file")
    parser.add_argument("--seed", type=int, default=1701)
    parser.add_argument("--copies", type=int, default=4)
    args = parser.parse_args()
    rng = np.random.RandomState(args.seed)
    py_rng = random.Random(args.seed)
    base = Path(args.manifest).resolve()
    output = Path(args.output).resolve()
    output_manifest = (Path(args.output_manifest).resolve() if args.output_manifest
                       else base.parent / "augmented-train.csv")
    if output_manifest.exists():
        raise FileExistsError("Refusing to overwrite augmented manifest: %s" % output_manifest)
    if output.exists() and any(output.iterdir()):
        raise FileExistsError("Augmentation output is not empty; use a new output folder: %s" % output)
    output.mkdir(parents=True, exist_ok=True)

    def read_rows(path):
        path = Path(path).resolve()
        with path.open("r", newline="", encoding="utf-8") as stream:
            rows = list(csv.DictReader(stream))
        for row in rows:
            row["audio_path"] = str((path.parent / row["path"]).resolve())
            if (not Path(row["audio_path"]).is_file() or not row.get("license") or not row.get("source")
                or not row.get("license_url") or row.get("license_reviewed", "").lower() not in ("yes", "true", "approved")):
                raise ValueError("All listed source files must exist and have provenance/license")
            expected_hash = row.get("audio_sha256")
            if expected_hash:
                digest = sha256_file(row["audio_path"])
                if digest.lower() != expected_hash.lower():
                    raise ValueError("Audio SHA-256 mismatch: %s" % row["audio_path"])
        return rows

    rows = read_rows(base)
    noises = read_rows(args.noise_manifest)
    noises = [row for row in noises if row.get("label", "negative") == "negative" and row.get("split") == "train"]
    rirs = read_rows(args.rir_manifest) if args.rir_manifest else []
    rirs = [row for row in rirs if row.get("split") == "train"]
    if not noises:
        raise ValueError("Noise manifest has no negative examples")
    new_rows = []
    sr = 16000
    for row_index, row in enumerate(rows):
        if row.get("label") != "positive" or row.get("split") != "train":
            continue
        clean = load_mono_16k(row["audio_path"], sr)
        for copy_index in range(args.copies):
            noise_row = noises[py_rng.randrange(len(noises))]
            noise = load_mono_16k(noise_row["audio_path"], sr)
            snr = float(rng.uniform(5.0, 20.0))
            augmented = mix_at_snr(clean, noise, snr, rng)
            rir_row = None
            if rirs and rng.rand() < 0.5:
                rir_row = rirs[py_rng.randrange(len(rirs))]
                augmented = convolve_room(augmented, load_mono_16k(rir_row["audio_path"], sr))
            name = "train-positive-%06d-%02d.wav" % (row_index, copy_index)
            target = output / name
            sf.write(str(target), augmented, sr, subtype="PCM_16")
            licenses = [row["license"], noise_row["license"]]
            sources = [row["source"], noise_row["source"]]
            urls = [row["license_url"], noise_row["license_url"]]
            if rir_row:
                licenses.append(rir_row["license"])
                sources.append(rir_row["source"])
                urls.append(rir_row["license_url"])
            new_rows.append({
                "path": os.path.relpath(str(target), str(base.parent)), "label": "positive",
                "category": "augmented_positive", "speaker_id": row["speaker_id"], "source_group_id": row["source_group_id"], "split": "train",
                "source": "mix(%s)" % ";".join(sources),
                "source_url": row.get("source_url") or noise_row.get("source_url") or row["license_url"],
                "origin_url": row.get("origin_url") or row.get("source_url"),
                "source_asset_id": "mix(%s)" % ";".join(
                    value for value in (row.get("source_asset_id", ""), noise_row.get("source_asset_id", "")) if value
                ),
                "attribution": ";".join(
                    value for value in (row.get("attribution", ""), noise_row.get("attribution", "")) if value
                ),
                "license": ";".join(licenses), "license_url": ";".join(urls),
                "license_reviewed": "yes", "audio_sha256": hashlib.sha256(target.read_bytes()).hexdigest(),
                "event_start_seconds": row.get("event_start_seconds", "0"),
                "augmentation": "seed=%d,snr_db=%.2f" % (args.seed, snr),
            })
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "split", "source", "source_url", "origin_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256", "event_start_seconds", "tts_engine", "tts_engine_version", "tts_model_revision", "tts_rate", "pitch_semitones", "synthesis_seed", "augmentation"]
    all_rows = rows + new_rows
    for row in all_rows:
        audio_path = Path(row.get("audio_path") or (base.parent / row["path"])).resolve()
        row["path"] = os.path.relpath(str(audio_path), str(output_manifest.parent))
        row.pop("audio_path", None)
    output_manifest.parent.mkdir(parents=True, exist_ok=True)
    with output_manifest.open("x", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields)
        writer.writeheader()
        writer.writerows(all_rows)
    print("Created %d augmented training positives; no validation/test source was used." % len(new_rows))
    print("Complete training manifest: %s" % output_manifest)


if __name__ == "__main__":
    main()
