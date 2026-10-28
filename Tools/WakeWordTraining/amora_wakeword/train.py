"""Train a compact two-class model; held-out test data is never read here."""

import argparse
import json
import random
from pathlib import Path

import numpy as np
import torch
from torch.utils.data import DataLoader, Dataset

from .audio import fixed_window, load_mono_16k, log_mel
from .config import load_config
from .dataset import load_manifest
from .model import AmoraWakeWordCNN


class AudioDataset(Dataset):
    def __init__(self, rows, config, training=False):
        self.rows = rows
        self.config = config
        self.training = training
        self.window_samples = round(config["project"]["clip_seconds"] * config["project"]["sample_rate_hz"])

    def __len__(self):
        return len(self.rows)

    def __getitem__(self, index):
        row = self.rows[index]
        audio = load_mono_16k(row["audio_path"], self.config["project"]["sample_rate_hz"])
        if row["label"] == "positive":
            start = int(float(row.get("event_start_seconds") or 0.0) * self.config["project"]["sample_rate_hz"])
        elif self.training and len(audio) > self.window_samples:
            start = random.randint(0, len(audio) - self.window_samples)
        else:
            start = 0
        clip = fixed_window(audio, self.window_samples, start)
        feature = log_mel(clip, self.config)[None, :, :]
        label = 1 if row["label"] == "positive" else 0
        return torch.from_numpy(feature), torch.tensor(label, dtype=torch.long)


def choose_device(requested):
    if requested != "auto":
        return torch.device(requested)
    if torch.cuda.is_available():
        return torch.device("cuda")
    if hasattr(torch.backends, "mps") and torch.backends.mps.is_available():
        return torch.device("mps")
    return torch.device("cpu")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", default="data/manifest.csv")
    parser.add_argument("--config", default="config.yaml")
    parser.add_argument("--output", default="artifacts/amora-cnn.pt")
    parser.add_argument("--device", default="auto")
    parser.add_argument("--seed", type=int)
    args = parser.parse_args()
    config = load_config(args.config)
    seed = args.seed if args.seed is not None else int(config["project"]["seed"])
    random.seed(seed)
    np.random.seed(seed)
    torch.manual_seed(seed)
    torch.use_deterministic_algorithms(True, warn_only=True)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)
    rows = load_manifest(args.manifest)
    train_rows = [row for row in rows if row["split"] == "train"]
    valid_rows = [row for row in rows if row["split"] == "validation"]
    if not train_rows or not valid_rows:
        raise ValueError("Manifest needs nonempty train and validation partitions")
    for split, split_rows in (("train", train_rows), ("validation", valid_rows)):
        labels = {row["label"] for row in split_rows}
        if labels != {"positive", "negative"}:
            raise ValueError("%s split must contain positive and negative audio" % split)
    dataset_counts = {}
    for row in rows:
        key = "%s/%s/%s" % (row["split"], row["label"], row["category"])
        dataset_counts[key] = dataset_counts.get(key, 0) + 1
    print(json.dumps({"event": "training_started", "seed": seed, "device": args.device, "dataset_counts": dataset_counts}, sort_keys=True), flush=True)
    device = choose_device(args.device)
    train_data = AudioDataset(train_rows, config, training=True)
    valid_data = AudioDataset(valid_rows, config, training=False)
    train_loader = DataLoader(train_data, batch_size=config["training"]["batch_size"], shuffle=True, num_workers=0)
    valid_loader = DataLoader(valid_data, batch_size=config["training"]["batch_size"], shuffle=False, num_workers=0)
    model = AmoraWakeWordCNN(tuple(config["model"]["channels"]), config["model"]["dropout"]).to(device)
    optimizer = torch.optim.AdamW(
        model.parameters(), lr=config["training"]["learning_rate"], weight_decay=config["training"]["weight_decay"]
    )
    train_labels = [1 if row["label"] == "positive" else 0 for row in train_rows]
    class_counts = np.bincount(train_labels, minlength=2).astype(np.float32)
    if np.any(class_counts == 0):
        raise ValueError("Both classes are required in train split")
    class_weights = (len(train_labels) / (2.0 * class_counts)).astype(np.float32)
    criterion = torch.nn.CrossEntropyLoss(weight=torch.tensor(class_weights, device=device))
    out = Path(args.output)
    out.parent.mkdir(parents=True, exist_ok=True)
    best_loss = float("inf")
    stale = 0
    history = []
    for epoch in range(int(config["training"]["epochs"])):
        model.train()
        train_loss = 0.0
        for features, labels in train_loader:
            features, labels = features.to(device), labels.to(device)
            optimizer.zero_grad()
            loss = criterion(model(features), labels)
            loss.backward()
            optimizer.step()
            train_loss += loss.item() * len(labels)
        model.eval()
        valid_loss = 0.0
        correct = 0
        with torch.no_grad():
            for features, labels in valid_loader:
                features, labels = features.to(device), labels.to(device)
                logits = model(features)
                valid_loss += criterion(logits, labels).item() * len(labels)
                correct += int((logits.argmax(dim=1) == labels).sum().item())
        valid_loss /= len(valid_data)
        record = {
            "epoch": epoch + 1,
            "train_loss": train_loss / len(train_data),
            "validation_loss": valid_loss,
            "validation_accuracy": correct / len(valid_data),
        }
        history.append(record)
        print(json.dumps(record, sort_keys=True), flush=True)
        if valid_loss < best_loss:
            best_loss = valid_loss
            stale = 0
            torch.save({
                "state_dict": model.cpu().state_dict(),
                "config": config,
                "seed": seed,
                "architecture": model.architecture,
                "history": history,
                "dataset_counts": dataset_counts,
            }, str(out))
            model.to(device)
        else:
            stale += 1
            if stale >= int(config["training"]["patience"]):
                break
    history_path = out.with_suffix(".training.json")
    history_path.write_text(json.dumps({
        "seed": seed,
        "architecture": model.architecture,
        "config": config,
        "dataset_counts": dataset_counts,
        "history": history,
    }, indent=2) + "\n", encoding="utf-8")
    print("Best checkpoint: %s" % out)


if __name__ == "__main__":
    main()
