"""Export the trained classifier to a native Core ML model package."""

import argparse
import hashlib
import json
from pathlib import Path

import coremltools as ct
import torch

from .dataset import load_manifest
from .model import AmoraWakeWordCNN


def sha256(path):
    digest = hashlib.sha256()
    if Path(path).is_file():
        with Path(path).open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        return digest.hexdigest()
    files = sorted(item for item in Path(path).rglob("*") if item.is_file())
    for item in files:
        digest.update(str(item.relative_to(path)).encode("utf-8"))
        with item.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--checkpoint", default="artifacts/amora-cnn.pt")
    parser.add_argument("--output", default="artifacts/AMORAWakeWord.mlpackage")
    parser.add_argument("--metadata", default="artifacts/model-metadata.json")
    parser.add_argument("--manifest", default="data/manifest.csv")
    parser.add_argument("--threshold", type=float, required=True, help="Threshold chosen on validation")
    parser.add_argument("--evaluation-report", required=True, help="Held-out test report produced at this threshold")
    parser.add_argument("--environment-lock", required=True, help="pip freeze captured for this run")
    args = parser.parse_args()
    if not 0.0 < args.threshold < 1.0:
        parser.error("--threshold must be between 0 and 1")
    checkpoint = torch.load(args.checkpoint, map_location="cpu", weights_only=False)
    config = checkpoint["config"]
    evaluation = json.loads(Path(args.evaluation_report).read_text(encoding="utf-8"))
    if evaluation.get("split") != "test":
        raise ValueError("Export metadata requires a held-out test report")
    if not evaluation.get("thresholds") or abs(float(evaluation["thresholds"][0]["threshold"]) - args.threshold) > 1e-8:
        raise ValueError("Test report threshold does not match --threshold")
    if evaluation.get("checkpoint_sha256") != sha256(args.checkpoint):
        raise ValueError("Test report was produced from a different model checkpoint")
    if evaluation.get("manifest_sha256") != sha256(args.manifest):
        raise ValueError("Test report was produced from a different dataset manifest")
    if evaluation.get("model_architecture") != checkpoint.get("architecture"):
        raise ValueError("Test report architecture does not match checkpoint")
    if (float(evaluation.get("cooldown_seconds", -1)) != float(checkpoint["config"]["evaluation"]["event_cooldown_seconds"])
            or int(evaluation.get("min_consecutive_frames", -1)) != int(checkpoint["config"]["evaluation"]["min_consecutive_frames"])):
        raise ValueError("Test report smoothing settings do not match checkpoint config")
    if not Path(args.environment_lock).is_file():
        raise FileNotFoundError("Environment lock not found: %s" % args.environment_lock)
    rows = load_manifest(args.manifest)
    split_counts = {}
    category_counts = {}
    provenance = {}
    for row in rows:
        split_key = "%s/%s" % (row["split"], row["label"])
        split_counts[split_key] = split_counts.get(split_key, 0) + 1
        category_key = "%s/%s" % (row["split"], row["category"])
        category_counts[category_key] = category_counts.get(category_key, 0) + 1
        provenance[(row["source"], row["license"], row["license_url"], row.get("tts_engine", ""), row.get("tts_engine_version", ""), row.get("tts_model_revision", ""))] = True
    if Path(args.output).exists():
        raise FileExistsError("Refusing to overwrite existing model package: %s" % args.output)
    bins = int(config["features"]["mel_bins"])
    frames = 1 + (round(config["project"]["clip_seconds"] * config["project"]["sample_rate_hz"])
                  - int(config["features"]["window_samples"])) // int(config["features"]["hop_samples"])
    model = AmoraWakeWordCNN(tuple(config["model"]["channels"]), config["model"]["dropout"])
    model.load_state_dict(checkpoint["state_dict"])
    model.eval()
    example = torch.zeros(1, 1, frames, bins, dtype=torch.float32)
    traced = torch.jit.trace(model, example)
    converted = ct.convert(
        traced,
        inputs=[ct.TensorType(name="log_mel", shape=example.shape)],
        outputs=[ct.TensorType(name="logits")],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS13,
        compute_precision=ct.precision.FLOAT32,
    )
    converted.author = "AMORA project"
    converted.short_description = "Custom AMORA wake-word classifier; frontend is log-mel input"
    converted.version = "1"
    Path(args.output).parent.mkdir(parents=True, exist_ok=True)
    converted.save(args.output)
    metadata = {
        "model_name": "AMORAWakeWord",
        "model_version": "1",
        "architecture": checkpoint["architecture"],
        "seed": checkpoint["seed"],
        "sample_rate_hz": config["project"]["sample_rate_hz"],
        "clip_seconds": config["project"]["clip_seconds"],
        "input": {"name": "log_mel", "shape": list(example.shape), "mel_bins": bins, "frames": frames},
        "frontend": config["features"],
        "checkpoint_sha256": sha256(args.checkpoint),
        "coreml_package_sha256": sha256(args.output),
        "training_seed": checkpoint["seed"],
        "training_configuration": config["training"],
        "threshold": args.threshold,
        "cooldown_seconds": config["evaluation"]["event_cooldown_seconds"],
        "min_consecutive_frames": config["evaluation"]["min_consecutive_frames"],
        "held_out_test": evaluation["thresholds"][0],
        "test_report_sha256": sha256(args.evaluation_report),
        "environment_lock_sha256": sha256(args.environment_lock),
        "manifest_sha256": sha256(args.manifest),
        "dataset_counts": split_counts,
        "dataset_category_counts": category_counts,
        "dataset_provenance": [
            {
                "source": source, "license": license_name, "license_url": license_url,
                "tts_engine": engine, "tts_engine_version": engine_version,
                "tts_model_revision": model_revision,
            }
            for source, license_name, license_url, engine, engine_version, model_revision in sorted(provenance)
        ],
        "licensing": "Training asset and license provenance must be reviewed in the supplied dataset manifest. No pretrained weights are used.",
        "distribution_status": "NOT_CLEARED; internal evaluation artifact only until every training asset and generated-audio/model derivative term is approved for AMORA distribution.",
        "performance": "See held_out_test; the model is not production validated.",
        "artifact_status": "Converted classifier; native Swift frontend parity and Core ML runtime equivalence still required.",
    }
    Path(args.metadata).parent.mkdir(parents=True, exist_ok=True)
    Path(args.metadata).write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(metadata, indent=2))


if __name__ == "__main__":
    main()
