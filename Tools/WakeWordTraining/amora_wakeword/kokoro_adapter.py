"""Optional Kokoro English TTS adapter used by the corpus generators.

Install the separately pinned TTS requirements and espeak-ng as documented in
DATASETS_AND_LICENSES.md. This is a data-generation dependency only; it is not
part of the wake-word model or the macOS runtime.
"""

from functools import lru_cache
import os

import numpy as np
import soundfile as sf


@lru_cache(maxsize=1)
def _model():
    from kokoro import KModel
    model_dir = os.environ.get("AMORA_KOKORO_MODEL_DIR")
    if not model_dir or not os.path.isdir(model_dir):
        raise RuntimeError(
            "Set AMORA_KOKORO_MODEL_DIR to the pinned local Kokoro snapshot; "
            "see DATASETS_AND_LICENSES.md"
        )
    model_dir = os.path.abspath(model_dir)
    model_weights = os.path.join(model_dir, "kokoro-v1_0.pth")
    config = os.path.join(model_dir, "config.json")
    if not os.path.isfile(model_weights) or not os.path.isfile(config):
        raise RuntimeError("Pinned Kokoro snapshot must contain config.json and kokoro-v1_0.pth")
    model = KModel(repo_id="hexgrad/Kokoro-82M", config=config, model=model_weights)
    return model, model_dir


@lru_cache(maxsize=2)
def _pipeline(lang_code):
    from kokoro import KPipeline

    model, model_dir = _model()
    pipeline = KPipeline(lang_code=lang_code, repo_id="hexgrad/Kokoro-82M", model=model)
    return pipeline, model_dir


def synthesize(text, voice_id, output_path, rate, pitch, seed):
    """Write one Kokoro WAV. Kokoro exposes speed but no pitch control."""
    if abs(float(pitch)) > 1e-8:
        raise ValueError("Kokoro adapter does not support pitch shifting; use --pitches=0")
    if not voice_id or voice_id[0] not in ("a", "b"):
        raise ValueError("This adapter supports Kokoro American (a*) and British (b*) English voices")
    if not 0.5 <= float(rate) <= 2.0:
        raise ValueError("Kokoro speed must be between 0.5 and 2.0")
    if not text.strip():
        raise ValueError("Text cannot be empty")

    # Kokoro's voice/style sampling uses PyTorch randomness. Make each requested
    # variant reproducible within a fixed package/model/runtime environment.
    import torch

    torch.manual_seed(int(seed))
    pipeline, model_dir = _pipeline(voice_id[0])
    voice_path = os.path.join(model_dir, "voices", voice_id + ".pt")
    if not os.path.isfile(voice_path):
        raise FileNotFoundError("Voice not found in pinned snapshot: %s" % voice_path)
    chunks = [
        np.asarray(audio, dtype=np.float32)
        for _, _, audio in pipeline(
            text, voice=voice_path, speed=float(rate), split_pattern=r"\n+"
        )
    ]
    if not chunks:
        raise RuntimeError("Kokoro returned no audio for %r" % text)
    audio = np.concatenate(chunks)
    if not np.isfinite(audio).all() or not len(audio):
        raise RuntimeError("Kokoro returned invalid audio")
    sf.write(str(output_path), audio, 24000, subtype="PCM_16")
