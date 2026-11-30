"""Resumable, source-license-filtered acquisition of selected MUSAN audio.

Noise rows use the Hugging Face dataset-server row API so individual assets can
be fetched without downloading the 11 GB OpenSLR archive. Music and speech use
only caller-selected Parquet shards because the viewer currently rejects those
configs at its 300 MB scan limit. Every selected item must match a reviewed
source mapping at the pinned repository revision.
"""

import argparse
import csv
import hashlib
import io
import json
import os
import re
import shutil
import sys
import tempfile
import time
from pathlib import Path

import numpy as np
import requests
import soundfile as sf


REPOSITORY = "corypaik/musan"
REVISION = "76f9882cfa4475efe11508ac9aa32722f84ca5b7"
API_ROWS = "https://datasets-server.huggingface.co/rows"
HF_ROOT = "https://huggingface.co/datasets/%s" % REPOSITORY
ATTRIBUTION_LICENSES = {
    "Attribution 3.0": ("CC BY 3.0", "https://creativecommons.org/licenses/by/3.0/"),
    "Attribution 3.0 International": ("CC BY 3.0 International", "https://creativecommons.org/licenses/by/3.0/"),
    "Attribution 3.0 United States": ("CC BY 3.0 US", "https://creativecommons.org/licenses/by/3.0/us/"),
    "CC BY 3.0": ("CC BY 3.0", "https://creativecommons.org/licenses/by/3.0/"),
    "CC BY 4.0": ("CC BY 4.0", "https://creativecommons.org/licenses/by/4.0/"),
}


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def safe_token(value):
    return re.sub(r"[^A-Za-z0-9_.-]+", "_", value).strip("._") or "asset"


def url_for_license(relative):
    return "%s/resolve/%s/licenses/%s" % (HF_ROOT, REVISION, relative)


def download_license_maps(destination, revision=REVISION):
    os.environ.setdefault("HF_HUB_DISABLE_XET", "1")
    from huggingface_hub import hf_hub_download

    base = Path(destination)
    files = [
        "README.md",
        "licenses/noise/free-sound/LICENSE",
        "licenses/noise/sound-bible/LICENSE",
        "licenses/music/fma/LICENSE",
        "licenses/music/rfm/LICENSE",
        "licenses/speech/librivox/LICENSE",
        "licenses/speech/us-gov/LICENSE",
    ]
    result = {}
    for name in files:
        local = Path(hf_hub_download(
            repo_id=REPOSITORY, repo_type="dataset", filename=name,
            revision=revision, local_dir=str(base),
        ))
        result[name] = local.read_text(encoding="utf-8", errors="replace")
    return result


def parse_sound_bible(text):
    mapping = {}
    for block in re.split(r"={20,}", text):
        ids = re.findall(r"noise-sound-bible-\d+", block)
        if not ids:
            continue
        license_match = re.search(r"(?im)^License:\s*(Public Domain|Attribution 3\.0)\s*$", block)
        url_match = re.search(r"(?im)^(https?://\S+)\s*$", block)
        if not license_match or not url_match:
            continue
        title_match = re.search(r"(?im)^Title:\s*(.+?)\s*$", block)
        author_match = re.search(r"(?im)^Recorded by\s+(.+?)\s*$", block)
        term = license_match.group(1)
        if term == "Public Domain":
            license_name, license_url = "Public Domain (SoundBible source map)", url_for_license("noise/sound-bible/LICENSE")
            credit = "No attribution required by the source map"
        else:
            license_name, license_url = ATTRIBUTION_LICENSES["Attribution 3.0"]
            credit = "Recorded by %s" % (author_match.group(1).strip() if author_match else "creator not stated")
        metadata = {
            "license": license_name,
            "license_url": license_url,
            "source_url": url_match.group(1),
            "attribution": "%s; %s" % (title_match.group(1).strip() if title_match else ids[0], credit),
            "license_reviewed": "yes",
        }
        for asset_id in ids:
            mapping[asset_id] = metadata
    return mapping


