#!/usr/bin/env python3
"""Summarize intervals observed on one Watch, without comparing clocks across devices."""
import argparse
import json
import math
import re
import statistics
from collections import defaultdict
from itertools import chain
from pathlib import Path
from uuid import UUID


EVENTS = {
    "audioSessionActiveMs": ("start_pressed", "audio_session_active"),
    "audioSessionActivationMs": ("audio_session_activating", "audio_session_active"),
    "transportReadyMs": ("start_pressed", "transport_ready"),
    "firstAudioMs": ("start_pressed", "first_pcm"),
    "firstTransportAckMs": ("start_pressed", "first_transport_ack"),
    "readyToSpeakMs": ("start_pressed", "ready_for_speech"),
    "stopToCompleteMs": ("stop_accepted", "completed"),
}
MAC_TIMING = re.compile(
    r"(?:AuMic|Dictation) timing phase=(\w+) sessionID=([0-9a-fA-F-]+) uptimeNs=(\d+) operationMs=(\d+)"
)


def elapsed(begin, end):
    for key in ("monotonicSeconds", "time"):
        start, finish = begin.get(key), end.get(key)
        if all(type(value) in (int, float) and math.isfinite(value) for value in (start, finish)):
            return (finish - start) * 1000 if finish >= start else None
    return None


def summarize(values):
    ordered = sorted(values)
    return {
        "samples": len(ordered),
        "medianMs": round(statistics.median(ordered), 1),
        "p95Ms": round(ordered[math.ceil(len(ordered) * 0.95) - 1], 1),
    }


def events_by_run(lines):
    by_run = defaultdict(list)
    for line in lines:
        if line.strip():
            event = json.loads(line)
            if event.get("runID"):
                by_run[event["runID"]].append(event)
    return by_run


def first_events(entries):
    first = {}
    for event in sorted(entries, key=lambda item: item["sequence"]):
        first.setdefault(event["event"], event)
    return first


def peak_queue_ms(details):
    try:
        seconds = float(details.get("peakQueueSeconds"))
    except (TypeError, ValueError):
        return None
    return seconds * 1000 if math.isfinite(seconds) and seconds >= 0 else None


def report(runs):
    counts = defaultdict(lambda: {"completed": 0, "failed": 0, "cancelled": 0, "incomplete": 0})
    timings = defaultdict(lambda: defaultdict(list))
    for entries in runs.values():
        first = first_events(entries)
        transport = first.get("start_pressed", {}).get("details", {}).get("transport")
        if transport not in ("wifi", "ble"):
            continue
        terminal = next(
            (outcome for event, outcome in (("failed", "failed"), ("cancel_pressed", "cancelled"), ("completed", "completed"))
             if event in first),
            "incomplete",
        )
        counts[transport][terminal] += 1
        if terminal != "completed":
            continue
        for name, (begin, end) in EVENTS.items():
            if begin in first and end in first and first[begin]["sequence"] < first[end]["sequence"]:
                duration = elapsed(first[begin], first[end])
                if duration is not None:
                    timings[transport][name].append(duration)
        if (peak := peak_queue_ms(first["completed"].get("details", {}))) is not None:
            timings[transport]["peakQueueMs"].append(peak)
    return {
        transport: {"runs": outcomes, **{name: summarize(values) for name, values in timings[transport].items()}}
        for transport, outcomes in sorted(counts.items())
    }


