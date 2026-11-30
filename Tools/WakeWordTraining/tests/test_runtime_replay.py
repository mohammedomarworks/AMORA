import importlib.util
import json
import sys
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf
import torch
from scipy.signal import resample_poly

from amora_wakeword.audio import fixed_window, load_mono_16k, log_mel
from amora_wakeword.config import load_config
from amora_wakeword.metrics import trigger_times
from amora_wakeword.dataset import load_manifest

PROJECT = Path(__file__).resolve().parents[1]
EXPERIMENT = PROJECT / "artifacts/experiments/amora-dc5220-onset-ablation-seed-20261101-04"
SCRIPTS = EXPERIMENT / "scripts"
sys.path.insert(0, str(SCRIPTS))
from runtime_replay import streaming_windows, torch_probabilities, coreml_probabilities
from temporal_model import TemporalWakeWordNet


def test_experimental_runtime_is_disabled_and_threshold_is_frozen():
    config = json.loads((EXPERIMENT / "config/experimental-runtime-config.json").read_text())
    assert config["enabled"] is False
    assert config["production_activation_allowed"] is False
    assert config["threshold"] == 0.93
    assert config["threshold_frozen"] is True


def test_mono_resampling_matches_runtime_preprocessing(tmp_path):
    source_rate = 24000
    t = np.arange(source_rate, dtype=np.float32) / source_rate
    left = 0.2 * np.sin(2 * np.pi * 440 * t)
    right = 0.1 * np.sin(2 * np.pi * 880 * t)
    path = tmp_path / "stereo24k.wav"
    sf.write(path, np.column_stack((left, right)), source_rate, subtype="PCM_16")
    actual = load_mono_16k(path, 16000)
    assert actual.ndim == 1
    assert len(actual) == 16000
    saved, _ = sf.read(path, dtype="float32", always_2d=True)
    expected = resample_poly(saved.mean(axis=1, dtype=np.float32), 2, 3).astype(np.float32)
    np.testing.assert_array_equal(actual, expected)


def test_waveform_peak_normalization_only_applies_above_one(tmp_path):
    path = tmp_path / "overrange-float.wav"
    sf.write(path, np.asarray([0.2, -0.4, 1.2, -0.6], dtype=np.float32), 16000, subtype="FLOAT")
    actual = load_mono_16k(path, 16000)
    np.testing.assert_allclose(actual, [1 / 6, -1 / 3, 1.0, -0.5], atol=1e-7, rtol=0)

    normal_path = tmp_path / "normal-float.wav"
    sf.write(normal_path, np.asarray([0.2, -0.4, 0.8, -0.6], dtype=np.float32), 16000, subtype="FLOAT")
    normal = load_mono_16k(normal_path, 16000)
    np.testing.assert_allclose(normal, [0.2, -0.4, 0.8, -0.6], atol=3e-8, rtol=0)


def test_streaming_window_stride_and_features_match_training_frontend():
    config = load_config(EXPERIMENT / "config/training.yaml")
    rate = config["project"]["sample_rate_hz"]
    width = round(config["project"]["clip_seconds"] * rate)
    stride = round(config["evaluation"]["streaming_stride_seconds"] * rate)
    rng = np.random.RandomState(44)
    audio = rng.normal(0, 0.05, width + 3 * stride + 99).astype(np.float32)
    starts, features, times = streaming_windows(audio, config)
    assert starts == [0, stride, 2 * stride, 3 * stride]
    assert times == pytest.approx([(s + width) / rate for s in starts])
    for start, actual in zip(starts, features):
        expected = log_mel(fixed_window(audio[start:start + width], width, 0), config)
        np.testing.assert_allclose(actual, expected, rtol=0, atol=1e-6)


def test_threshold_requires_two_consecutive_scores_and_cooldown():
    scores = [0.95, 0.92, 0.96, 0.97, 0.20, 0.95, 0.96, 0.95]
    times = [i * 0.08 for i in range(len(scores))]
    events = trigger_times(scores, times, 0.93, cooldown_seconds=0.24, min_consecutive_frames=2)
    assert len(events) == 2
    assert events[0][0] == pytest.approx(0.24)
    assert events[1][0] == pytest.approx(0.48)


@pytest.mark.skipif(sys.platform != "darwin", reason="Core ML package prediction requires macOS")
def test_coreml_matches_pytorch_on_identical_validation_stream_windows():
    import coremltools as ct

    checkpoint_path = EXPERIMENT / "artifacts/candidate.pt"
    package = EXPERIMENT / "artifacts/coreml/AMORA-OnsetAligned-Temporal-Candidate.mlpackage"
    manifest = EXPERIMENT / "data/experiment-manifest.csv"
    rows = [r for r in load_manifest(manifest) if r["split"] == "validation" and r["label"] == "positive"]
    checkpoint = torch.load(checkpoint_path, map_location="cpu", weights_only=False)
    config = checkpoint["config"]
    model = TemporalWakeWordNet(tuple(config["model"]["channels"]), config["model"]["dropout"])
    model.load_state_dict(checkpoint["state_dict"])
    model.eval()
    coreml = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_ONLY)

    from amora_wakeword.audio import load_mono_16k
    audio = load_mono_16k(rows[0]["audio_path"], config["project"]["sample_rate_hz"])
    _, windows, _ = streaming_windows(audio, config)
    windows = windows[: min(4, len(windows))]
    pytorch_scores = torch_probabilities(model, windows)
    coreml_scores = coreml_probabilities(coreml, windows)
    assert len(coreml_scores) == len(pytorch_scores)
    np.testing.assert_allclose(coreml_scores, pytorch_scores, rtol=0, atol=1e-3)
    assert [x >= 0.93 for x in coreml_scores] == [x >= 0.93 for x in pytorch_scores]
