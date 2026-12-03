#!/usr/bin/env python3
"""核对一段 AuMic 蓝牙实验的 WAV 与同名 JSON；省略路径时核对最近一次。"""
import argparse
import json
import struct
import sys
import wave
from pathlib import Path

LOCAL = Path(__file__).resolve().parents[1] / ".local"
INSTALLED_RECORDINGS = Path.home() / "Library/Application Support/AuMic/recordings"
MAX_WAV_FRAMES = ((1 << 32) - 1 - 36) // 2


def count(metrics, key):
    value = metrics.get(key)
    if type(value) is not int or value < 0:
        raise ValueError(f"缺少有效的 {key}")
    return value


def check(path):
    metrics = json.loads(path.read_text())
    if not isinstance(metrics, dict):
        raise ValueError("接收记录格式无效")
    if metrics.get("complete") is not True or metrics.get("error"):
        raise ValueError(f"接收未完成：{metrics.get('error') or '未收到完整收尾记录'}")
    frames = count(metrics, "frames")
    at_stop = count(metrics, "framesAtStop")
    if not 0 < frames <= MAX_WAV_FRAMES or count(metrics, "expectedFrames") != frames or at_stop > frames:
        raise ValueError("声明帧数、接收帧数或停录标记不一致")
    if any(metrics.get(key) is not None for key in ("gapExpectedFrame", "gapReceivedFrame")):
        raise ValueError("记录中有帧偏移缺口")
    basename = path.name.removesuffix(".ble.json") if path.name.endswith(".ble.json") else path.stem
    wav_path = path.with_name(basename + ".wav")
    with wave.open(str(wav_path), "rb") as wav:
        if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) != (1, 2, 16000):
            raise ValueError("WAV 格式与实验的 16 kHz 单声道 PCM16 不符")
        if wav.getnframes() != frames:
            raise ValueError("WAV 长度与接收帧数不符")
        remaining = frames
        while remaining:
            block = min(remaining, 16_000)
            if len(wav.readframes(block)) != block * 2:
                raise ValueError("WAV 数据提前结束")
            remaining -= block
    if "macStopMarkerToArchiveObservedMS" in metrics:
        archive_timing = f"到接收端确认归档完成 {count(metrics, 'macStopMarkerToArchiveObservedMS')} ms"
    else:
        archive_timing = f"到保存 {count(metrics, 'macStopMarkerToSavedMS')} ms"
    gap_ms = count(metrics, "maxPacketGapMS")
    return (f"{path.stem} · 文件完整 · {frames} 帧 / {frames / 16000:.2f} 秒\n"
            f"Mac 收到停录标记时已收 {at_stop} 帧，此后收齐 {frames - at_stop} 帧。\n"
            f"Mac 从停录标记{archive_timing}，最大收包间隔 {gap_ms} ms。")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("recording", nargs="?", type=Path, help="接收记录 JSON 或同名 WAV")
    args = parser.parse_args()
    try:
        path = args.recording
        if path is None:
            candidates = list((LOCAL / "recordings").glob("*.ble.json"))
            candidates += list(INSTALLED_RECORDINGS.glob("*.ble.json"))
            candidates += list((LOCAL / "ble-recordings").glob("BLE-*.json"))
            path = max(candidates, key=lambda p: p.stat().st_mtime_ns, default=None)
            if path is None:
                raise ValueError("尚无已落盘的蓝牙接收记录")
        if path.suffix.lower() not in (".json", ".wav"):
            raise ValueError("请指定 .json 或 .wav 文件")
        if path.suffix.lower() == ".wav":
            sidecar = path.with_suffix(".ble.json")
            path = sidecar if sidecar.is_file() else path.with_suffix(".json")
        print(check(path))
    except (ValueError, OSError, wave.Error, EOFError, struct.error) as error:
        print(f"未通过核对：{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
