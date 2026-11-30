# Dataset and license audit

This project includes no speech recordings, TTS voices, pretrained acoustic weights, openWakeWord models, or ambient-noise files. Its classifier is initialized from random weights and trained from scratch. A generated model inherits provenance/terms considerations from its training data; do not distribute one until the actual source/voice rights have been reviewed.

## openWakeWord assessment

The official openWakeWord repository is Apache-2.0 for code, but its README identifies the bundled pretrained models as CC BY-NC-SA 4.0 because of training-data provenance. This project therefore does not import openWakeWord code, models, embedding weights, training samples, or model-generation assets. A scratch-trained CNN avoids that model-license dependency. This choice trades the benefit of a pretrained speech representation for a requirement to curate enough high-quality AMORA positives and negatives ourselves. See the [official repository and license notes](https://github.com/dscripka/openWakeWord#license).

## Code and dependencies

The training code has no third-party model code. The repository does not currently provide a root-level software license, so this folder does not declare a new project license. Review the dependency licenses before redistributing a complete environment or executable.

| Component | Pin | License/provenance status |
|---|---:|---|
| Python | 3.11 recommended | Runtime; no model assets |
| NumPy | 1.26.4 | BSD family; verify wheel notices for redistributed environment |
| SciPy | 1.15.3 | BSD family; verify wheel notices |
| SoundFile | 0.13.1 | BSD family; libsndfile build provenance depends on wheel |
| PyYAML | 6.0.2 | MIT |
| PyTorch | 2.7.1 | BSD-style project license with third-party notices in distribution |
| Core ML Tools | 8.3.0 | [BSD-3-Clause](https://github.com/apple/coremltools/blob/main/LICENSE.txt) |
| pytest | 8.3.5 | MIT; test-only |
| setuptools | 75.8.2 | MIT; build backend only |

These are training/conversion dependencies only. The production plan is Core ML plus macOS Core ML framework; it does not call Python or package PyTorch. The Core ML package itself has no third-party pretrained weights.

## Selected generation and audio sources (local assets are ignored by Git)

| Source | Intended use | License/provenance | Conditions |
|---|---|---|---|
| Kokoro-82M v1.0, English voices | Diverse positives and phonetic hard negatives | Upstream Hugging Face model card declares Apache-2.0 for weights. Snapshot used by this workflow: [`70bb171837b48bc81a57a8f5d63ea1e655c54ab6`](https://huggingface.co/hexgrad/Kokoro-82M/tree/70bb171837b48bc81a57a8f5d63ea1e655c54ab6). The card says its model training used permissive/non-copyrighted audio, and lists SIWIS (CC BY 4.0) and Koniwa (CC BY 3.0) as components. | The upstream card is a project-level declaration, not a voice-by-voice grant or full dataset inventory. Kokoro does not state a separate license for generated waveforms. The eSpeak NG executable used for phonemization is GPL-3.0-or-later; it is a data-prep tool and is not bundled into AMORA. Keep generated speech local and exclude the resulting wake-word model from external distribution until derivative/output rights and attribution are reviewed for AMORA's intended release. Pin package and snapshot; retain voice IDs, package lock, exact audio hashes, and attribution. |
| Google Speech Commands v0.02 | Short ordinary speech negatives | CC BY 4.0; Google describes the dataset and the license. [Google overview](https://research.google/blog/launching-the-speech-commands-dataset/) · [original archive](http://download.tensorflow.org/data/speech_commands_v0.02.tar.gz) | Attribution required. Use only as negatives after checking the archive's accompanying notices and excluding any accidental target-word utterance. Archive is not bundled and its upstream URL is HTTP; download only through a trusted source and verify a separately obtained SHA-256 before use. |
| Personal pronunciation recordings | Optional personalized positives | Participant's recording and explicit permission | Record only during active participation/consent. Keep local and ignored. Do not upload without separate explicit consent. |
| MUSAN / OpenSLR SLR17 and `corypaik/musan` mirror | Continuous ordinary speech, music, and noise negatives | [OpenSLR lists CC BY 4.0](https://www.openslr.org/17/) and [publishes an official MD5](https://www.openslr.org/resources/17/checksum.md5); the mirror's source maps have heterogeneous terms | Never infer an individual asset's license from the mirror's top-level CC BY badge. Review the exact config/source mapping at the pinned dataset revision and retain the source map with every prepared dataset. The Stage 2B subset tool admits selected FreeSound assets only where the source map says Public Domain, SoundBible assets only with per-item Public Domain or CC BY 3.0 mapping, RFM music under CC BY 3.0 with track title/credit, and LibriVox speech under the map's Public Domain statement. Other mixed music sources are excluded unless a separately reviewed mapping proves permissive terms. The mirror's LibriVox map does not provide reliable speaker IDs; splits group each recording/source, not verified people. The subset tool fetches noise items individually and only selected Parquet shards for music/speech. Retain attribution and do not redistribute these materials or claim rights beyond mapped source terms. |
| Mozilla Common Voice | Ordinary speech negatives | [Mozilla terms state CC0](https://commonvoice.mozilla.org/dav/terms) | Current access is through Mozilla Data Collective; download/access terms may require an account. Verify the specific release datasheet/terms. No files are included. |
| Room impulse responses | Reverb augmentation | Not selected | License varies; do not use until the exact archive and files are audited. |

Kokoro's published model page is the primary licensing record: [license and training-data summary](https://huggingface.co/hexgrad/Kokoro-82M). It states Apache-2.0 for the weights, gives a broad training-data summary, and lists the two CC-BY sources above; it does not provide a complete itemized corpus inventory or explicit generated-audio license. Thus this is a pinned, usable research/training source, but not a license approval to distribute AMORA's resulting model. The pinned repo snapshot includes model config, weights and voice tensors. The adapter requires that local pinned snapshot and does not fetch mutable `main` at synthesis time.

The optional TTS package is pinned in `tts-requirements.txt` (`kokoro==0.9.4`, `huggingface_hub==0.33.4`) and must be installed into the isolated training environment. Kokoro uses `misaki`; American/British English G2P may fall back to eSpeak NG. eSpeak NG is GPL-3.0-or-later (see [upstream license](https://github.com/espeak-ng/espeak-ng/blob/master/COPYING)); only the executable is used to create local data, and it is not linked into or shipped with the app. Record the actual executable version (`espeak-ng --version`) and `pip freeze` for each corpus generation. The pinned TTS environment is separate from the Core ML runtime.

The training pipeline enforces nonblank license/source metadata and an operator-set `license_reviewed` flag. It cannot validate a license or determine whether use in model training/distribution is permitted. The flag is an audit record only.

## Integrity, privacy, and release gate

The generic downloader accepts HTTPS and requires a checksum supplied independently from the source. It verifies before moving the file and writes source/license/checksum metadata. Use SHA-256 when the official source publishes it. MUSAN's official listing publishes MD5 only; that verifies transfer integrity but is weaker against intentional substitution.

Do not commit raw audio, generated speech, private user recordings, archives, voice model files, or checkpoints. `.gitignore` excludes these. Manifests and model metadata can still reveal source names and voice IDs; review them before publishing. Before sharing a trained artifact, confirm training-data terms, model-output/derivative terms, attribution obligations, and each included dependency notice for the actual asset versions used.
