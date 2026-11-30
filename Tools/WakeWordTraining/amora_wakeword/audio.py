"""Deterministic mono/16 kHz PCM preprocessing and log-mel frontend."""

import math

import numpy as np
import soundfile as sf
from scipy.signal import resample_poly


def load_mono_16k(path, target_rate=16000):
    audio, sample_rate = sf.read(str(path), dtype="float32", always_2d=True)
    if audio.size == 0:
        raise ValueError("Audio file is empty: %s" % path)
    audio = np.mean(audio, axis=1, dtype=np.float32)
    if sample_rate != target_rate:
        divisor = math.gcd(int(sample_rate), int(target_rate))
        audio = resample_poly(audio, target_rate // divisor, sample_rate // divisor).astype(np.float32)
    peak = float(np.max(np.abs(audio)))
    if peak > 1.0:
        audio = audio / peak
    return np.asarray(audio, dtype=np.float32)


def _hz_to_mel(hz):
    return 2595.0 * np.log10(1.0 + np.asarray(hz) / 700.0)


def _mel_filterbank(sample_rate, n_fft, bins, min_hz, max_hz):
    mel_points = np.linspace(_hz_to_mel(min_hz), _hz_to_mel(max_hz), bins + 2)
    hz_points = 700.0 * (10.0 ** (mel_points / 2595.0) - 1.0)
    fft_bins = np.floor((n_fft + 1) * hz_points / sample_rate).astype(int)
    bank = np.zeros((bins, n_fft // 2 + 1), dtype=np.float32)
    for index in range(bins):
        left, center, right = fft_bins[index:index + 3]
        if center <= left:
            center = left + 1
        if right <= center:
            right = center + 1
        for point in range(max(0, left), min(center, bank.shape[1])):
            bank[index, point] = (point - left) / float(center - left)
        for point in range(max(0, center), min(right, bank.shape[1])):
            bank[index, point] = (right - point) / float(right - center)
    return bank


def log_mel(audio, config):
    features = config["features"]
    rate = config["project"]["sample_rate_hz"]
    n_fft = int(features["n_fft"])
    window_samples = int(features["window_samples"])
    hop = int(features["hop_samples"])
    signal = np.asarray(audio, dtype=np.float32)
    if signal.ndim != 1:
        raise ValueError("Expected mono audio")
    if len(signal) < window_samples:
        signal = np.pad(signal, (0, window_samples - len(signal)))
    frame_count = 1 + (len(signal) - window_samples) // hop
    shape = (frame_count, window_samples)
    strides = (signal.strides[0] * hop, signal.strides[0])
    frames = np.lib.stride_tricks.as_strided(signal, shape=shape, strides=strides).copy()
    window = np.hanning(window_samples).astype(np.float32)
    spectrum = np.fft.rfft(frames * window[None, :], n=n_fft, axis=1)
    power = (spectrum.real ** 2 + spectrum.imag ** 2).astype(np.float32)
    bank = _mel_filterbank(
        rate, n_fft, int(features["mel_bins"]),
        float(features["min_frequency_hz"]), float(features["max_frequency_hz"]),
    )
    mel = np.maximum(power @ bank.T, 1e-10)
    return np.log(mel).astype(np.float32)


def fixed_window(audio, window_samples, start_sample=None):
    audio = np.asarray(audio, dtype=np.float32)
    if len(audio) < window_samples:
        return np.pad(audio, (0, window_samples - len(audio)))
    if start_sample is None:
        start_sample = max(0, (len(audio) - window_samples) // 2)
    start_sample = min(max(0, int(start_sample)), len(audio) - window_samples)
    return audio[start_sample:start_sample + window_samples]
