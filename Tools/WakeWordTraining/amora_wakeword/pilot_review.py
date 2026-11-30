"""Local-only, consent-gated human audio review for the AMORA pilot."""

import argparse
import csv
import datetime as dt
import hashlib
import json
import math
import mimetypes
import os
import re
import shutil
import subprocess
import threading
import uuid
from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote


class ReviewGateError(ValueError):
    pass


class ReviewerConflictError(ReviewGateError):
    pass


def _sha256(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _parse_date(value):
    try:
        return dt.date.fromisoformat(str(value))
    except (TypeError, ValueError):
        return None


def _has_current_consent_record(consent, speaker, today):
    """Fail closed unless the ledger contains a current, scoped consent record."""
    if not consent or consent.get("speaker_id") != speaker:
        return False
    if consent.get("recording") is not True or consent.get("local_evaluation") is not True:
        return False
    if consent.get("consent_scope_version") != "amora-remote-recording-v1":
        return False
    try:
        consented_at = dt.datetime.fromisoformat(str(consent.get("consented_at_utc", "")).replace("Z", "+00:00"))
    except ValueError:
        return False
    if consented_at.tzinfo is None or consented_at.date() > today:
        return False
    retention_end = _parse_date(consent.get("retention_until"))
    return retention_end is not None and retention_end >= today


def _probe_duration(audio_path):
    ffprobe = shutil.which("ffprobe")
    if not ffprobe and Path("/opt/homebrew/bin/ffprobe").is_file():
        ffprobe = "/opt/homebrew/bin/ffprobe"
    if not ffprobe:
        raise ReviewGateError("ffprobe is required to validate review onset values")
    result = subprocess.run(
        [ffprobe, "-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", str(audio_path)],
        capture_output=True, text=True,
    )
    if result.returncode:
        raise ReviewGateError("Could not inspect audio duration")
    try:
        duration = float(result.stdout.strip())
    except ValueError as exc:
        raise ReviewGateError("Audio duration is unavailable") from exc
    if not math.isfinite(duration) or duration <= 0:
        raise ReviewGateError("Audio duration is invalid")
    return duration


def load_authorized_queue(pilot_root, today=None):
    """Return only files with a matching, unexpired local-evaluation consent."""
    root = Path(pilot_root).resolve()
    if not (root / "PILOT_ONLY_DO_NOT_TRAIN.txt").is_file():
        raise ReviewGateError("Pilot-only sentinel is missing")
    register_path = root / "review" / "independent-review-register.csv"
    ledger_path = root / "local-consent-ledger.jsonl"
    if not register_path.is_file() or not ledger_path.is_file():
        raise ReviewGateError("Pilot review register or consent ledger is missing")
    today = today or dt.date.today()

    consents = {}
    for line_no, line in enumerate(ledger_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        try:
            consent = json.loads(line)
            consents[consent["consent_id"]] = consent
        except (json.JSONDecodeError, KeyError) as exc:
            raise ReviewGateError("Invalid consent ledger row %d" % line_no) from exc

    eligible = []
    with register_path.open(newline="", encoding="utf-8-sig") as stream:
        for record in csv.DictReader(stream):
            speaker = record.get("speaker_id", "").strip()
            session = record.get("session_id", "").strip()
            filename = record.get("audio_filename", "").strip()
            consent_id = ""
            log_path = root / "incoming" / speaker / session / "recording-log.csv"
            if log_path.is_file():
                with log_path.open(newline="", encoding="utf-8-sig") as log_stream:
                    for log_row in csv.DictReader(log_stream):
                        if log_row.get("audio_filename") == filename:
                            consent_id = (log_row.get("consent_id") or "").strip()
                            break
            consent = consents.get(consent_id)
            if not _has_current_consent_record(consent, speaker, today):
                continue

            audio_path = root / "incoming" / speaker / session / filename
            if not audio_path.is_file():
                continue
            resolved = audio_path.resolve()
            if root not in resolved.parents:
                continue
            expected_hash = record.get("audio_sha256", "").strip().lower()
            expected_size = (record.get("file_size_bytes") or "").strip()
            if not expected_hash or _sha256(resolved) != expected_hash:
                raise ReviewGateError("Audio hash does not match review register: %s/%s" % (speaker, filename))
            if expected_size and resolved.stat().st_size != int(expected_size):
                raise ReviewGateError("Audio size does not match review register: %s/%s" % (speaker, filename))
            key = hashlib.sha256((speaker + "\0" + session + "\0" + filename + "\0" + expected_hash).encode("utf-8")).hexdigest()
            eligible.append({
                "item_id": key,
                "speaker_id": speaker,
                "session_id": session,
                "audio_filename": filename,
                "audio_sha256": expected_hash,
                "consent_id": consent_id,
                "review_flags": record.get("review_flags", ""),
                "duration_seconds": _probe_duration(resolved),
                "_audio_path": resolved,
            })
    return eligible


def load_verified_reviewers(registry_path):
    """Read verified reviewer identities, participant conflicts, and exact access scopes."""
    path = Path(registry_path)
    if not path.is_file():
        return []
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise ReviewGateError("Reviewer registry JSON is invalid") from exc
    reviewers = document.get("reviewers")
    if document.get("schema_version") != 1 or not isinstance(reviewers, list):
        raise ReviewGateError("Reviewer registry schema is invalid")
    seen = set()
    verified = []
    for entry in reviewers:
        reviewer_id = str(entry.get("reviewer_id", "")).strip()
        conflicts = entry.get("participant_speaker_ids")
        reviewer_speakers = entry.get("reviewer_speaker_ids")
        authorized_speakers = entry.get("authorized_speaker_ids")
        authorized_recordings = entry.get("authorized_recording_ids")
        verified_at = str(entry.get("verified_at_utc", "")).strip()
        verified_by = str(entry.get("verified_by", "")).strip()
        if (not reviewer_id or reviewer_id in seen or not isinstance(conflicts, list)
                or not isinstance(reviewer_speakers, list)):
            raise ReviewGateError("Reviewer registry has a blank/duplicate ID or invalid conflict list")
        if not isinstance(authorized_speakers, list) or not isinstance(authorized_recordings, list):
            raise ReviewGateError("Reviewer registry is missing explicit speaker and recording access scopes")
        authorized_speakers = sorted(set(str(x).strip() for x in authorized_speakers if str(x).strip()))
        authorized_recordings = sorted(set(str(x).strip() for x in authorized_recordings if str(x).strip()))
        if not authorized_speakers or not authorized_recordings:
            continue
        if entry.get("identity_verified") is not True or not verified_by or not verified_at:
            continue
        try:
            parsed = dt.datetime.fromisoformat(verified_at.replace("Z", "+00:00"))
        except ValueError:
            continue
        if parsed.tzinfo is None:
            continue
        seen.add(reviewer_id)
        verified.append({
            "reviewer_id": reviewer_id,
            "reviewer_speaker_ids": sorted(set(str(x).strip() for x in reviewer_speakers if str(x).strip())),
            "participant_speaker_ids": sorted(set(
                [str(x).strip() for x in conflicts if str(x).strip()]
                + [str(x).strip() for x in reviewer_speakers if str(x).strip()]
            )),
            "authorized_speaker_ids": authorized_speakers,
            "authorized_recording_ids": authorized_recordings,
            "identity_verified": True,
            "verified_by": verified_by,
            "verified_at_utc": verified_at,
        })
    return verified


def allowed_reviewers(item, reviewers):
    return [
        reviewer for reviewer in reviewers
        if item["speaker_id"] in reviewer["authorized_speaker_ids"]
        and item["item_id"] in reviewer["authorized_recording_ids"]
        and item["speaker_id"] not in reviewer["participant_speaker_ids"]
    ]


def load_reviewable_queue(pilot_root, today=None):
    """Expose audio only when consent and at least one verified independent reviewer exist."""
    reviewers = load_verified_reviewers(Path(pilot_root) / "review" / "reviewer-registry.json")
    return [item for item in load_authorized_queue(pilot_root, today=today)
            if allowed_reviewers(item, reviewers)]


def validate_review_submission(item, reviewer, payload, now=None):
    """Validate a human submission; approval is only an explicit valid action."""
    reviewer_conflicts = set(reviewer.get("participant_speaker_ids", [])) | set(reviewer.get("reviewer_speaker_ids", []))
    if item["speaker_id"] in reviewer_conflicts:
        raise ReviewerConflictError("A reviewer cannot review or approve their own recording")
    if (item["speaker_id"] not in reviewer.get("authorized_speaker_ids", [])
            or item["item_id"] not in reviewer.get("authorized_recording_ids", [])):
        raise ReviewGateError("Recording is outside this reviewer's explicit authorization scope")
    if reviewer.get("identity_verified") is not True:
        raise ReviewGateError("Reviewer identity is not verified")
    required = ("phrase_confirmation", "event_start_seconds", "audio_quality", "observations", "action")
    missing = [key for key in required if key not in payload or payload[key] is None or str(payload[key]).strip() == ""]
    if missing:
        raise ReviewGateError("Missing review fields: " + ", ".join(missing))
    phrase = str(payload["phrase_confirmation"]).strip()
    quality = str(payload["audio_quality"]).strip()
    observations = str(payload["observations"]).strip()
    action = str(payload["action"]).strip()
    if phrase not in ("AMORA_ONCE", "NOT_AMORA", "UNCLEAR"):
        raise ReviewGateError("Invalid spoken-phrase result")
    if quality not in ("ACCEPTABLE", "NEEDS_ATTENTION", "UNCERTAIN"):
        raise ReviewGateError("Invalid audio-quality result")
    if action not in ("APPROVE", "REJECT", "PENDING"):
        raise ReviewGateError("Invalid review disposition")
    onset_value = str(payload["event_start_seconds"]).strip()
    onset = None
    if onset_value.lower() not in ("not provided", "not applicable"):
        try:
            onset = float(onset_value)
        except ValueError as exc:
            raise ReviewGateError("Event onset must be numeric or explicitly Not provided") from exc
        if not math.isfinite(onset) or onset < 0 or onset >= float(item["duration_seconds"]):
            raise ReviewGateError("Event onset must fall within the original clip")
    if phrase == "AMORA_ONCE" and onset is None:
        raise ReviewGateError("A confirmed AMORA recording requires a measured event onset")
    if action == "APPROVE":
        if phrase != "AMORA_ONCE" or quality != "ACCEPTABLE" or onset is None:
            raise ReviewGateError("Approval requires AMORA_ONCE, acceptable quality, and a valid onset")
    if not observations:
        raise ReviewGateError("Observations are required; enter 'No issues observed' when appropriate")

    now = now or dt.datetime.now(dt.timezone.utc)
    if now.tzinfo is None:
        raise ReviewGateError("Submission timestamp must be timezone-aware")
    return {
        "submission_id": str(uuid.uuid4()),
        "submitted_at_utc": now.astimezone(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
        "reviewer_id": reviewer["reviewer_id"],
        "reviewer_identity_verified": True,
        "reviewer_verified_by": reviewer["verified_by"],
        "reviewer_registry_verified_at_utc": reviewer["verified_at_utc"],
        "speaker_id": item["speaker_id"],
        "session_id": item["session_id"],
        "audio_filename": item["audio_filename"],
        "audio_sha256": item["audio_sha256"],
        "consent_id": item["consent_id"],
        "phrase_confirmation": phrase,
        "event_start_seconds": onset if onset is not None else "Not provided",
        "audio_quality": quality,
        "observations": observations,
        "disposition": action,
        "review_approved": action == "APPROVE",
    }


_WRITE_LOCK = threading.Lock()


def append_review_submission(pilot_root, record):
    path = Path(pilot_root) / "review" / "submissions.jsonl"
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND
    fd = os.open(str(path), flags, 0o600)
    try:
        with _WRITE_LOCK:
            os.write(fd, (json.dumps(record, sort_keys=True) + "\n").encode("utf-8"))
    finally:
        os.close(fd)


class ReviewHandler(BaseHTTPRequestHandler):
    def __init__(self, *args, pilot_root=None, **kwargs):
        self.pilot_root = Path(pilot_root).resolve()
        super().__init__(*args, **kwargs)

    def log_message(self, fmt, *args):
        return

    def _send(self, status, content, content_type):
        if isinstance(content, str):
            content = content.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(content)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'self'; media-src 'self'; connect-src 'self'; script-src 'self'; style-src 'self'")
        self.end_headers()
        self.wfile.write(content)

    def _authorized(self):
        items = load_reviewable_queue(self.pilot_root)
        by_id = {item["item_id"]: item for item in items}
        reviewers = load_verified_reviewers(self.pilot_root / "review" / "reviewer-registry.json")
        return by_id, reviewers

    def do_GET(self):
        route = self.path.split("?", 1)[0]
        if route == "/":
            page = self.pilot_root / "review" / "review_app.html"
            if not page.is_file():
                self._send(404, "Review interface is missing", "text/plain; charset=utf-8")
                return
            self._send(200, page.read_text(encoding="utf-8"), "text/html; charset=utf-8")
            return
        if route == "/app.js":
            script = self.pilot_root / "review" / "review_app.js"
            if not script.is_file():
                self._send(404, "Review interface script is missing", "text/plain; charset=utf-8")
                return
            self._send(200, script.read_text(encoding="utf-8"), "text/javascript; charset=utf-8")
            return
        if route == "/api/queue":
            by_id, reviewers = self._authorized()
            consent_items = load_authorized_queue(self.pilot_root)
            public_items = []
            for item in by_id.values():
                public_items.append({key: value for key, value in item.items() if not key.startswith("_") and key != "consent_id"})
                public_items[-1]["allowed_reviewer_ids"] = [r["reviewer_id"] for r in allowed_reviewers(item, reviewers)]
            self._send(200, json.dumps({
                "items": public_items,
                "reviewers": [r["reviewer_id"] for r in reviewers],
                "consent_eligible_hidden_count": max(0, len(consent_items) - len(public_items)),
                "pending_consent_count": max(0, 60 - len(consent_items)),
            }), "application/json; charset=utf-8")
            return
        match = re.fullmatch(r"/audio/([a-f0-9]{64})", route)
        if match:
            by_id, _ = self._authorized()
            item = by_id.get(match.group(1))
            if not item:
                self._send(404, "Audio unavailable", "text/plain; charset=utf-8")
                return
            self._send_audio(item["_audio_path"])
            return
        self._send(404, "Not found", "text/plain; charset=utf-8")

    def _send_audio(self, path):
        size = path.stat().st_size
        start, end, status = 0, size - 1, 200
        range_header = self.headers.get("Range", "")
        if range_header:
            found = re.fullmatch(r"bytes=(\d*)-(\d*)", range_header.strip())
            if not found:
                self._send(416, "Invalid byte range", "text/plain; charset=utf-8")
                return
            first, last = found.groups()
            if first:
                start = int(first)
                end = int(last) if last else size - 1
            elif last:
                length = int(last)
                start = max(0, size - length)
            if start >= size or end < start:
                self._send(416, "Byte range not satisfiable", "text/plain; charset=utf-8")
                return
            end = min(end, size - 1)
            status = 206
        length = end - start + 1
        with path.open("rb") as stream:
            stream.seek(start)
            data = stream.read(length)
        self.send_response(status)
        self.send_header("Content-Type", mimetypes.guess_type(path.name)[0] or "application/octet-stream")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        if status == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        if self.path != "/api/review":
            self._send(404, "Not found", "text/plain; charset=utf-8")
            return
        origin = self.headers.get("Origin")
        expected_origin = "http://127.0.0.1:%d" % self.server.server_port
        if origin and origin != expected_origin:
            self._send(403, "Cross-origin requests are not accepted", "text/plain; charset=utf-8")
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0 or length > 32768:
                raise ReviewGateError("Invalid request size")
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            by_id, reviewers = self._authorized()
            item = by_id.get(str(payload.get("item_id", "")))
            if not item:
                raise ReviewGateError("Recording is not available for review under current consent")
            reviewer = next((r for r in reviewers if r["reviewer_id"] == payload.get("reviewer_id")), None)
            if not reviewer:
                raise ReviewGateError("Reviewer is not in the verified local reviewer registry")
            record = validate_review_submission(item, reviewer, payload)
            append_review_submission(self.pilot_root, record)
            self._send(201, json.dumps({"saved": True, "review_approved": record["review_approved"], "submission_id": record["submission_id"]}), "application/json; charset=utf-8")
        except (ReviewGateError, json.JSONDecodeError, UnicodeDecodeError, TypeError, ValueError) as exc:
            self._send(400, json.dumps({"saved": False, "error": str(exc)}), "application/json; charset=utf-8")


def serve(pilot_root, port=8765):
    root = Path(pilot_root).resolve()
    if not (root / "PILOT_ONLY_DO_NOT_TRAIN.txt").is_file():
        raise ReviewGateError("Pilot-only sentinel is missing")
    server = ThreadingHTTPServer(("127.0.0.1", int(port)), partial(ReviewHandler, pilot_root=root))
    print("AMORA pilot review is local-only: http://127.0.0.1:%d/" % server.server_port)
    print("Stop the server with Ctrl-C. Unconsented recordings are not served.")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pilot-root", default="data/human-recording-pilot")
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    serve(args.pilot_root, args.port)


if __name__ == "__main__":
    main()
