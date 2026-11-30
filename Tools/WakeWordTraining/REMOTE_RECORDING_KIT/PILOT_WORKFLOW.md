# Six-person pilot workflow (not acceptance data)

This pilot is for checking whether remote instructions, file transfer, and recording conditions are clear. It is **not** a training, validation, or test cohort and must not be used to choose thresholds or claim acceptance.

## Participant assignments

The coordinator assigns one row from `PILOT_SPEAKER_SESSIONS.csv` to each volunteer. Send that participant the standard participant instructions and consent form, two copies of `recording-log.csv`, and only their own speaker/session codes. Do not send the full roster to participants. The roster contains no names; keep any contact-to-code mapping separately.

## Pilot intake location

Keep pilot files outside the acceptance root:

```text
Tools/WakeWordTraining/data/human-recording-pilot/
  PILOT_ONLY_DO_NOT_TRAIN.txt
  local-consent-ledger.jsonl
  incoming/<pilot-speaker-id>/<pilot-session-id>/
    recording-log.csv
    take-01.<original-extension>
    ... five originals
```

The six participants follow the same recording request: 10 positive `AMORA` files total, five in each of two sessions. Keep each participant's consent record and both session logs. Review the files independently and note clarity issues. Preserve every returned original unchanged.

Do not pass this folder to the acceptance manifest builder or include it in training/evaluation manifests. No pilot manifest is produced. After reviewing the six submissions, update instructions or intake handling as needed, then recruit and assign a separate 50-speaker acceptance cohort using the frozen plan tool.
