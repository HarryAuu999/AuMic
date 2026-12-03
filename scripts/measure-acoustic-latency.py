#!/usr/bin/env python3
"""Compare emitted clicks and returned Watch audio using the Mac's input timestamps."""

import argparse
import array
from bisect import bisect_right
import json
import math
from pathlib import Path
import statistics
import subprocess
import tempfile
import wave


SAMPLE_RATE = 48_000
WINDOW_FRAMES = SAMPLE_RATE // 200
FREQUENCY = 1000
SPACING_FRAMES = SAMPLE_RATE * 9 // 4


def stereo_wave(path, samples):
    with wave.open(str(path), "wb") as file:
        file.setparams((2, 2, SAMPLE_RATE, 0, "NONE", "PCM"))
        file.writeframes(samples.tobytes())


def write_signal(path, count):
    samples = array.array("h", [0]) * (2 * SAMPLE_RATE)
    pulse_frames = SAMPLE_RATE // 25
    ramps = SAMPLE_RATE // 200
    period = SAMPLE_RATE / FREQUENCY
    pattern = array.array("h")
    for frame in range(pulse_frames):
        gain = min(1, frame / ramps, (pulse_frames - frame - 1) / ramps)
        sample = round(5000 * gain * math.sin(2 * math.pi * frame / period))
        pattern.extend((sample, sample))
    samples.extend((pattern + array.array("h", [0]) * (2 * (SPACING_FRAMES - pulse_frames))) * count)
    stereo_wave(path, samples)


def read_onsets(prefix):
    with wave.open(str(prefix.with_suffix(".wav")), "rb") as file:
        channels = file.getnchannels()
        if channels not in (1, 2) or (file.getsampwidth(), file.getframerate()) != (2, SAMPLE_RATE):
            raise ValueError(f"{prefix.name}: expected mono or stereo PCM16 at {SAMPLE_RATE} Hz")
        pcm = array.array("h", file.readframes(file.getnframes()))

    anchors = [tuple(map(int, line.split())) for line in prefix.with_suffix(".timestamps").read_text().splitlines()]
    if len(anchors) < 2 or anchors[0][0] != 0 or anchors[-1][0] >= len(pcm) // channels:
        raise ValueError(f"{prefix.name}: invalid timestamp range")
    for (frame, timestamp), (next_frame, next_timestamp) in zip(anchors, anchors[1:]):
        nominal = (next_frame - frame) * 1_000_000_000 / SAMPLE_RATE
        if next_frame <= frame or next_timestamp <= timestamp or abs(next_timestamp - timestamp - nominal) > 20_000_000:
            raise ValueError(f"{prefix.name}: discontinuity in the Core Audio timestamps")

    # The microphone and BlackHole may have very different gains. Use the
    # amplitude at the known frequency and a per-track threshold.
    sin = [math.sin(2 * math.pi * FREQUENCY * i / SAMPLE_RATE) for i in range(WINDOW_FRAMES)]
    cos = [math.cos(2 * math.pi * FREQUENCY * i / SAMPLE_RATE) for i in range(WINDOW_FRAMES)]
    amplitudes = []
    step = channels * WINDOW_FRAMES
    for offset in range(0, len(pcm) - step + 1, step):
        window = pcm[offset:offset + step:channels]
        amplitudes.append(math.hypot(sum(x * y for x, y in zip(window, sin)),
                                     sum(x * y for x, y in zip(window, cos))) / WINDOW_FRAMES)

    threshold = max(45.0, max(amplitudes, default=0) * .23)
    frames = [anchor[0] for anchor in anchors]
    onsets = []
    begin = None
    for index, amplitude in enumerate(amplitudes + [0]):
        if amplitude >= threshold:
            if begin is None:
                begin = index
            continue
        if begin is None:
            continue
        if index - begin >= 3:
            frame = begin * WINDOW_FRAMES
            anchor_frame, anchor_time = anchors[bisect_right(frames, frame) - 1]
            onsets.append(anchor_time + round((frame - anchor_frame) * 1_000_000_000 / SAMPLE_RATE))
        begin = None
    return onsets


def analyze(folder, count, maximum_ms):
    emitted = read_onsets(folder / "reference")
    returned = read_onsets(folder / "returned")
    if len(emitted) != count or len(returned) != count:
        raise ValueError(f"expected {count} pulses, found {len(emitted)} emitted and {len(returned)} returned")
    if any(abs((b - a) / 1_000_000 - 2250) > 25 for a, b in zip(emitted, emitted[1:])):
        raise ValueError("reference pulse spacing does not match the test signal")
    latencies = [(b - a) / 1_000_000 for a, b in zip(emitted, returned)]
    if any(delay < 0 or delay > maximum_ms for delay in latencies):
        raise ValueError("pulse pairing is ambiguous or outside the measurement window")
    return {
        "samples": count,
        "medianMs": round(statistics.median(latencies), 1),
        "p95Ms": round(sorted(latencies)[math.ceil(count * .95) - 1], 1),
        "latenciesMs": [round(value, 1) for value in latencies],
        "endpoint": "Mac acoustic reference to BlackHole input",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=30)
    parser.add_argument("--transport", choices=("ble", "wifi"), required=True)
    parser.add_argument("--max-latency-ms", type=float, default=2000)
    parser.add_argument("--fixture-dir", type=Path, help="analyze existing WAVs and timestamps without opening hardware")
    parser.add_argument("--reference-uid", help="explicit built-in microphone UID for a live test")
    parser.add_argument("--speaker-uid", help="explicit built-in speaker UID for a live test")
    args = parser.parse_args()
    if not 2 <= args.count <= 40 or not 0 < args.max_latency_ms <= 2150:
        parser.error("require 2–40 pulses and a latency window below the pulse spacing")
    try:
        if args.fixture_dir:
            result = analyze(args.fixture_dir, args.count, args.max_latency_ms)
        else:
            if not args.reference_uid or not args.speaker_uid:
                parser.error("a live test needs the built-in mic and speaker UIDs")
            probe = Path(__file__).resolve().parent.parent / ".local/m2/AuMicAudioProbe"
            with tempfile.TemporaryDirectory(prefix="aumic-acoustic-") as work:
                folder = Path(work)
                signal = folder / "signal.wav"
                write_signal(signal, args.count)
                subprocess.run([str(probe), "acoustic", "--reference-uid", args.reference_uid,
                                "--speaker-uid", args.speaker_uid, "--wav", str(signal),
                                "--capture", str(folder)], check=True)
                result = analyze(folder, args.count, args.max_latency_ms)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")
    print(json.dumps({"transport": args.transport, **result}, indent=2))


if __name__ == "__main__":
    main()
