import numpy as np

import soundfile as sf

from amora_wakeword.audio import fixed_window, load_mono_16k, log_mel
from amora_wakeword.config import load_config


def test_log_mel_shape_for_1280_ms_window():
    config = load_config("config.yaml")
    samples = np.zeros(20480, dtype=np.float32)
    features = log_mel(samples, config)
    assert features.shape == (126, 40)
    assert features.dtype == np.float32


def test_fixed_window_pads_and_clamps():
    short = fixed_window(np.ones(8, dtype=np.float32), 10)
    assert short.shape == (10,)
    assert np.all(short[:8] == 1.0)
    assert np.all(short[8:] == 0.0)
    long = fixed_window(np.arange(20, dtype=np.float32), 10, 100)
    assert np.array_equal(long, np.arange(10, 20, dtype=np.float32))


def test_preprocessing_converts_stereo_48khz_to_mono_16khz(tmp_path):
    path = tmp_path / "stereo.wav"
    audio = np.zeros((4800, 2), dtype=np.float32)
    audio[:, 0] = 0.25
    audio[:, 1] = -0.25
    sf.write(str(path), audio, 48000, subtype="PCM_16")
    converted = load_mono_16k(path)
    assert converted.ndim == 1
    assert len(converted) == 1600
    assert np.max(np.abs(converted)) < 1e-3
