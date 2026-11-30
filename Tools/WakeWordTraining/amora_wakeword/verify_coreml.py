"""On macOS, compare Core ML logits to the source PyTorch model."""

import argparse
import platform

import coremltools as ct
import numpy as np
import torch

from .model import AmoraWakeWordCNN


def main():
    if platform.system() != "Darwin":
        raise SystemExit("Core ML prediction equivalence must run on macOS")
    parser = argparse.ArgumentParser()
    parser.add_argument("--checkpoint", default="artifacts/amora-cnn.pt")
    parser.add_argument("--model", default="artifacts/AMORAWakeWord.mlpackage")
    parser.add_argument("--samples", type=int, default=100)
    parser.add_argument("--tolerance", type=float, default=1e-3)
    args = parser.parse_args()
    checkpoint = torch.load(args.checkpoint, map_location="cpu", weights_only=False)
    config = checkpoint["config"]
    frames = 1 + (round(config["project"]["clip_seconds"] * config["project"]["sample_rate_hz"])
                  - int(config["features"]["window_samples"])) // int(config["features"]["hop_samples"])
    bins = int(config["features"]["mel_bins"])
    source = AmoraWakeWordCNN(tuple(config["model"]["channels"]), config["model"]["dropout"])
    source.load_state_dict(checkpoint["state_dict"])
    source.eval()
    target = ct.models.MLModel(args.model, compute_units=ct.ComputeUnit.CPU_ONLY)
    rng = np.random.RandomState(checkpoint["seed"])
    maximum = 0.0
    for _ in range(args.samples):
        features = rng.normal(size=(1, 1, frames, bins)).astype(np.float32)
        with torch.no_grad():
            expected = source(torch.from_numpy(features)).numpy()[0]
        actual = np.asarray(target.predict({"log_mel": features})["logits"])[0]
        maximum = max(maximum, float(np.max(np.abs(expected - actual))))
    print("Core ML/PyTorch max absolute logit error: %.8f" % maximum)
    if maximum > args.tolerance:
        raise SystemExit("Equivalence check failed (tolerance %.8f)" % args.tolerance)
    print("Equivalence check passed for %d deterministic random inputs" % args.samples)


if __name__ == "__main__":
    main()
