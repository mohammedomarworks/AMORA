"""Train a compact two-class model or fine-tune Candidate-09 locally on Apple Silicon; held-out test data is never read here."""

import argparse
import csv
import hashlib
import json
import random
import shutil
import sys
from pathlib import Path

import numpy as np
import torch
from torch.utils.data import DataLoader, Dataset, WeightedRandomSampler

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


def _sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _load_owner_rows(owner_dir: Path, rate: int = 16000) -> tuple[list[dict], list[dict]]:
    """Load owner-recorded positives and hard negatives from owner-finetune directory."""
    manifest_path = owner_dir / "manifest.csv"
    pos_rows: list[dict] = []
    neg_rows: list[dict] = []
    if manifest_path.is_file():
        with manifest_path.open("r", encoding="utf-8", newline="") as stream:
            for row in csv.DictReader(stream):
                audio_file = Path(row["path"])
                if not audio_file.is_file():
                    continue
                item = {
                    "audio_path": str(audio_file),
                    "path": str(audio_file),
                    "label": row["label"],
                    "category": row.get("category", row["label"]),
                    "speaker_id": row.get("speaker_id", "pilot-spk-OWNER") if row["label"] == "positive" else "",
                    "source": row.get("source", "owner_local_recording"),
                    "split": "train",
                    "event_start_seconds": row.get("event_start_seconds", ""),
                }
                if item["label"] == "positive":
                    pos_rows.append(item)
                else:
                    neg_rows.append(item)
        return pos_rows, neg_rows

    # Fallback direct WAV scan if user dropped WAVs manually without manifest.csv
    for wav in sorted((owner_dir / "positives").glob("*.wav")):
        pos_rows.append({
            "audio_path": str(wav),
            "path": str(wav),
            "label": "positive",
            "category": "positive",
            "speaker_id": "pilot-spk-OWNER",
            "source": "owner_local_recording",
            "split": "train",
            "event_start_seconds": "",
        })
    for wav in sorted((owner_dir / "hard_negatives").glob("*.wav")):
        neg_rows.append({
            "audio_path": str(wav),
            "path": str(wav),
            "label": "negative",
            "category": "hard_negative",
            "speaker_id": "",
            "source": "owner_local_recording",
            "split": "train",
            "event_start_seconds": "",
        })
    return pos_rows, neg_rows


def _register_bundle_in_package_swift(repo_root: Path, bundle_name: str) -> None:
    package_swift = repo_root / "Package.swift"
    if not package_swift.is_file():
        return
    entry = f'.copy("Resources/{bundle_name}")'
    text = package_swift.read_text(encoding="utf-8")
    if entry in text:
        return
    target = '.copy("Resources/AMORA-Candidate08-Clean4Spk.modelbundle")'
    if target in text:
        updated = text.replace(target, f"{target},\n                {entry}", 1)
        package_swift.write_text(updated, encoding="utf-8")


