"""Evaluate on validation (threshold sweep) or a held-out test threshold."""

import argparse
import hashlib
import json
import resource
import sys
from pathlib import Path

import numpy as np
import torch

from .audio import fixed_window, load_mono_16k, log_mel
from .config import load_config
from .dataset import load_manifest
from .metrics import summarize_threshold, timed_call, trigger_times
from .model import AmoraWakeWordCNN
from .speaker_splits import claim_test_evaluation


def sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def score_window(model, audio, config, device):
    samples = round(config["project"]["clip_seconds"] * config["project"]["sample_rate_hz"])
    clip = fixed_window(audio, samples, 0)
    feature = log_mel(clip, config)[None, None, :, :]
    with torch.no_grad():
        value = model(torch.from_numpy(feature).to(device))
        return float(torch.softmax(value, dim=1)[0, 1].item())


def stream_scores(model, audio, config, device, stride_seconds):
    rate = config["project"]["sample_rate_hz"]
    width = round(config["project"]["clip_seconds"] * rate)
    stride = max(1, round(stride_seconds * rate))
    starts = [0] if len(audio) <= width else list(range(0, len(audio) - width + 1, stride))
    hop = int(config["features"]["hop_samples"])
    frames_per_window = 1 + (width - int(config["features"]["window_samples"])) // hop
    aligned = all(start % hop == 0 for start in starts)
    if aligned:
        # Streaming windows overlap heavily. Compute each audio frame once,
        # then slice the identical frame blocks used by per-window log_mel().
        signal = audio if len(audio) >= width else fixed_window(audio, width, 0)
        full_features = log_mel(signal, config)
        feature_starts = [start // hop for start in starts]
    else:
        # Keep exact support for custom strides that do not align to frontend
        # hops; the default 80 ms stride is aligned at 16 kHz / 160-sample hop.
        full_features = None
        feature_starts = starts

    # Batch model calls: single-window MPS dispatch is very costly over hours
    # of negative audio. Chunking also bounds temporary tensor memory.
    scores = []
    batch_size = 128
    for offset in range(0, len(starts), batch_size):
        chunk_features = []
        for frame_start in feature_starts[offset:offset + batch_size]:
            if full_features is not None:
                chunk_features.append(full_features[frame_start:frame_start + frames_per_window])
            else:
                chunk_features.append(log_mel(fixed_window(audio[frame_start:frame_start + width], width, 0), config))
        features = np.stack(chunk_features)[:, None, :, :]
        with torch.no_grad():
            logits = model(torch.from_numpy(features).to(device))
            scores.extend(torch.softmax(logits, dim=1)[:, 1].cpu().tolist())
    times = [(start + width) / float(rate) for start in starts]
    return scores, times


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", default="data/manifest.csv")
    parser.add_argument("--config", default="config.yaml")
    parser.add_argument("--checkpoint", default="artifacts/amora-cnn.pt")
    parser.add_argument("--split", choices=("validation", "test"), default="validation")
    parser.add_argument("--threshold", type=float, help="Required for test; chosen using validation only")
    parser.add_argument("--test-lock", help="Immutable lock record for the acceptance test manifest")
    parser.add_argument("--test-release", help="Hash-locked validation threshold authorization")
    parser.add_argument("--test-claim", help="One-time claim path; defaults to <output>.test-claimed.json")
    parser.add_argument("--output", default="reports/evaluation.json")
    parser.add_argument("--device", default="cpu")
    args = parser.parse_args()
    if args.split == "test" and args.threshold is None:
        parser.error("--threshold is required for held-out test; choose it using validation")
    test_release = None
    if args.split == "test":
        if not args.test_lock or not args.test_release:
            parser.error("test evaluation requires --test-lock and --test-release; test is one-time and threshold-frozen")
        if Path(args.output).exists():
            parser.error("refusing to overwrite a test report; choose a new output path")
        claim_path = args.test_claim or (args.output + ".test-claimed.json")
        test_release = claim_test_evaluation(
            args.test_release, args.checkpoint, args.manifest, args.test_lock,
            args.threshold, claim_path,
        )
    config = load_config(args.config)
    rows = [row for row in load_manifest(args.manifest) if row["split"] == args.split]
    positives = [row for row in rows if row["label"] == "positive"]
    negatives = [row for row in rows if row["label"] == "negative"]
    if not positives or not negatives:
        raise ValueError("Evaluation split needs positive clips and continuous negative audio")
    checkpoint = torch.load(args.checkpoint, map_location="cpu", weights_only=False)
    if checkpoint["config"] != config:
        raise ValueError("Evaluation config must exactly match the checkpoint training config")
    model = AmoraWakeWordCNN(tuple(checkpoint["config"]["model"]["channels"]), checkpoint["config"]["model"]["dropout"])
    model.load_state_dict(checkpoint["state_dict"])
    model.to(args.device).eval()
    device = torch.device(args.device)
    stride = float(config["evaluation"]["streaming_stride_seconds"])
    positive_records = []
    for row in positives:
        audio = load_mono_16k(row["audio_path"], config["project"]["sample_rate_hz"])
        scores, times = stream_scores(model, audio, config, device, stride)
        onset = float(row.get("event_start_seconds") or 0.0)
        positive_records.append((row["category"], scores, times, onset))
    negative_hours = 0.0
    negative_hours_by_category = {}
    negative_score_sets = []
    scored_negative_seconds = 0.0
    for row in negatives:
        audio = load_mono_16k(row["audio_path"], config["project"]["sample_rate_hz"])
        scores, times = stream_scores(model, audio, config, device, stride)
        negative_score_sets.append((row["category"], scores, times))
        # Exposure ends at the last timestamp for which the stream emitted a
        # complete model score, so an unscored file tail cannot dilute FAR.
        scored_seconds = min(
            times[-1] if times else 0.0,
            len(audio) / float(config["project"]["sample_rate_hz"]),
        )
        scored_negative_seconds += scored_seconds
        negative_hours_by_category[row["category"]] = (
            negative_hours_by_category.get(row["category"], 0.0) + scored_seconds / 3600.0
        )
    negative_hours = scored_negative_seconds / 3600.0
    thresholds = [args.threshold] if args.threshold is not None else config["evaluation"]["thresholds"]
    threshold_results = []
    cooldown = float(config["evaluation"]["event_cooldown_seconds"])
    min_frames = int(config["evaluation"]["min_consecutive_frames"])
    for threshold in thresholds:
        event_count = 0
        for category, scores, times in negative_score_sets:
            event_count += len(trigger_times(scores, times, float(threshold), cooldown, min_frames))
        positive_latencies = []
        positive_detected = []
        for category, scores, times, onset in positive_records:
            events = trigger_times(scores, times, float(threshold), cooldown, min_frames)
            positive_detected.append(bool(events))
            positive_latencies.append(max(0.0, events[0][0] - onset) if events else None)
        summary = summarize_threshold(
            [record[1] for record in positive_records], event_count, negative_hours, float(threshold), positive_latencies, positive_detected,
        )
        categories = sorted(set(row["category"] for row in positives + negatives))
        breakdown = []
        for category in categories:
            category_positive = [item for item in positive_records if item[0] == category]
            category_negative = [item for item in negative_score_sets if item[0] == category]
            category_latency = []
            category_detected = []
            for unused, scores, times, onset in category_positive:
                events = trigger_times(scores, times, float(threshold), cooldown, min_frames)
                category_detected.append(bool(events))
                category_latency.append(max(0.0, events[0][0] - onset) if events else None)
            category_events = sum(
                len(trigger_times(scores, times, float(threshold), cooldown, min_frames))
                for unused, scores, times in category_negative
            )
            category_hours = negative_hours_by_category.get(category, 0.0)
            category_entry = {"category": category}
            if category_positive:
                category_summary = summarize_threshold(
                    [item[1] for item in category_positive], 0, 0.0, float(threshold), category_latency, category_detected,
                )
                category_entry.update({
                    "positive_clips": category_summary["positive_clips"],
                    "missed_detections": category_summary["missed_detections"],
                    "false_reject_rate": category_summary["false_reject_rate"],
                    "detection_latency_seconds_mean": category_summary["detection_latency_seconds_mean"],
                })
            if category_negative:
                category_entry.update({
                    "negative_files": len(category_negative),
                    "negative_hours": category_hours,
                    "false_activations": category_events,
                    "false_activations_per_hour": category_events / category_hours if category_hours else None,
                })
            breakdown.append(category_entry)
        summary["category_breakdown"] = breakdown
        threshold_results.append(summary)
    probe_audio = load_mono_16k(positives[0]["audio_path"], config["project"]["sample_rate_hz"])
    runtime = timed_call(lambda: score_window(model, probe_audio, config, device), repeats=20)
    runtime["real_time_factor_at_streaming_stride"] = (
        runtime["mean_ms"] / (stride * 1000.0) if stride > 0 else None
    )
    parameter_count = sum(parameter.numel() for parameter in model.parameters())
    report = {
        "model_architecture": checkpoint["architecture"],
        "checkpoint_sha256": sha256(args.checkpoint),
        "manifest_sha256": sha256(args.manifest),
        "split": args.split,
        "threshold_selection": "validation sweep; never tune on test" if args.split == "validation" else "provided from validation",
        "test_release_sha256": sha256(args.test_release) if test_release is not None else None,
        "cooldown_seconds": cooldown,
        "min_consecutive_frames": min_frames,
        "streaming_stride_seconds": stride,
        "thresholds": threshold_results,
        "inference_runtime": runtime,
        "resource_requirements": {
            "parameter_count": int(parameter_count),
            "checkpoint_size_bytes": Path(args.checkpoint).stat().st_size,
            "peak_process_rss_mb": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / (1024.0 * 1024.0 if sys.platform == "darwin" else 1024.0),
            "device": str(device),
        },
        "notes": [
            "False activation rate uses only supplied continuous negative audio; dataset coverage limits generalization.",
            "Latency uses clip-window stepping and event_start_seconds in the positive manifest.",
            "This Python measurement is not a Core ML runtime measurement.",
            "Peak RSS includes Python and loaded framework libraries, not only model weights.",
        ],
    }
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
