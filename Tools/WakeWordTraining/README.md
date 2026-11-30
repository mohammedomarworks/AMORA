# AMORA Wake Word Training

This folder is a reproducible training and evaluation project for a **custom AMORA keyword model**. It trains a compact CNN from scratch on mono 16 kHz audio features. It does not use openWakeWord code or pretrained wake-word weights, and it does not bundle downloaded TTS voices or audio. A retained experimental MPS run is stored under `artifacts/amora-bm-daniel-v1-f877fbfa3de9-mps-20261030T0250/`; its measured synthetic-voice validation/test gap is documented in [ROADMAP.md](ROADMAP.md). It is not production validated.

The preferred deployment target is Core ML, using the macOS system runtime. Core ML Tools 8.3.0 documents PyTorch 2.7 support, and the exported ML Program targets macOS 13; the existing Swift package declares macOS 14, so the minimum OS target is compatible. This compatibility is a source-level assessment only until conversion and inference actually run. The Core ML package classifies fixed log-mel windows; it does not include the waveform-to-log-mel frontend. A later Swift integration must implement that frontend and verify feature and model equivalence before bundling it. This directory does not change the production wake-word detector.

## Environment

Use Python 3.11. The project's current system Python is 3.9 and is too old for the selected environment. Python training dependencies are isolated from the Swift package.

```sh
cd Tools/WakeWordTraining
python3.11 -m venv .venv
source .venv/bin/activate
python -m pip install --upgrade pip
python -m pip install -r requirements.txt
mkdir -p artifacts
python -m pip freeze > artifacts/environment.lock.txt
```

