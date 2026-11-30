# AMORA wake-word roadmap

## Current evidence (2026-10-30 MPS run)

- The 3,354-row synthetic/curated experiment is checksum-valid and the MPS run is retained. This run is a baseline for comparison only.
- At the fixed validation-selected threshold 0.90, the held-out voice-specific synthetic validation positives were 0/30 detected, while the held-out synthetic test voice was 29/30 detected. The split contains different generated voices, so this is evidence of voice-domain shift, not independent human recall.
- Validation false activation rate was 5.885/hour (14 events over 2.378829 scored hours); held-out test rate was 1.813/hour (11 events over 6.067044 scored hours). Neither meets the predeclared target below.
- Core ML conversion/parity is technically verified. This is not product validation.

## Data collection priorities

1. Collect approved natural `AMORA` positives from at least 50 consenting volunteers: at least 20 train speakers, 10 validation speakers, and 20 locked-test speakers. Capture at least 10 utterances per volunteer over two sessions. Vary microphones, speaking distance (near/normal/far), broad accent/language, speaking style, room, and background noise. Do not collect names or contact details in the audio manifest.
2. Record hard-negative speech and phonetic confusables (including similar syllable sequences and ordinary speech containing partial matches), plus household, music, outdoor, and quiet conditions. Preserve continuous negative recordings and their measured exposure duration.
3. Have a reviewer other than the speaker confirm each positive phrase, event onset, clipping, and negative label. Preserve immutable original WAV files and SHA-256 checksums; use the consent-gated recorder and manifest builder rather than editing CSV rows.
4. Keep all takes and sessions from one speaker in the same split. Reserve whole speakers for validation/test. Keep sessions, source groups, and identical audio hashes disjoint across splits. Lock the test manifest before threshold selection; after any test review, treat that set as spent and create a new independent test set for subsequent model changes.
5. Add hard examples discovered in validation to training only after the current evaluation cycle; do not move test examples into training or retune on test outcomes.

## Frozen human speaker split plan

- `config.yaml` retains the 80/10/10 item-level split for the synthetic/curated baseline. Human acceptance speakers use the separate exact-count roster in `project.human_acceptance_speaker_counts`: 20 train, 10 validation, and 20 locked-test speakers.
- Create the acceptance plan once from the 50 recruited anonymous speaker IDs with `python -m amora_wakeword.speaker_splits create-plan`. The deterministic seeded assignment is written to a new CSV with a SHA-256 integrity lock. Ingestion requires this plan, verifies all 50 speakers are present, and assigns every session from each speaker to the recorded split.
- The six-person pilot has its own IDs and `data/human-recording-pilot/` root. It produces no acceptance manifest and the acceptance importer refuses its pilot sentinel. Never reuse pilot speakers in the 50-person acceptance cohort.
- Lock the completed acceptance manifest before validation threshold selection. Its hash and plan hash are fixed in a create-only lock record. Freeze one test release from the validation report, selected threshold, and checkpoint. Test evaluation requires that release, verifies all hashes and the threshold, claims a one-time marker before scoring, and refuses a second evaluation or report overwrite. Any model, threshold, or manifest change requires a new independent locked test cohort.

## Acceptance criteria before a product-readiness claim

- Freeze a written detector and evaluation protocol before collecting the next locked test cohort.
- Validation must include at least 100 independent positive utterances from at least 10 speakers and 10 hours of continuous negatives. The threshold is chosen without test data and must simultaneously meet the positive and false-activation targets below; if no threshold meets both, reject the model and improve data/modeling rather than selecting a test-favorable threshold.
- Locked independent positive test: at least 200 utterances from at least 20 speakers, at least two recording sessions per speaker, with no speaker/session overlap with training or validation. False reject rate <=5% overall and <=10% in every adequately sampled predeclared subgroup (accent/language, device class, distance, and background condition). Report binomial confidence intervals and speaker-clustered summaries.
- Locked continuous-negative test: at least 20 hours spanning speech, phonetic confusables, music, household, outdoor, and quiet settings; one-sided 95% Poisson upper confidence bound for false activations <=1/hour overall. Report each category separately and ensure no category has an observed rate >2/hour.
- Test threshold is exactly the validation-selected threshold; evaluate the locked test cohort once. Any change to weights, preprocessing, trigger logic, threshold, or test manifest invalidates this test result and requires a new locked test cohort.
- Keep Core ML conversion parity and Mac runtime checks separate from acoustic-quality acceptance. Require representative-device runtime and end-to-end activation checks before release.

## Next gate

The current MPS model fails the validation positive-recall and false-activation budgets. Do not ship or present it as production-ready. The next model run should wait until the independent, consented human cohort and the hard-negative coverage are available and pass the manifest checks.