def _export_candidate09_coreml(checkpoint_path: Path, exp_dir: Path, tools_dir: Path) -> Path:
    import coremltools as ct

    c08_scripts = tools_dir / "artifacts" / "experiments" / "amora-candidate08-clean-4spk" / "scripts"
    if str(c08_scripts) not in sys.path:
        sys.path.insert(0, str(c08_scripts))
    from model import HumanRobustWakeWordNet

    checkpoint = torch.load(checkpoint_path, map_location="cpu", weights_only=False)
    config = checkpoint["config"]
    frames = 1 + (
        round(config["project"]["clip_seconds"] * config["project"]["sample_rate_hz"])
        - int(config["features"]["window_samples"])
    ) // int(config["features"]["hop_samples"])
    bins = int(config["features"]["mel_bins"])

    net = HumanRobustWakeWordNet(tuple(config["model"]["channels"]), float(config["model"]["dropout"]))
    net.load_state_dict(checkpoint["state_dict"])
    net.eval()

    example = torch.zeros(1, 1, frames, bins, dtype=torch.float32)
    traced = torch.jit.trace(net, example)
    converted = ct.convert(
        traced,
        inputs=[ct.TensorType(name="log_mel", shape=example.shape)],
        outputs=[ct.TensorType(name="logits")],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS13,
        compute_precision=ct.precision.FLOAT32,
    )
    converted.author = "AMORA Project"
    converted.short_description = "Candidate-09 Owner Fine-Tuned CRNN v2 with in-graph CMVN"
    converted.version = "candidate-09-owner-finetune"

    out_pkg = exp_dir / "artifacts" / "coreml" / "AMORA-Candidate09-OwnerFinetune.mlpackage"
    if out_pkg.exists():
        shutil.rmtree(out_pkg)
    out_pkg.parent.mkdir(parents=True, exist_ok=True)
    converted.save(str(out_pkg))

    repo_root = tools_dir.parents[1]
    bundle_name = "AMORA-Candidate09-OwnerFinetune.modelbundle"
    resource_bundle = repo_root / "Sources" / "AMORA" / "Resources" / bundle_name
    if resource_bundle.exists():
        shutil.rmtree(resource_bundle)
    shutil.copytree(out_pkg, resource_bundle)
    _register_bundle_in_package_swift(repo_root, bundle_name)
    print(f"Exported Candidate-09 Core ML package: {out_pkg}")
    print(f"Synced bundle to: {resource_bundle}")
    return resource_bundle