Top-level dependencies are pinned in `requirements.txt` and `pyproject.toml`; pip resolves their transitive dependencies when installing. Training can use CPU, Apple MPS when available, or Colab's CUDA GPU. For Apple Silicon MPS requirements see [PyTorch's MPS guide](https://docs.pytorch.org/docs/stable/notes/mps.html). Dataset archives, audio, checkpoints, reports, and virtual environments are ignored by Git.

## Prepare licensed audio

No audio assets or voice models are bundled. Before using an audio source, check the source's current terms and the rights for the particular voice/recording. The pipeline requires an operator-reviewed license identifier and source provenance for every manifest row. Third-party sources use HTTPS provenance/license URLs; participant recordings use opaque `local-consent://` references that point to the local-only consent ledger. That flag records a human review; it is not an automated legal determination.

### Local human recording

For consented participant recordings, use the local recorder and ingest CLI rather than editing manifest CSVs. See [HUMAN_POSITIVE_COLLECTION.md](HUMAN_POSITIVE_COLLECTION.md) for collection and review details.

```sh
# Optional microphone dependency; recordings remain local.
python -m pip install sounddevice
python -m amora_wakeword.record_human --label positive --phrase AMORA --clips 10

# After reviewing and approving the recorded takes, create a new manifest.
python -m amora_wakeword.ingest_human_recordings \
  --base-manifest data/manifest.csv \
  --recording-root data/human-recordings \
  --output data/manifest-with-human-v1.csv
```

The recorder requires separate recording, local evaluation, and model-training consent; external sharing is asked separately. It writes pseudonymous consent/provenance sidecars and checksums. The manifest builder refuses to overwrite an existing manifest and assigns every take/session from one speaker to a single split. Audio and the local consent ledger remain under ignored `data/`.

### Positive examples

The included Kokoro adapter uses the upstream `kokoro==0.9.4` English API, and the asset fetcher pins an immutable model/voice snapshot. Its English voice set includes `af_sarah`, `am_adam`, `bf_emma`, and `bm_george`; inspect the selected snapshot's `VOICES.md` and listen to every output before training. Kokoro is an optional data-generation dependency, not part of the wake-word runtime.

Install the optional TTS dependencies and eSpeak NG phonemizer:

```sh
python -m pip install -r tts-requirements.txt
# macOS: brew install espeak-ng
# Colab/Linux: sudo apt-get update && sudo apt-get install -y espeak-ng
python -m amora_wakeword.fetch_kokoro_assets --output data/kokoro-82m-70bb171
export AMORA_KOKORO_MODEL_DIR="$PWD/data/kokoro-82m-70bb171"
```

The TTS adapter implements:

```python
def synthesize(text, voice_id, output_path, rate, pitch, seed):
    # Write a WAV file to output_path. The adapter owns voice loading and synthesis.
    ...
```

Create a local `data/voices.json` with permitted voice IDs, a stable `source_group_id`, source URL, voice license, license URL, and a human-reviewed flag. TTS voice identifiers are not human speaker IDs: generated manifest rows leave `speaker_id` blank and group by TTS voice in `source_group_id`. Record the exact snapshot revision in each source field. The adapter supports rate changes and seeded synthesis; Kokoro does not expose pitch shifting, so use `--pitches=0`. Listen to a sample from every voice and confirm it says “AMORA”. The scripts report exact duplicates; they do not guarantee nominal variants are acoustically distinct.

```json
[
  {"voice_id":"af_sarah","source_group_id":"kokoro-voice:af_sarah","source":"hexgrad/Kokoro-82M; revision 70bb171837b48bc81a57a8f5d63ea1e655c54ab6","license":"Apache-2.0 (upstream model card; see DATASETS_AND_LICENSES.md)","license_url":"https://huggingface.co/hexgrad/Kokoro-82M","tts_engine":"Kokoro","tts_engine_version":"0.9.4","tts_model_revision":"70bb171837b48bc81a57a8f5d63ea1e655c54ab6","license_reviewed":"yes"},
  {"voice_id":"am_adam","source_group_id":"kokoro-voice:am_adam","source":"hexgrad/Kokoro-82M; revision 70bb171837b48bc81a57a8f5d63ea1e655c54ab6","license":"Apache-2.0 (upstream model card; see DATASETS_AND_LICENSES.md)","license_url":"https://huggingface.co/hexgrad/Kokoro-82M","tts_engine":"Kokoro","tts_engine_version":"0.9.4","tts_model_revision":"70bb171837b48bc81a57a8f5d63ea1e655c54ab6","license_reviewed":"yes"},
  {"voice_id":"bf_emma","source_group_id":"kokoro-voice:bf_emma","source":"hexgrad/Kokoro-82M; revision 70bb171837b48bc81a57a8f5d63ea1e655c54ab6","license":"Apache-2.0 (upstream model card; see DATASETS_AND_LICENSES.md)","license_url":"https://huggingface.co/hexgrad/Kokoro-82M","tts_engine":"Kokoro","tts_engine_version":"0.9.4","tts_model_revision":"70bb171837b48bc81a57a8f5d63ea1e655c54ab6","license_reviewed":"yes"},
  {"voice_id":"bm_george","source_group_id":"kokoro-voice:bm_george","source":"hexgrad/Kokoro-82M; revision 70bb171837b48bc81a57a8f5d63ea1e655c54ab6","license":"Apache-2.0 (upstream model card; see DATASETS_AND_LICENSES.md)","license_url":"https://huggingface.co/hexgrad/Kokoro-82M","tts_engine":"Kokoro","tts_engine_version":"0.9.4","tts_model_revision":"70bb171837b48bc81a57a8f5d63ea1e655c54ab6","license_reviewed":"yes"}
]
```

This four-voice example requests 120 samples with three speaking rates and ten seeds per voice. Expand the voice list with reviewed voices and inspect duplicate hashes rather than treating repeated copies of one voice as diversity.

```sh
python -m amora_wakeword.synthesize_positives \
  --adapter amora_wakeword.kokoro_adapter:synthesize --voices data/voices.json \
  --output data/generated-positive --manifest data/positives.csv \
  --rates 0.85,1.0,1.15 --pitches=0 --replicas 10 --seed 1701
```

Optional consent-based personalization: record only when the speaker is actively participating and has agreed to local use. Keep the recording in ignored `data/`, assign a unique speaker ID, record its source/permission and terms, and do not upload it to Colab or any provider unless that person explicitly consents. No microphone recorder or automatic upload is included.

### Negative examples

#### Curated MUSAN source subsets (Stage 2B)

`amora_wakeword.fetch_musan_subset` is the resumable subset route for
`corypaik/musan`. It is pinned to dataset revision
`76f9882cfa4475efe11508ac9aa32722f84ca5b7`, obtains individual noise assets via
the dataset-server rows API, and downloads only explicitly selected Parquet
shards for music/speech (the viewer's Parquet scan limit rejects those
configurations). Install the two bounded preparation dependencies with
`python -m pip install -r data-requirements.txt`. Review the actual copied
`data/ambient-manifests/licenses/corypaik-musan/<revision>/` source maps before
use. The script admits only exact source/config pairs it recognizes; mixed or
ambiguous FMA entries are excluded. Do not treat the mirror's overall CC BY
badge as an individual source license.

Example (uses disk/cache under ignored `data/` and may fetch several GB):

```sh
python -m pip install -r data-requirements.txt
python -m amora_wakeword.fetch_musan_subset \
  --noise-hours 6 --music-hours 4 --speech-hours 5 \
  --music-shards 9 --speech-shards 1
```

Noise is segmented into non-overlapping 30-second clips; recorded segments at
or below -35 dBFS RMS are categorized as `quiet` (not generated silence).
Explicit SoundBible source titles identify
household recordings such as a dishwasher, phone, door, and cooking; the rest
remain `environmental`. `speech` is continuous LibriVox audio and
`music` is attributed RFM music. All clips retain source URLs/asset IDs,
attribution, mapped license, parent/source SHA-256, and segment coordinates.
The same source recording stays in one split. The MUSAN LibriVox mapping
establishes public-domain status but does not provide reliable human speaker
IDs, so source-disjointness is guaranteed, while independent-speaker coverage
is not. The noise map's FreeSound statement applies to recordings selected by
the mirror as Public Domain; selected items are linked to their stable viewer
rows, not asserted to have a separately verified original creator page.

Combine generated and acquired manifests, then create deterministic
speaker/source-disjoint splits. Run split preparation with explicit proportions
if a sufficiently large corpus is available; target a held-out test exposure
of at least six hours, not just six hours pooled across the splits:

```sh
python -m amora_wakeword.combine_manifests data/curated.csv \
  data/positives.csv data/hard-negatives.csv \
  data/ambient-manifests/noise.csv data/ambient-manifests/music.csv \
  data/ambient-manifests/speech.csv
python -m amora_wakeword.prepare_dataset data/curated.csv data/manifest.csv \
  --seed 1701 --train 0.5 --validation 0.1
```

Do not use held-out test recordings for augmentation or threshold selection.
The generated positive set remains four Kokoro voices, so collect independent
human-spoken positives with explicit consent following
[`HUMAN_POSITIVE_COLLECTION.md`](HUMAN_POSITIVE_COLLECTION.md). Keep these
recordings local unless each participant separately consents to upload. This
source set and all resulting model artifacts remain restricted to internal
evaluation while Kokoro output and trained-derivative rights are unresolved.

Use several categories: ordinary speech, phonetic hard negatives, music, environmental/household sounds, and substantial silence/quiet audio. Google Speech Commands v0.02 is a source of short ordinary English words; MUSAN is the selected source for continuous speech, music and noise. Both require attribution and the selected files must be audited. For Speech Commands, index one word-folder at a time and group by the official filename speaker prefix so one person's utterances cannot cross splits:

```sh
python -m amora_wakeword.index_audio data/raw/speech_commands_v0.02/yes data/speech-yes.csv \
  --label negative --category speech --speaker-depth 0 \
  --speaker-regex '^([^_]+)_nohash_' \
  --source 'Google Speech Commands v0.02; word=yes' \
  --license 'CC BY 4.0' --license-url https://creativecommons.org/licenses/by/4.0/ \
  --license-reviewed yes
```

Do not use the official archive's HTTP link with the HTTPS-only downloader. If no trusted HTTPS mirror and independent checksum are available, download only from the source page using a trusted method, calculate and retain SHA-256 locally, and do not claim publisher-verified integrity.

`synthesize_hard_negatives` generates close phrases (for example “a more”, “Aurora”, “a mower”) using the same reviewed TTS voices:

```sh
python -m amora_wakeword.synthesize_hard_negatives \
  --adapter amora_wakeword.kokoro_adapter:synthesize --voices data/voices.json \
  --output data/generated-hard-negatives --manifest data/hard-negatives.csv
```

The default hard-negative prompt list is a starting point. Review each generated item to remove accidental AMORA pronunciations and add confusable phrases observed in your language/accent.

For optional non-speech and ordinary-speech ambient audio, OpenSLR lists MUSAN (SLR17) as CC BY 4.0 and describes it as music, speech, and noise. The corpus is about 11 GB. Review the actual included per-source terms before using any track, provide required attribution, and do not redistribute the archive or assume every component has identical terms. OpenSLR publishes `checksum.md5`; its official MD5 is an integrity check, not a cryptographic authenticity guarantee. Mozilla Common Voice audio is CC0 under Mozilla's terms, but current dataset access is through Mozilla Data Collective and may require an account. Neither dataset is downloaded automatically by this project.

Use the downloader only with an official HTTPS source and an independently obtained checksum. Prefer SHA-256; MUSAN's official page currently publishes MD5 only:

```sh
python -m amora_wakeword.download_asset \
  https://www.openslr.org/resources/17/musan.tar.gz data/raw/musan.tar.gz \
  --md5 0c472d4fc0c5141eca47ad1ffeb2a7df \
  --license 'CC BY 4.0; review individual source terms' \
  --source 'MUSAN SLR17; https://www.openslr.org/17/'
```

This download is very large. Do not download it unless you have enough disk space and have reviewed its contents. The downloader records the checksum and license/source in a sidecar file. It does not extract archives or decide whether individual files are suitable.

Create `data/ambient.csv` for selected local recordings. Each row must include `path,label,category,speaker_id,source_group_id,source,source_url,source_asset_id,attribution,license,license_url,license_reviewed`. Use a real `speaker_id` only when the dataset supplies a speaker identity; leave it blank otherwise. Put the stable speaker or recording/source grouping key in `source_group_id` so all segments from one recording stay in one split. Paths are relative to that CSV. The combine step computes each file's SHA-256; training/evaluation verify it. Keep enough continuous negative audio to make false-activation-per-hour meaningful; report exposure hours and event count. A zero count over a short test is weak evidence: roughly six hours with zero events is needed just for a one-sided 95% Poisson upper bound near 0.5 events/hour.

For extracted datasets organized in directories, `index_audio` creates a CSV without copying audio. Review the license before running it, and choose `--speaker-depth` based on the source's actual grouping metadata:

```sh
python -m amora_wakeword.index_audio data/raw/musan/speech data/speech.csv \
  --label negative --category speech --speaker-depth 1 \
  --source 'MUSAN SLR17; subset speech; exact source/license reviewed' \
  --license 'CC BY 4.0 and any applicable per-source terms' \
  --license-url https://www.openslr.org/17/ --license-reviewed yes
```

Do not use the example blindly: inspect the extracted tree and per-source notices first. For speaker datasets, map supplied speaker metadata to `speaker_id`; folder depth is only a convenience when it actually encodes speakers. If the source supplies no speaker identity, leave that field blank, use a recording/source key in `source_group_id`, and document that speaker-disjointness cannot be established.

Combine and create deterministic speaker/source-group-disjoint splits:

```sh
python -m amora_wakeword.combine_manifests data/curated.csv \
  data/positives.csv data/hard-negatives.csv data/speech.csv data/music.csv data/environment.csv data/silence.csv
python -m amora_wakeword.prepare_dataset data/curated.csv data/manifest.csv --seed 1701
```

All samples sharing a known `speaker_id` or `source_group_id` are assigned to the same train, validation, or held-out test split. Keep test speakers and continuous negative recordings out of augmentation and threshold tuning. A realistic held-out test must include independently recorded human speakers and environments where each participant consented; synthetic validation is not evidence of real-world false-reject performance. Do not record or upload samples without each speaker's explicit participation and permission.

Optional augmentation uses only training positives and training negative audio as noise. It can also use separately curated, reviewed room-impulse-response WAVs:

```sh
python -m amora_wakeword.augment --manifest data/manifest.csv \
  --noise-manifest data/manifest.csv --output data/augmented --seed 1701 --copies 4
```

This writes `data/augmented-train.csv`, containing the original rows plus augmented training positives. It preserves validation/test rows unchanged. Noise/RIR licenses are retained in each mixed row. Do not use an RIR/noise source until its license is reviewed.

## Train and evaluate

The default configuration trains an `amora-cnn-small-v1` convolutional classifier on 1.28-second log-mel windows (40 mel bands, 10 ms hop). Audio is resampled with polyphase filtering and mixed to mono. The classifier has no pretrained weights. Class weighting, seeded initialization, early stopping on validation loss, and best-checkpoint saving are used. Streaming evaluation advances by 80 ms and requires two consecutive threshold crossings, with a configurable 1.5-second cooldown.

```sh
# Train (uses train + validation only)
python -m amora_wakeword.train --manifest data/augmented-train.csv \
  --config config.yaml --output artifacts/amora-cnn.pt --seed 1701

# Sweep thresholds on validation. Choose a threshold based on the tradeoff.
python -m amora_wakeword.evaluate --manifest data/augmented-train.csv \
  --config config.yaml --checkpoint artifacts/amora-cnn.pt \
  --split validation --output reports/validation.json

# After choosing a threshold using validation only, evaluate the held-out test.
python -m amora_wakeword.evaluate --manifest data/augmented-train.csv \
  --config config.yaml --checkpoint artifacts/amora-cnn.pt \
  --split test --threshold 0.70 --output reports/test.json
```

The held-out test command requires an explicit threshold so it cannot silently tune on test data. Reports include misses, false triggers/hour and audio exposure, category breakdown for speech/music/noise/hard negatives, average/p95 detection latency, model SHA-256, wall-clock and CPU inference latency, single-core utilization estimate, and process peak RSS. False triggers are de-duplicated with the configured cooldown. Read the report notes: these figures describe only the supplied files and Python CPU inference, not a deployment guarantee. Compare multiple seeds by passing `--seed`; retain each config, manifest, seed, training log, and report.

Use the predeclared acceptance gates and representative-cohort sizes in [ROADMAP.md](ROADMAP.md). Report actual values, confidence/coverage limitations, positive/negative counts, and never select a threshold on the held-out test.

## Export and native runtime checks

Export requires a held-out test report and the threshold selected on validation; the exact measured test metrics, data provenance, and `pip freeze` hash are copied into model metadata. The exported package is explicitly marked internal evaluation only and not cleared for distribution until every source and model-derivative right is resolved.

```sh
python -m amora_wakeword.export_coreml \
  --checkpoint artifacts/amora-cnn.pt --manifest data/augmented-train.csv \
  --threshold 0.70 --evaluation-report reports/test.json \
  --output artifacts/AMORAWakeWord.mlpackage \
  --environment-lock artifacts/environment.lock.txt \
  --metadata artifacts/model-metadata.json

# Run on macOS, where Core ML prediction is available.
python -m amora_wakeword.verify_coreml \
  --checkpoint artifacts/amora-cnn.pt --model artifacts/AMORAWakeWord.mlpackage
```

The equivalence command compares deterministic random log-mel tensors with PyTorch logits. It does not validate audio preprocessing equivalence or wake-word quality. The current package accepts `[1,1,126,40]` log-mel input; its hash and dataset/license provenance are written to metadata. A later Swift stage must implement and test the same 16 kHz mono log-mel frontend, compare intermediate feature tensors with this Python frontend, test Core ML predictions on actual WAV fixtures, benchmark sustained CPU/memory/latency on Apple Silicon, and then bundle a reviewed artifact with the signed `.app`. The artifact is not Swift-integration-ready until those checks pass.

## Google Colab

`notebooks/amora_wakeword_training.ipynb` is a Colab-ready orchestration notebook. From the repository root, prepare the project and data archives separately:

```sh
zip -r /private/tmp/WakeWordTraining.zip Tools/WakeWordTraining \
  -x '*/.venv/*' '*/data/*' '*/artifacts/*' '*/reports/*' '*/__pycache__/*'
cd Tools/WakeWordTraining/data
zip -r /private/tmp/amora-prepared-data.zip .
```

Upload them with those exact names. The notebook installs the pinned direct dependencies, saves the resolved `pip freeze` lock beside the model, runs the same CLI scripts, and leaves outputs in the Colab session. Private samples stay local unless each speaker explicitly consents to Colab upload. Since no training assets are committed, it stops until valid manifests/audio are supplied. Colab can train and export; Core ML prediction equivalence must be run later on macOS.

## Reproducibility and current status

- Python project version: `0.1.0`; model architecture ID: `amora-cnn-small-v1`.
- Config seed: `1701`; override with `--seed` to compare runs.
- Feature parameters, architecture, optimizer, split ratios, thresholds, and cooldown are in `config.yaml`.
- Each audio manifest records speaker group, source, license, license URL, review flag, label, and split. Keep the exact manifest with a private experiment record; do not commit audio.
- Training checkpoints, generated clips, caches, virtualenvs, and reports are ignored by Git.
- There is intentionally no trained AMORA model or measured performance in this commit.