def read_json(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return None


def fields(value, keys):
    if value is None:
        return None
    return {key: value[key] for key in keys if key in value}


def ble_queue_samples(entries, start):
    samples = []
    for entry in sorted(entries, key=lambda item: item["sequence"]):
        if entry["event"] != "ble_progress_sample" or (duration := elapsed(start, entry)) is None:
            continue
        details = entry.get("details", {})
        try:
            captured, submitted, acknowledged = (
                int(details[key]) for key in ("capturedFrames", "submittedFrames", "acknowledgedFrames")
            )
        except (KeyError, TypeError, ValueError):
            continue
        if 0 <= acknowledged <= submitted <= captured:
            samples.append({
                "elapsedMs": round(duration, 1),
                "capturedFrames": captured,
                "submittedFrames": submitted,
                "acknowledgedFrames": acknowledged,
                "queuedAudioMs": round((captured - acknowledged) / 16, 1),
            })
    return samples


def mac_timings_by_session(lines):
    sessions = defaultdict(dict)
    for line in lines:
        if not line.strip():
            continue
        event = json.loads(line)
        if match := MAC_TIMING.fullmatch(event.get("eventMessage") or ""):
            phase, session, uptime, duration = match.groups()
            sessions[session.upper()].setdefault(phase, (int(uptime), int(duration)))
    return sessions


def mac_timing_summary(phases):
    timings = {}
    for name, phase in {
        "beginReplyMs": "ble_begin_response",
        "outputReadyMs": "output_ready",
        "shortcutToReaderMs": "reader_confirmed",
        "shortcutToUnconfirmedMs": "reader_unconfirmed",
    }.items():
        if phase in phases:
            timings[name] = phases[phase][1]
    if "ble_first_audio_accepted" in phases and "ble_first_progress_queued" in phases:
        elapsed = phases["ble_first_progress_queued"][0] - phases["ble_first_audio_accepted"][0]
        if elapsed >= 0:
            timings["firstAudioToProgressQueuedMs"] = round(elapsed / 1_000_000, 1)
    return timings


def bluetooth_failures(runs):
    failures = []
    for run_id, entries in runs.items():
        events = first_events(entries)
        start, failure = events.get("start_pressed"), events.get("failed")
        if not start or not failure or start.get("details", {}).get("transport") != "ble":
            continue
        details = failure.get("details", {})
        row = {
            "watchRunID": run_id,
            "reason": details.get("error"),
            "stage": details.get("connectionStage"),
            "promptedForSpeech": "ready_for_speech" in events,
            "canSendWithoutResponse": details.get("canSendWithoutResponse"),
        }
        for key in ("preparationAttempts", "writeReadyCallbacks", "pendingWriteBlockedMs"):
            value = details.get(key)
            if isinstance(value, str) and value.isdecimal():
                row[key] = int(value)
        counts = [details.get(key) for key in ("capturedFrames", "submittedFrames", "acknowledgedFrames")]
        if all(isinstance(value, str) and value.isdecimal() for value in counts):
            captured, submitted, acknowledged = map(int, counts)
            if 0 <= acknowledged <= submitted <= captured:
                row["notSubmittedFrames"] = captured - submitted
                row["submittedWithoutReceiptFrames"] = submitted - acknowledged
        failures.append(row)
    return failures


def combined_report(runs, receiver=None, mac_timings=None):
    playback = (read_json(receiver / "playback-status.json") or []) if receiver else []
    playback_by_id = {row["sessionID"]: row for row in playback}
    matched = []
    unmatched = 0
    for entries in runs.values():
        first = first_events(entries)
        complete = first.get("completed")
        if complete is None:
            continue
        start = first.get("start_pressed", {})
        details = complete.get("details", {})
        try:
            sid = str(UUID(details.get("receiverSessionID", ""))).upper()
        except (TypeError, ValueError, AttributeError):
            unmatched += 1
            continue
        recordings = receiver / "recordings" if receiver else None
        received = read_json(recordings / f"{sid}.json") if recordings else None
        bluetooth = read_json(recordings / f"{sid}.ble.json") if recordings else None
        timings = {}
        for name, (begin, end) in EVENTS.items():
            if begin in first and end in first and (value := elapsed(first[begin], first[end])) is not None:
                timings[name] = round(value, 1)
        if (peak := peak_queue_ms(details)) is not None:
            timings["peakQueueMs"] = round(peak, 1)
        row = {
            "sessionID": sid,
            "transport": start.get("details", {}).get("transport"),
            "watch": timings,
            "receiver": fields(received, ("state", "frames", "chunks", "firstChunkWaitMS", "maxGapMS", "queueHighWaterFrames")),
            "playback": fields(playback_by_id.get(sid), ("state", "playedFrames", "queueHighWaterFrames", "underrunEpisodes")),
            "bluetooth": fields(bluetooth, ("codec", "lowLatencyRequested", "expectedFrames", "firstPacketMS", "maxPacketGapMS", "watchPeakQueueFrames", "macStopMarkerToSavedMS", "macStopMarkerToArchiveObservedMS")),
        }
        batch = start.get("details", {}).get("batchMS")
        if isinstance(batch, str) and batch.isdecimal():
            row["wifiBatchMs"] = int(batch)
        if start.get("details", {}).get("earlyCapture") == "true":
            row["earlyCapture"] = True
        if setup := start.get("details", {}).get("audioSetup"):
            row["bleAudioSetup"] = setup
        ble_details = first.get("ble_complete", {}).get("details", {})
        if route := ble_details.get("connectionRoute"):
            row["bleConnectionRoute"] = route
        # The flag is sampled when connect() runs, after awaiting a standby
        # task. Align the subscription with the button event separately.
        prepared = ble_details.get("usedPreparedLink")
        if prepared in ("true", "false"):
            row["bleUsedPreparedLink"] = prepared == "true"
        stages = {
            key: int(ms) for key, ms in ble_details.items()
            if isinstance(ms, str) and ms.isdecimal() and key.endswith("Ms")
        }
        if "subscribedMs" in stages:
            row["bleLinkPreparationMs"] = stages["subscribedMs"]
            # Both quantities use the Watch clock. The transport_ready event
            # follows the sender's acknowledgement by the actor handoff.
            acknowledged_ms = stages.get("beginAcknowledgedMs")
            transport_ms = timings.get("transportReadyMs")
            subscribed_ms = stages["subscribedMs"]
            if transport_ms is not None and acknowledged_ms is not None and acknowledged_ms >= subscribed_ms:
                row["bleEstimatedSubscriptionRelativeToStartMs"] = round(
                    transport_ms - (acknowledged_ms - subscribed_ms), 1
                )
        for name, begin, end in (
            ("bleBeginRoundTripMs", "beginSentMs", "beginAcknowledgedMs"),
            ("bleFirstAudioRoundTripMs", "firstAudioSentMs", "firstAudioConfirmedMs"),
        ):
            if begin in stages and end in stages and stages[end] >= stages[begin]:
                row[name] = stages[end] - stages[begin]
        if samples := ble_queue_samples(entries, start):
            row["bleQueueSamples"] = samples
        if mac_timings and (timing := mac_timing_summary(mac_timings.get(sid, {}))):
            row["macTiming"] = timing
        matched.append(row)
    return {"summary": report(runs), "sessions": matched, "watchCompletionsWithoutSessionID": unmatched,
            "bluetoothFailures": bluetooth_failures(runs)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=argparse.FileType(), nargs="+")
    parser.add_argument("--receiver-dir", type=Path, help="join opt-in Mac diagnostics by receiver session ID")
    parser.add_argument("--mac-timing-log", type=argparse.FileType(), help="join AuMic unified log events from log show --style ndjson")
    parser.add_argument("--wifi-batch-ms", type=int, help="limit Wi-Fi results to a recorded chunk size; BLE is unaffected")
    args = parser.parse_args()
    runs = events_by_run(chain.from_iterable(args.logs))
    if args.wifi_batch_ms is not None:
        runs = {
            run_id: entries for run_id, entries in runs.items()
            if (start := first_events(entries).get("start_pressed", {}).get("details", {})).get("transport") != "wifi"
            or start.get("batchMS") == str(args.wifi_batch_ms)
        }
    mac_timings = mac_timings_by_session(args.mac_timing_log) if args.mac_timing_log else None
    result = combined_report(runs, args.receiver_dir, mac_timings) if args.receiver_dir or args.mac_timing_log else report(runs)
    print(json.dumps(result, indent=2))