def parse_fma(text):
    mapping = {}
    for block in re.split(r"={20,}", text):
        ids = re.findall(r"music-fma-\d+", block)
        if not ids:
            continue
        term_match = re.search(r"(?i)(?:is licensed under a |License:\s*)(Public Domain Mark 1\.0|Attribution(?:-ShareAlike|-NoDerivatives)?(?: 3\.0(?: International| United States)?)?|CC BY(?:-SA)? 4\.0)", block)
        if not term_match:
            continue
        term = term_match.group(1)
        if "ShareAlike" in term or "NoDerivatives" in term or "BY-SA" in term:
            continue
        if term == "Public Domain Mark 1.0":
            license_name = "Public Domain Mark 1.0 (source marks recording public domain)"
            license_url = "https://creativecommons.org/publicdomain/mark/1.0/"
            attribution = "FMA source map marks this recording Public Domain"
        elif term == "CC BY 4.0":
            license_name, license_url = ATTRIBUTION_LICENSES[term]
            attribution = "FMA track credit: " + block.strip().replace("\n", "; ")
        elif term.startswith("Attribution"):
            exact = term.removeprefix("Attribution ")
            if exact not in ATTRIBUTION_LICENSES:
                continue
            license_name, license_url = ATTRIBUTION_LICENSES[exact]
            attribution = "FMA track credit: " + block.strip().replace("\n", "; ")
        else:
            continue
        url_match = re.search(r"(?im)^(https?://\S+)\s*$", block)
        if not url_match:
            continue
        for asset_id in ids:
            mapping[asset_id] = {
                "license": license_name,
                "license_url": license_url,
                "source_url": url_match.group(1),
                "attribution": attribution,
                "license_reviewed": "yes",
            }
    return mapping


def license_for(config, source, asset_path, maps):
    license_url = url_for_license("%s/%s/LICENSE" % (config, source))
    if config == "noise" and source == "free-sound":
        if "Public Domain" not in maps["licenses/noise/free-sound/LICENSE"]:
            return None
        return {
            "license": "Public Domain (FreeSound source map)",
            "license_url": url_for_license("noise/free-sound/LICENSE"),
            "source_url": "https://freesound.org/",
            "attribution": "No attribution required; MUSAN source map states all selected FreeSound items were marked Public Domain",
            "license_reviewed": "yes",
        }
    if config == "noise" and source == "sound-bible":
        asset_id = Path(asset_path).stem
        return parse_sound_bible(maps["licenses/noise/sound-bible/LICENSE"]).get(asset_id)
    if config == "speech" and source in ("librivox", "us-gov"):
        map_key = "licenses/speech/%s/LICENSE" % source
        text = maps.get(map_key, "")
        if "Public Domain" not in text:
            return None
        return {
            "license": "Public Domain (%s source map)" % ("LibriVox" if source == "librivox" else "U.S. Government recordings"),
            "license_url": url_for_license("speech/%s/LICENSE" % source),
            "source_url": "https://librivox.org/" if source == "librivox" else "%s/tree/%s/speech" % (HF_ROOT, REVISION),
            "attribution": "MUSAN / %s; no attribution required by the source map" % source,
            "license_reviewed": "yes",
        }
    if config == "music" and source == "rfm":
        text = maps.get("licenses/music/rfm/LICENSE", "")
        if "CC BY 3.0" not in text:
            return None
        asset_id = Path(asset_path).stem
        match = re.search(r"(?m)^%s\s*$\n([^\n]+)" % re.escape(asset_id), text)
        track = match.group(1).replace('"', '').strip() if match else asset_id
        return {
            "license": "CC BY 3.0",
            "license_url": "https://creativecommons.org/licenses/by/3.0/",
            "source_url": "https://incompetech.com/music/royalty-free/index.html?genre=Blues",
            "attribution": track,
            "license_reviewed": "yes",
        }
    if config == "music" and source == "fma":
        asset_id = Path(asset_path).stem
        return parse_fma(maps["licenses/music/fma/LICENSE"]).get(asset_id)
    return None


