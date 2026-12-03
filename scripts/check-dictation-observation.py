#!/usr/bin/env python3
"""Match AuMic's shortcut posts to Core Audio input changes on the same Mac."""
import argparse
import json
import re
from pathlib import Path


POST = re.compile(r"Dictation shortcut phase=(start|stop) uptimeNs=(\d+)")
TARGET = {"start": "reading", "stop": "idle"}
PREVIOUS = {"start": "idle", "stop": "reading"}


def correlate(shortcuts, observations):
    posts = sorted((int(time), phase) for phase, time in POST.findall(shortcuts))
    samples = sorted((int(sample["uptimeNs"]), sample["activity"]) for sample in observations)
    results = []
    cursor = 0
    before = "unknown"
    for index, (time, phase) in enumerate(posts):
        end = time + 2_000_000_000
        if index + 1 < len(posts):
            end = min(end, posts[index + 1][0])
        while cursor < len(samples) and samples[cursor][0] <= time:
            before = samples[cursor][1]
            cursor += 1
        result = {"phase": phase, "uptimeNs": time, "before": before}
        if before != PREVIOUS[phase]:
            result["result"] = "baseline_unknown" if before == "unknown" else "unexpected_baseline"
        else:
            result["result"] = "no_confirmation"
            for observed_at, activity in samples[cursor:]:
                if observed_at >= end:
                    break
                if activity == TARGET[phase]:
                    latency = (observed_at - time) / 1_000_000
                    result["latencyMs"] = round(latency, 1)
                    result["result"] = "under_300ms" if latency < 300 else "slow"
                    break
        results.append(result)
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("shortcut_log", type=Path)
    parser.add_argument("input_observations", type=Path)
    args = parser.parse_args()
    observations = [json.loads(line) for line in args.input_observations.read_text().splitlines() if line.strip()]
    results = correlate(args.shortcut_log.read_text(), observations)
    if not results:
        parser.error("No AuMic shortcut timestamps in the supplied window")
    print(json.dumps(results, indent=2))