def run_candidate09_finetune(args) -> int:
    """Fine-tune HumanRobustWakeWordNet (from Candidate-07) on Apple Silicon using owner mic + clean cohort."""
    import yaml

    tools_dir = Path(__file__).resolve().parents[1]
    c08_dir = tools_dir / "artifacts" / "experiments" / "amora-candidate08-clean-4spk"
    c08_scripts = c08_dir / "scripts"
    if str(c08_scripts) not in sys.path:
        sys.path.insert(0, str(c08_scripts))

    from model import HumanRobustWakeWordNet
    from train import Candidate08Dataset

    cfg_path = Path(args.config) if args.config != "config.yaml" else (c08_dir / "config" / "training.yaml")
    config = yaml.safe_load(cfg_path.read_text(encoding="utf-8"))
    if args.epochs is not None:
        config["training"]["epochs"] = int(args.epochs)
    if args.lr is not None:
        config["training"]["learning_rate"] = float(args.lr)

    seed = args.seed if args.seed is not None else 20261128
    random.seed(seed)
    np.random.seed(seed)
    torch.manual_seed(seed)
    torch.use_deterministic_algorithms(True, warn_only=True)

    baseline_path = tools_dir / config["baseline"]["checkpoint_path"]
    if not baseline_path.is_file():
        raise FileNotFoundError(f"Candidate-07 baseline checkpoint not found: {baseline_path}")

    base_manifest = c08_dir / "data" / "experiment-manifest.csv"
    rows = load_manifest(base_manifest)
    if any(r.get("speaker_id") in ("pilot-spk-02753EFC", "pilot-spk-7FE59F11") for r in rows):
        raise ValueError("Holdout speakers must remain excluded from training manifest")

    train_rows = [r for r in rows if r["split"] == "train"]
    val_rows = [r for r in rows if r["split"] == "validation"]

    owner_dir = Path(args.owner_dir)
    if not owner_dir.is_absolute():
        owner_dir = (tools_dir / owner_dir).resolve()
    owner_pos, owner_neg = _load_owner_rows(owner_dir, rate=int(config["project"]["sample_rate_hz"]))
    if not owner_pos and not owner_neg and not args.allow_empty_owner:
        raise SystemExit(
            f"No owner recordings found in {owner_dir}. Run `record_my_dataset.py` first "
            "(or pass --allow-empty-owner for dry verification)."
        )

    all_train_rows = train_rows + owner_pos + owner_neg
    owner_neg_indices = [i for i, r in enumerate(all_train_rows) if r["label"] == "negative" and r.get("source") == "owner_local_recording"]
    base_neg_indices = [i for i, r in enumerate(all_train_rows) if r["label"] == "negative" and r.get("source") != "owner_local_recording"]
    owner_pos_indices = [i for i, r in enumerate(all_train_rows) if r["label"] == "positive" and r.get("source") == "owner_local_recording"]

    human_speakers: dict[str, list[int]] = {}
    synth_pos_indices: list[int] = []
    for i, r in enumerate(all_train_rows):
        if r["label"] != "positive" or r.get("source") == "owner_local_recording":
            continue
        spk = r.get("speaker_id") or ""
        if spk.startswith("pilot-spk-"):
            human_speakers.setdefault(spk, []).append(i)
        else:
            synth_pos_indices.append(i)

    weights = np.zeros(len(all_train_rows), dtype=np.float64)
    # 50% negatives: 30% of negative budget on real MacBook hard negatives (when present), 70% licensed negatives
    if owner_neg_indices:
        owner_neg_share = 0.50 * 0.30
        base_neg_share = 0.50 - owner_neg_share
        for i in owner_neg_indices:
            weights[i] = owner_neg_share / len(owner_neg_indices)
        for i in base_neg_indices:
            weights[i] = base_neg_share / len(base_neg_indices)
    else:
        for i in base_neg_indices:
            weights[i] = 0.50 / len(base_neg_indices)

    # 50% positives: 30% owner positives (when present), 15% 8C73AF62, 10% each other clean spk, remainder synthetic
    pos_used = 0.0
    if owner_pos_indices:
        w_owner = 0.50 * 0.30
        for i in owner_pos_indices:
            weights[i] = w_owner / len(owner_pos_indices)
        pos_used += w_owner
    for spk, idxs in human_speakers.items():
        ratio = 0.15 if spk == "pilot-spk-8C73AF62" else 0.10
        w_spk = 0.50 * ratio
        for i in idxs:
            weights[i] = w_spk / len(idxs)
        pos_used += w_spk
    synth_share = max(0.05, 0.50 - pos_used)
    for i in synth_pos_indices:
        weights[i] = synth_share / len(synth_pos_indices)
    weights /= np.sum(weights)

    device = choose_device(args.device)
    samples_per_epoch = int(args.samples_per_epoch or config["sampling"].get("samples_per_epoch", 2048))
    sampler = WeightedRandomSampler(
        torch.as_tensor(weights),
        num_samples=samples_per_epoch,
        replacement=True,
        generator=torch.Generator().manual_seed(seed),
    )

    noise_rows = [all_train_rows[i] for i in (owner_neg_indices + base_neg_indices)]
    train_data = Candidate08Dataset(all_train_rows, config, training=True, noise_rows=noise_rows, seed=seed)
    val_data = Candidate08Dataset(val_rows, config, training=False, seed=seed + 1)

    batch_size = int(config["training"]["batch_size"])
    train_loader = DataLoader(train_data, batch_size=batch_size, sampler=sampler, num_workers=0)
    val_loader = DataLoader(val_data, batch_size=batch_size, shuffle=False, num_workers=0)

    model = HumanRobustWakeWordNet(tuple(config["model"]["channels"]), float(config["model"]["dropout"]))
    baseline_ckpt = torch.load(baseline_path, map_location="cpu", weights_only=False)
    model.load_state_dict(baseline_ckpt["state_dict"])
    model.to(device)

    optimizer = torch.optim.AdamW(
        model.parameters(),
        lr=float(config["training"]["learning_rate"]),
        weight_decay=float(config["training"]["weight_decay"]),
    )
    criterion = torch.nn.CrossEntropyLoss()

    exp_dir = tools_dir / "artifacts" / "experiments" / "amora-candidate09-owner-finetune"
    exp_dir.mkdir(parents=True, exist_ok=True)
    default_out = exp_dir / "artifacts" / "candidate.pt"
    out_path = default_out if args.output == "artifacts/amora-cnn.pt" else Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    print(
        json.dumps(
            {
                "event": "candidate09_finetune_started",
                "device": str(device),
                "owner_positives": len(owner_pos),
                "owner_negatives": len(owner_neg),
                "base_train_rows": len(train_rows),
                "validation_rows": len(val_rows),
                "epochs": int(config["training"]["epochs"]),
            },
            sort_keys=True,
        ),
        flush=True,
    )

    best_val_loss = float("inf")
    best_epoch = 0
    stale = 0
    history = []
    epochs = int(config["training"]["epochs"])
    patience = int(config["training"]["patience"])

    for epoch in range(epochs):
        model.train()
        total_train_loss = 0.0
        train_total = 0
        for features, labels in train_loader:
            features, labels = features.to(device), labels.to(device)
            optimizer.zero_grad()
            logits = model(features)
            loss = criterion(logits, labels)
            loss.backward()
            optimizer.step()
            total_train_loss += float(loss.item()) * len(labels)
            train_total += len(labels)

        model.eval()
        val_loss = 0.0
        val_correct = 0
        with torch.no_grad():
            for features, labels in val_loader:
                features, labels = features.to(device), labels.to(device)
                logits = model(features)
                val_loss += float(criterion(logits, labels).item()) * len(labels)
                val_correct += int((logits.argmax(dim=1) == labels).sum().item())
        val_loss /= max(1, len(val_data))
        val_acc = val_correct / max(1, len(val_data))
        record = {
            "epoch": epoch + 1,
            "train_loss": round(total_train_loss / max(1, train_total), 6),
            "validation_loss": round(val_loss, 6),
            "validation_accuracy": round(val_acc, 6),
        }
        history.append(record)
        print(json.dumps(record, sort_keys=True), flush=True)

        if val_loss < best_val_loss:
            best_val_loss = val_loss
            best_epoch = epoch + 1
            stale = 0
            torch.save(
                {
                    "state_dict": {k: v.detach().cpu() for k, v in model.state_dict().items()},
                    "config": config,
                    "architecture": model.architecture,
                    "seed": seed,
                    "best_epoch": best_epoch,
                    "validation_loss": best_val_loss,
                    "validation_accuracy": val_acc,
                    "owner_positives": len(owner_pos),
                    "owner_negatives": len(owner_neg),
                    "history": history,
                },
                str(out_path),
            )
        else:
            stale += 1
            if stale >= patience:
                break

    print(f"Best Candidate-09 checkpoint: {out_path} (epoch={best_epoch}, val_loss={best_val_loss:.6f})")
    if args.export_coreml:
        _export_candidate09_coreml(out_path, exp_dir, tools_dir)
    return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", default="data/manifest.csv")
    parser.add_argument("--config", default="config.yaml")
    parser.add_argument("--output", default="artifacts/amora-cnn.pt")
    parser.add_argument("--device", default="auto")
    parser.add_argument("--seed", type=int)
    parser.add_argument("--finetune-candidate09", action="store_true", help="Fine-tune Candidate-09 CRNN v2 on Apple Silicon")
    parser.add_argument("--owner-dir", default="data/owner-finetune", help="Owner positives/hard_negatives directory")
    parser.add_argument("--epochs", type=int, default=None, help="Override epochs for Candidate-09 fine-tuning (recommended: 15)")
    parser.add_argument("--lr", type=float, default=None, help="Override learning rate")
    parser.add_argument("--samples-per-epoch", type=int, default=None)
    parser.add_argument("--export-coreml", action="store_true", help="Export Candidate-09 CoreML bundle into Sources/AMORA/Resources/")
    parser.add_argument("--allow-empty-owner", action="store_true", help="Allow dry runs when owner-finetune is empty")
    args = parser.parse_args()
    if args.finetune_candidate09:
        raise SystemExit(run_candidate09_finetune(args))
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
