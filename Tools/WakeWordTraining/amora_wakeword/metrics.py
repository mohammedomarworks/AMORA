"""Threshold metrics and one-event-per-cooldown streaming trigger logic."""

import time


def trigger_times(scores, timestamps, threshold, cooldown_seconds, min_consecutive_frames=2):
    events = []
    last_event = float("-inf")
    consecutive = 0
    latched = False
    for score, timestamp in zip(scores, timestamps):
        active = score >= threshold
        consecutive = consecutive + 1 if active else 0
        if not active:
            latched = False
        if active and not latched and consecutive >= min_consecutive_frames:
            if timestamp - last_event >= cooldown_seconds:
                events.append((timestamp, score))
                last_event = timestamp
            latched = True
    return events


def summarize_threshold(positive_scores, negative_events, negative_hours, threshold, latencies, positive_detected=None):
    if positive_detected is None:
        positive_detected = [max(scores or [0.0]) >= threshold for scores in positive_scores]
    misses = sum(1 for detected in positive_detected if not detected)
    positives = len(positive_scores)
    false_reject = misses / float(positives) if positives else None
    false_per_hour = negative_events / negative_hours if negative_hours else None
    selected = [value for value in latencies if value is not None]
    return {
        "threshold": float(threshold),
        "positive_clips": positives,
        "missed_detections": misses,
        "false_reject_rate": false_reject,
        "negative_hours": negative_hours,
        "false_activations": negative_events,
        "false_activations_per_hour": false_per_hour,
        "detection_latency_seconds_mean": sum(selected) / len(selected) if selected else None,
        "detection_latency_seconds_p95": sorted(selected)[min(len(selected) - 1, int(0.95 * len(selected)))] if selected else None,
    }


def timed_call(callable_object, repeats=20):
    samples = []
    cpu_samples = []
    for _ in range(repeats):
        start = time.perf_counter()
        cpu_start = time.process_time()
        callable_object()
        samples.append(time.perf_counter() - start)
        cpu_samples.append(time.process_time() - cpu_start)
    samples.sort()
    cpu_total = sum(cpu_samples)
    wall_total = sum(samples)
    return {
        "repeats": repeats,
        "mean_ms": 1000.0 * sum(samples) / len(samples),
        "p95_ms": 1000.0 * samples[min(len(samples) - 1, int(0.95 * len(samples)))],
        "mean_cpu_ms": 1000.0 * cpu_total / len(cpu_samples),
        "single_core_utilization_percent": 100.0 * cpu_total / wall_total if wall_total else 0.0,
    }