def _mono_audio(data):
    audio, sample_rate = sf.read(io.BytesIO(data), dtype="float32", always_2d=True)
    if audio.size == 0 or not np.isfinite(audio).all():
        raise ValueError("MUSAN row contains empty or non-finite audio")
    audio = np.mean(audio, axis=1, dtype=np.float32)
    if sample_rate != 16000:
        from math import gcd
        from scipy.signal import resample_poly
        factor = gcd(int(sample_rate), 16000)
        audio = resample_poly(audio, 16000 // factor, sample_rate // factor).astype(np.float32)
        sample_rate = 16000
    return audio, int(sample_rate)


def _metadata_sidecar(audio_path):
    return audio_path.with_suffix(audio_path.suffix + ".source.json")


def _noise_category(metadata):
    """Use explicit SoundBible titles to identify household source recordings."""
    title = metadata.get("attribution", "").split(";", 1)[0].lower()
    household_terms = (
        "dishwasher", "frying", "phone", "door", "inside house", "hammering",
        "coin drop", "pen clicking", "page turn", "hole punch", "stapling",
        "eating", "chips", "sharpen knife", "fax machine", "modem", "kitchen",
        "vacuum", "appliance", "toilet", "water tap", "keys", "light switch",
    )
    return "household" if any(term in title for term in household_terms) else "environmental"


def _emit_segments(data, output_root, config, source, asset_path, row_idx, metadata, max_seconds, segment_seconds, quiet_dbfs):
    audio, sample_rate = _mono_audio(data)
    duration = len(audio) / float(sample_rate)
    kept = min(duration, max(0.0, max_seconds))
    if kept <= 0:
        return []
    limit = int(round(kept * sample_rate))
    segment_size = max(1, int(round(segment_seconds * sample_rate)))
    parent_hash = sha256_bytes(data)
    records = []
    source_group = "musan:%s:%s" % (config, asset_path)
    for segment_id, start in enumerate(range(0, limit, segment_size)):
        end = min(limit, start + segment_size)
        chunk = audio[start:end]
        if not len(chunk):
            continue
        rms = float(np.sqrt(np.mean(np.square(chunk, dtype=np.float64))))
        dbfs = 20.0 * np.log10(max(rms, 1e-12))
        if dbfs <= quiet_dbfs:
            category = "quiet"
        elif config == "noise":
            category = _noise_category(metadata)
        else:
            category = {"speech": "speech", "music": "music"}[config]
        relative_dir = {"noise": "environmental", "speech": "speech", "music": "music"}[config]
        filename = "%s-%s-%s-seg%04d.wav" % (config, safe_token(source), safe_token(Path(asset_path).stem), segment_id)
        output_path = Path(output_root) / relative_dir / filename
        output_path.parent.mkdir(parents=True, exist_ok=True)
        source_ref = "%s; original_path=%s; row=%s" % (REPOSITORY, asset_path, row_idx)
        record = {
            "path": os.path.relpath(output_path, Path(output_root)),
            "label": "negative",
            "category": category,
            "speaker_id": "",
            "source_group_id": source_group,
            "source": source_ref,
            "source_url": metadata["source_url"],
            "origin_url": metadata.get("origin_url", metadata["source_url"]),
            "source_asset_id": asset_path,
            "attribution": metadata["attribution"],
            "license": metadata["license"],
            "license_url": metadata["license_url"],
            "license_reviewed": metadata["license_reviewed"],
            "event_start_seconds": "",
            "parent_audio_sha256": parent_hash,
            "segment_start_seconds": "%.6f" % (start / float(sample_rate)),
            "segment_duration_seconds": "%.6f" % ((end - start) / float(sample_rate)),
        }
        sidecar = _metadata_sidecar(output_path)
        if output_path.exists() and sidecar.exists():
            existing = json.loads(sidecar.read_text(encoding="utf-8"))
            if existing.get("parent_audio_sha256") != parent_hash or existing.get("segment_start_seconds") != record["segment_start_seconds"]:
                raise FileExistsError("Refusing to overwrite unrelated cached file %s" % output_path)
            record.update(existing)
        else:
            temp = output_path.with_suffix(output_path.suffix + ".part")
            sf.write(str(temp), chunk, sample_rate, format="WAV", subtype="PCM_16")
            clip_bytes = temp.read_bytes()
            record["audio_sha256"] = sha256_bytes(clip_bytes)
            record["segment_rms_dbfs"] = "%.3f" % dbfs
            record["row_idx"] = str(row_idx)
            temp.replace(output_path)
            sidecar.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        record["path"] = os.path.relpath(output_path, Path(output_root))
        records.append(record)
    return records


def _api_noise_rows(session, revision):
    offset = 0
    total = None
    while total is None or offset < total:
        params = {
            "dataset": REPOSITORY, "config": "noise", "split": "train",
            "offset": offset, "length": 100,
        }
        for attempt in range(8):
            try:
                response = session.get(API_ROWS, params=params, timeout=(20, 180))
                response.raise_for_status()
                payload = response.json()
                break
            except (requests.RequestException, ValueError):
                if attempt == 7:
                    raise
                time.sleep(min(60, 2 ** attempt))
        total = int(payload["num_rows_total"])
        for entry in payload["rows"]:
            yield entry["row_idx"], entry["row"]
        offset += len(payload["rows"])


def _download_url(session, url):
    for attempt in range(8):
        try:
            with session.get(url, stream=True, timeout=(30, 180)) as response:
                response.raise_for_status()
                chunks = []
                for block in response.iter_content(1024 * 1024):
                    if block:
                        chunks.append(block)
                return b"".join(chunks)
        except requests.RequestException:
            if attempt == 7:
                raise
            time.sleep(min(60, 2 ** attempt))


def _parquet_rows(path):
    try:
        import pyarrow.parquet as pq
    except ImportError as exc:
        raise RuntimeError("Install data-requirements.txt for selected music/speech Parquet shards") from exc
    parquet = pq.ParquetFile(path)
    for batch in parquet.iter_batches(batch_size=4, columns=["audio", "source", "path", "label"], use_threads=False):
        yield from batch.to_pylist()


def _write_csv(records, path, audio_root):
    fields = ["path", "label", "category", "speaker_id", "source_group_id", "source", "source_url", "origin_url", "source_asset_id", "attribution", "license", "license_url", "license_reviewed", "audio_sha256", "event_start_seconds", "parent_audio_sha256", "segment_start_seconds", "segment_duration_seconds", "segment_rms_dbfs", "row_idx"]
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields, extrasaction="ignore")
        writer.writeheader()
        for record in records:
            row = dict(record)
            # Manifest paths are resolved relative to the manifest itself,
            # whereas sidecar paths remain relative to the audio root.
            audio_path = (Path(audio_root) / record["path"]).resolve()
            row["path"] = os.path.relpath(audio_path, path.parent.resolve())
            writer.writerow(row)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", default="data/ambient")
    parser.add_argument("--manifests", default="data/ambient-manifests")
    parser.add_argument("--cache-dir", default="data/raw/hf-musan-cache")
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--noise-hours", type=float, default=6.0)
    parser.add_argument("--music-hours", type=float, default=4.0)
    parser.add_argument("--speech-hours", type=float, default=5.0)
    parser.add_argument("--music-shards", default="9", help="Comma-separated zero-based shards; only these shards are downloaded")
    parser.add_argument("--speech-shards", default="0,1", help="Comma-separated zero-based shards; only these shards are downloaded")
    parser.add_argument("--segment-seconds", type=float, default=30.0)
    parser.add_argument("--quiet-dbfs", type=float, default=-35.0)
    parser.add_argument("--max-shard-bytes", type=int, default=600_000_000, help="Refuse any requested Parquet shard larger than this limit")
    args = parser.parse_args()
    if args.revision != REVISION:
        raise ValueError("This reviewed source map is pinned to %s; review source licenses before changing revision" % REVISION)
    if min(args.noise_hours, args.music_hours, args.speech_hours) < 0 or args.segment_seconds <= 0:
        parser.error("Hours must be nonnegative and segment seconds must be positive")

    os.environ.setdefault("HF_HUB_DISABLE_XET", "1")
    from huggingface_hub import hf_hub_download

    output = Path(args.output).resolve()
    manifests = Path(args.manifests).resolve()
    output.mkdir(parents=True, exist_ok=True)
    license_root = manifests / "licenses" / "corypaik-musan" / args.revision
    maps = download_license_maps(license_root, args.revision)
    # Add a copy of every source map to the evidence bundle.
    for filename in maps:
        target = license_root / filename
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(maps[filename], encoding="utf-8")

    session = requests.Session()
    session.headers.update({"User-Agent": "amora-wakeword-dataset-preparer/1.0"})
    collected = {"noise": [], "music": [], "speech": []}
    seconds = {key: 0.0 for key in collected}

    # Load existing sidecars first so rerunning after interruption resumes and
    # does not count or fetch the same recording segment twice.
    for sidecar in output.rglob("*.wav.source.json"):
        record = json.loads(sidecar.read_text(encoding="utf-8"))
        audio_path = Path(str(sidecar)[: -len(".source.json")])
        if not audio_path.is_file():
            continue
        record["path"] = os.path.relpath(audio_path, output)
        if sha256_bytes(audio_path.read_bytes()) != record.get("audio_sha256"):
            raise ValueError("Cached audio hash mismatch: %s" % audio_path)
        config = record.get("musan_config")
        if config in collected:
            asset_path = record.get("source_asset_id", "")
            source_name = Path(asset_path).parts[1] if len(Path(asset_path).parts) > 1 else ""
            record["speaker_id"] = ""
            record["source_group_id"] = "musan:%s:%s" % (config, asset_path)
            license_info = license_for(config, source_name, asset_path, maps)
            if license_info:
                record["origin_url"] = license_info["source_url"]
                if not (config == "noise" and source_name == "sound-bible"):
                    record["source_url"] = "%s/viewer/%s/train?row=%s" % (
                        HF_ROOT, config, record.get("row_idx", "0")
                    )
                record.update({key: license_info[key] for key in ("attribution", "license", "license_url", "license_reviewed")})
            if float(record.get("segment_rms_dbfs", 0.0)) <= args.quiet_dbfs:
                record["category"] = "quiet"
            elif config == "noise":
                record["category"] = _noise_category(license_info or record)
            else:
                record["category"] = config
            sidecar.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
            collected[config].append(record)
            seconds[config] += float(record.get("segment_duration_seconds", 0.0))

    noise_target = args.noise_hours * 3600.0
    if seconds["noise"] < noise_target:
        for row_idx, row in _api_noise_rows(session, args.revision):
            if seconds["noise"] >= noise_target:
                break
            source = row.get("source", "")
            source_path = row.get("path", "")
            license_info = license_for("noise", source, source_path, maps)
            if not license_info:
                continue
            existing = [r for r in collected["noise"] if r.get("source_asset_id") == source_path]
            if existing:
                continue
            audio_entries = row.get("audio") or []
            if not audio_entries or not audio_entries[0].get("src"):
                continue
            payload = _download_url(session, audio_entries[0]["src"])
            source_url = license_info["source_url"]
            license_info["origin_url"] = source_url
            if source == "free-sound":
                # The page viewer row is a stable item-level record; the
                # source license map itself supplies only the Freesound root.
                source_url = "%s/viewer/noise/train?row=%d" % (HF_ROOT, row_idx)
                license_info["source_url"] = source_url
            record_rows = _emit_segments(
                payload, output, "noise", source, source_path, row_idx,
                license_info, noise_target - seconds["noise"], args.segment_seconds, args.quiet_dbfs,
            )
            for record in record_rows:
                record["musan_config"] = "noise"
                record["source" ] = "%s/noise/%s (%s)" % (REPOSITORY, source_path, source)
                _metadata_sidecar(output / record["path"]).write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
            collected["noise"].extend(record_rows)
            seconds["noise"] += sum(float(r["segment_duration_seconds"]) for r in record_rows)
            if len(record_rows) % 100 == 0:
                _write_csv(collected["noise"], manifests / "noise.csv", output)
                print("noise: %.2f / %.2f h" % (seconds["noise"] / 3600.0, noise_target / 3600.0), flush=True)
        _write_csv(collected["noise"], manifests / "noise.csv", output)

    shard_specs = {
        "music": [int(x) for x in args.music_shards.split(",") if x.strip()],
        "speech": [int(x) for x in args.speech_shards.split(",") if x.strip()],
    }
    targets = {
        "noise": args.noise_hours * 3600.0,
        "music": args.music_hours * 3600.0,
        "speech": args.speech_hours * 3600.0,
    }
    shard_counts = {"music": 10, "speech": 14}
    for config in ("music", "speech"):
        if seconds[config] >= targets[config]:
            continue
        for shard_index in shard_specs[config]:
            if not 0 <= shard_index < shard_counts[config]:
                parser.error("%s shard index out of range: %d" % (config, shard_index))
            filename = "%s/train-%05d-of-%05d.parquet" % (config, shard_index, shard_counts[config])
            local = Path(hf_hub_download(
                repo_id=REPOSITORY, repo_type="dataset", filename=filename,
                revision=args.revision, cache_dir=str(Path(args.cache_dir).resolve()),
            ))
            if local.stat().st_size > args.max_shard_bytes:
                raise ValueError("Refusing oversized shard %s (%d bytes > limit %d)" % (filename, local.stat().st_size, args.max_shard_bytes))
            print("Inspecting selected shard %s (%d bytes)" % (filename, local.stat().st_size), flush=True)
            for row_idx, row in enumerate(_parquet_rows(local)):
                if seconds[config] >= targets[config]:
                    break
                source = row.get("source", "")
                source_path = row.get("path", "")
                license_info = license_for(config, source, source_path, maps)
                if not license_info:
                    continue
                if any(r.get("source_asset_id") == source_path for r in collected[config]):
                    continue
                audio_info = row.get("audio") or {}
                payload = audio_info.get("bytes")
                if not payload:
                    continue
                license_info["origin_url"] = license_info["source_url"]
                license_info["source_url"] = "%s/viewer/%s/train?row=%d" % (HF_ROOT, config, row_idx)
                duration = float(sf.info(io.BytesIO(payload)).duration)
                record_rows = _emit_segments(
                    payload, output, config, source, source_path, row_idx,
                    license_info, targets[config] - seconds[config], args.segment_seconds, args.quiet_dbfs,
                )
                for record in record_rows:
                    record["musan_config"] = config
                    record["source"] = "%s/%s/%s (%s)" % (REPOSITORY, config, source_path, source)
                    _metadata_sidecar(output / record["path"]).write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
                collected[config].extend(record_rows)
                seconds[config] += sum(float(r["segment_duration_seconds"]) for r in record_rows)
                if row_idx % 10 == 0:
                    _write_csv(collected[config], manifests / (config + ".csv"), output)
                    print("%s shard %d row %d: %.2f / %.2f h" % (config, shard_index, row_idx, seconds[config] / 3600.0, targets[config] / 3600.0), flush=True)
            _write_csv(collected[config], manifests / (config + ".csv"), output)

    summary = {
        "repository": REPOSITORY,
        "revision": args.revision,
        "source_license_maps": maps,
        "selected_shards": shard_specs,
        "requested_hours": {key: getattr(args, key + "_hours") for key in ("noise", "music", "speech")},
        "actual_hours": {key: seconds[key] / 3600.0 for key in seconds},
        "files": {key: len([p for p in (output / {"noise":"environmental", "music":"music", "speech":"speech"}[key]).rglob("*.wav")]) for key in seconds},
        "quiet_threshold_dbfs": args.quiet_dbfs,
        "segmentation_seconds": args.segment_seconds,
    }
    manifests.mkdir(parents=True, exist_ok=True)
    (manifests / "musan-provenance.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    for config in collected:
        _write_csv(collected[config], manifests / (config + ".csv"), output)
        if seconds[config] + 1e-3 < targets[config]:
            print("WARNING: %s produced %.3f h, below requested %.3f h; add reviewed shards/source assets." % (config, seconds[config] / 3600.0, targets[config] / 3600.0))
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
