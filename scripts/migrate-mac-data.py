#!/usr/bin/env python3
"""Seed the installed application's data once, keeping the legacy originals."""
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path


def validate_config(path):
    config = json.loads(path.read_text())
    if (not isinstance(config, dict) or not isinstance(config.get("host"), str) or not config["host"]
            or type(config.get("port")) is not int or not 0 < config["port"] < 65536
            or not isinstance(config.get("token"), str) or not config["token"]):
        raise ValueError("接收端配置无效")


def relocate_recording_paths(source, staging, destination):
    for manifest in staging.glob("*.json"):
        try:
            snapshot = json.loads(manifest.read_text())
        except (OSError, ValueError):
            continue
        if not isinstance(snapshot, dict) or snapshot.get("sessionID") != manifest.stem:
            continue
        if not isinstance(snapshot.get("file"), str):
            continue
        audio = Path(snapshot["file"])
        if (audio.parent.resolve() == source.resolve()
                and audio.name in (f"{manifest.stem}.wav", f"{manifest.stem}.partial.wav")
                and (staging / audio.name).is_file()):
            snapshot["file"] = str(destination / audio.name)
            manifest.write_text(json.dumps(snapshot, ensure_ascii=False))


def migrate(source, destination):
    if destination.exists():
        validate_config(destination / "config.json")
        return
    validate_config(source / "config.json")
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".aumic-data-", dir=destination.parent) as scratch:
        staging = Path(scratch) / "AuMic"
        staging.mkdir(mode=0o700)
        for name in ("config.json", "input-recovery.json", "output-device.txt"):
            item = source / name
            if item.is_file():
                shutil.copyfile(item, staging / name)
                (staging / name).chmod(0o600)
        if (source / "recordings").is_dir():
            old_recordings = source / "recordings"
            new_recordings = staging / "recordings"
            new_recordings.mkdir()
            for item in old_recordings.iterdir():
                if not item.is_symlink() and item.is_file() and item.suffix in (".wav", ".json", ".jsonl"):
                    shutil.copy2(item, new_recordings / item.name)
            relocate_recording_paths(old_recordings, new_recordings, destination / "recordings")
        try:
            os.rename(staging, destination)
        except OSError:
            if not destination.is_dir():
                raise
            # A simultaneous install may have published the same data first.
            validate_config(destination / "config.json")


if __name__ == "__main__":
    try:
        migrate(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
    except (OSError, ValueError) as error:
        sys.exit(f"无法准备 AuMic 数据目录：{error}")
