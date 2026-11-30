from amora_wakeword.metrics import summarize_threshold, trigger_times


def test_stream_trigger_cooldown_collapses_repeated_scores():
    scores = [0.0, 0.9, 0.95, 0.2, 0.9, 0.9, 0.0, 0.9, 0.9]
    times = [0.0, 0.1, 0.2, 0.3, 0.8, 0.9, 1.2, 2.0, 2.1]
    events = trigger_times(scores, times, 0.7, 1.0)
    assert [event[0] for event in events] == [0.2, 2.1]


def test_summary_reports_misses_and_exposure_normalized_false_events():
    report = summarize_threshold([[0.2, 0.9], [0.1]], 3, 6.0, 0.5, [0.4, None])
    assert report["missed_detections"] == 1
    assert report["false_reject_rate"] == 0.5
    assert report["false_activations_per_hour"] == 0.5
    assert report["detection_latency_seconds_mean"] == 0.4
