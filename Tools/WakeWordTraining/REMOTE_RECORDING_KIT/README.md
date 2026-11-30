# Remote recording kit

Send `PARTICIPANT_INSTRUCTIONS.md`, `CONSENT.txt`, and one copy of `recording-log.csv` per session to each volunteer. The coordinator should assign anonymous speaker IDs and globally unique session IDs such as `spk-7K4M2-s1` and `spk-7K4M2-s2`. Keep any identity-to-code list outside this kit and separate from audio.

## Intake folders

Copy returned material without changing originals into:

```text
data/human-recordings/
  local-consent-ledger.jsonl       # coordinator-maintained, private
  incoming/
    spk-7K4M2/
      session-1/
        recording-log.csv
        take-01.m4a
        take-02.wav
        ...
      session-2/
        recording-log.csv
        take-01.m4a
        ...
```

The volunteer's `recording-log.csv` is read directly by the ingestion tool; no per-file JSON sidecars are needed for remote submissions. The coordinator fills `review_approved: true` only after independent review, records `event_start_seconds` from the start of each original clip, and enters the matching `consent_id`. The checksum may remain blank because the tool computes it from the unchanged original. The consent ID must match a ledger entry. Do not put names or contact details in the ledger or log.

The ledger is JSON Lines: one JSON object per participant. `consent-ledger-entry-template.json` shows the fields and the current default scope. Required fields are `consent_id`, `speaker_id`, `recording`, `local_evaluation`, and `internal_model_training`; preserve external-sharing choice, consent date, retention, and withdrawal information in the private local ledger. Only include an eligible participant when the first three fields are true. Keep the ledger private and never put it into a shared archive.

The custodian then uses the normal ingestion command in `HUMAN_POSITIVE_COLLECTION.md`. The tool retains originals, creates a separate normalized copy under `data/human-recordings/normalized/`, checks checksums/decodability/consent/review/provenance, rejects duplicate original audio, and relies on the dataset validator to reject speaker, session, source-group, or exact-audio split leakage. MP3/M4A/AAC/CAF conversion uses `ffmpeg`, or macOS `afconvert` when available; volunteers do not install anything. The manifest output must be a new path; never reuse an existing manifest path.

The six-person pilot roster is in `PILOT_SPEAKER_SESSIONS.csv`; follow `PILOT_WORKFLOW.md` and keep all returned files under the separate `data/human-recording-pilot/` root. The pilot is excluded from acceptance manifests and model evaluation. The acceptance cohort uses a separate frozen, deterministic 20/10/20 speaker plan; see `ROADMAP.md` and `HUMAN_POSITIVE_COLLECTION.md`. Acceptance gates also require substantially more held-out positives and continuous negatives than the pilot collects.
