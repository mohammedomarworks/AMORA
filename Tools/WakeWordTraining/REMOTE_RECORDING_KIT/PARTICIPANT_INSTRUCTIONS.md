# AMORA voice recording: participant instructions

Thank you for helping evaluate AMORA's wake word. This packet asks you to record only your own voice. You do not need to install an app, Python, or any code.

## Before recording: consent

Please read the consent choices in `CONSENT.txt`. You may skip or stop at any time. Do not record or send audio unless you agree to all three required uses: making the recording, local evaluation, and internal AMORA model training. External sharing is a separate choice and should be marked **No** for this collection. Saying yes does not authorize publishing your voice, sharing it outside the AMORA project, or using it for other purposes. If you do not agree, do not send recordings.

The coordinator will give you an anonymous speaker code such as `spk-7K4M2`. Use it in the folder and form exactly as provided. Do not put your name, email, phone number, workplace, or other identifying details in filenames, audio, or metadata. The coordinator keeps any code-to-contact list separately from the audio.

## What to record

Record **10 positive utterances of the exact wake word “AMORA”**, one utterance per file. Complete **two separate sessions**, with **5 files per session**. Say “AMORA” once naturally in each file; do not add a name, sentence, or other words. Leave about half a second of silence before and after the word. Aim for a clip about 1–3 seconds long. Speak naturally; do not imitate a synthetic voice.

Across the ten clips, vary the conditions where practical: near, normal, and farther speaking distance; your usual device microphone and another available device if convenient; and a quiet room versus ordinary household background. Do not add loud noise or strain your voice. Write the actual device, approximate distance, room/background, and broad language/accent label (optional) in the recording log. The two sessions matter: do not record all ten in one sitting.

## Recording with a phone or computer

Use the built-in Voice Memos/Recorder app on a phone, or the built-in sound recorder on your computer. Choose the normal/default quality setting. Hold the device steady, keep the microphone unobstructed, and avoid clipping the word. Listen to each file once before sending it. If it is silent, distorted, cut off, or contains the wrong phrase, make a replacement and keep only the intended take in the submission folder.

Accepted original files: **WAV, FLAC, OGG/OGA, MP3, M4A, AAC, or CAF**. Send the original recording as created by your device. Do not edit, denoise, trim, normalize, or re-encode it. If your recorder offers WAV, use WAV; otherwise M4A/AAC or MP3 is fine. The AMORA project will make a separate 16 kHz, mono, PCM-16 WAV working copy when needed and will retain your original unchanged.

## Submission checklist

1. Put 5 audio files in each session folder. Name them `take-01` through `take-05` with the original extension, for example `take-01.m4a`.
2. Fill in that session's `recording-log.csv` (one row per file). Use the anonymous speaker/session codes supplied by the coordinator. Session codes must be unique across participants (for example `spk-7K4M2-s1` and `spk-7K4M2-s2`). Fill in the device, distance, optional accent/language, background condition, and date. Leave reviewer, event-onset, consent-ID, and checksum fields blank for the coordinator.
3. Complete `CONSENT.txt` and return it with the files. You can type your choices and date; do not add your name to the audio files or recording log. Return the consent form separately from audio if that is more comfortable, but include the supplied speaker code so the coordinator can match it.
4. Send both session folders and the consent form directly to the coordinator using the agreed private transfer method. Do not post them publicly or send them to a group chat.

The coordinator will tell you the agreed retention deadline for this collection. You can withdraw later by contacting the coordinator through the same channel you used to receive this packet and quoting your speaker code. Do not send the identity key with the audio.

## What happens after return

An independent reviewer checks the phrase, onset, and audio quality. A file is not included unless it passes review and the required consent is present. This request is for positive wake-word clips; the project roadmap specifies hard-negative and continuous-negative collection separately and does not set a per-volunteer negative-clip count. The six current volunteers are an initial collection only; six people do not meet AMORA's predeclared data targets for training, validation, or locked testing.
