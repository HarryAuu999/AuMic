#!/usr/bin/env python3
"""Run the Watch 49 read-only BLE comparison, or replay a captured probe."""
from __future__ import annotations

import argparse
from dataclasses import dataclass, field
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess
import tempfile
import time

APP = "com.harry.watchmic.AuMic.watchkitapp"
APPLE_EPOCH = 978307200
ROOT = Path(__file__).resolve().parents[1]
MAC_APP = Path.home() / "Applications/AuMic.app"
PREDICATE = (
    'process == "bluetoothd" AND ('
    'eventMessage CONTAINS "Incoming LE Connection complete" OR '
    'eventMessage CONTAINS "encryptionStatusChangedCb" OR '
    'eventMessage CONTAINS "LE Link disconnected for handle" OR '
    'eventMessage CONTAINS "localRole=Peripheral")'
)


@dataclass
class Link:
    opened: float
    closed: float | None = None
    encryption_status: list[int] = field(default_factory=list)
    encrypted_at_disconnect: bool | None = None
    disconnect_reason: int | None = None


def incoming_links(log, start, end):
    active = {}
    recent_disconnect = {}
    links = []
    for line in log.splitlines():
        if not re.match(r"^\d{4}-\d\d-\d\d ", line):
            continue
        # The date and time are the first two columns, followed by the thread.
        date, clock, thread, _ = line.split(maxsplit=3)
        timestamp = datetime.strptime(f"{date} {clock}", "%Y-%m-%d %H:%M:%S.%f%z").timestamp()
        if not start <= timestamp < end:
            continue
        handle = re.search(r"\bhandle[ :]+(0x[0-9a-fA-F]+)", line)
        if handle:
            handle = handle[1]
            if "Incoming LE Connection complete" in line and "with status 0 " in line:
                link = Link(timestamp)
                active[handle] = link
                links.append(link)
            elif handle in active and "encryptionStatusChangedCb" in line:
                status = re.search(r"\bstatus=(\d+)", line)
                if status:
                    active[handle].encryption_status.append(int(status[1]))
            elif handle in active and "LE Link disconnected for handle" in line:
                recent_disconnect[thread] = (timestamp, active.pop(handle))
        role = re.search(r"reason (\d+).*localRole=Peripheral.*encrypted:([01])", line)
        previous = recent_disconnect.pop(thread, None) if role else None
        if previous and timestamp - previous[0] < 0.1:
            link = previous[1]
            link.closed = timestamp
            link.disconnect_reason = int(role[1])
            link.encrypted_at_disconnect = role[2] == "1"
    return links


def classify(controls, mac_log, start, end, protected):
    events = [r for r in controls if start <= r["time"] + APPLE_EPOCH < end
              and r["event"].startswith("ble_probe_")]
    names = [r["event"] for r in events]
    if names.count("ble_probe_started") != 1 or names[0] != "ble_probe_started":
        return dict(result="invalid", reason="expected exactly one Watch probe")
    links = incoming_links(mac_log, start, end)
    if len(links) > 1:
        return dict(result="invalid", reason="multiple inbound links in probe window")
    link = links[0] if links else None
    result = dict(
        subscribed=names.count("ble_probe_connected") == 1,
        protected_write_rejected="ble_probe_protected_write_rejected_as_expected" in names,
        physical_disconnect=link is not None and link.closed is not None,
        encryption_status=link.encryption_status if link else [],
        encrypted_at_disconnect=link.encrypted_at_disconnect if link else None,
        disconnect_reason=link.disconnect_reason if link else None,
    )
    if result["physical_disconnect"]:
        result["disconnected_at"] = datetime.fromtimestamp(link.closed).astimezone().isoformat()
    failed = next((r for r in events if r["event"] == "ble_probe_failed"), None)
    if protected and not result["protected_write_rejected"]:
        # This arm never reached the protected write, so its reconnect is incomparable.
        result.update(result="invalid", reason="expected protected-write rejection missing")
        if failed:
            result["watch_error"] = failed["details"].get("error", "")
    elif failed:
        result.update(result="failure", reason=failed["details"].get("error", "Watch probe failed"))
    elif not result["subscribed"] or not result["physical_disconnect"]:
        result.update(result="invalid", reason="subscription or physical disconnect missing")
    elif protected and not result["encrypted_at_disconnect"]:
        result.update(result="invalid", reason="protected write acknowledged without confirmed link encryption")
    else:
        result.update(result="success", reason="subscription and physical disconnect confirmed")
    return result


def read_events(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def captured_command(args, path, timeout=38):
    with path.open("w") as output:
        return subprocess.run(args, stdout=output, stderr=output, timeout=timeout).returncode


def live(args):
    readback = json.loads(args.readback.read_text())["info"]["arguments"]
    device = readback[readback.index("--device") + 1]
    local = ROOT / ".local"
    local.mkdir(mode=0o700, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix="ble-reconnect-", dir=local))
    report = {"directory": str(folder), "phases": {}}

    def device_command(name, command):
        return captured_command(["xcrun", "devicectl", "--timeout", "30", "device", *command],
                                folder / f"{name}.log")

    probe_launched = False
    try:
        receiver = MAC_APP / "Contents/MacOS/AuMicReceiver"
        version = subprocess.check_output(["/usr/libexec/PlistBuddy", "-c", "Print CFBundleShortVersionString",
                                           MAC_APP / "Contents/Info.plist"], text=True).strip()
        running = subprocess.run(["pgrep", "-f", f"^{re.escape(str(receiver))}$"],
                                 stdout=subprocess.DEVNULL).returncode == 0
        if version != "0.4.42" or not running:
            raise RuntimeError("expected the running Mac receiver 0.4.42")
        if device_command("version", ["info", "apps", "--device", device, "--bundle-id", APP]):
            log = (folder / "version.log").read_text()
            raise RuntimeError("Watch locked" if "locked" in log else "Watch developer channel unavailable")
        if not re.search(rf"{re.escape(APP)}\s+1\.0\s+49\s*$", (folder / "version.log").read_text(), re.M):
            raise RuntimeError("expected installed Watch 1.0 (49)")

        previous_disconnect = None
        for name in ("ordinary", "ordinary-reconnect", "protected", "protected-reconnect"):
            protected = name == "protected"
            arguments = ["--check-ble-connection"] + (["--probe-protected-write"] if protected else [])
            start = time.time()
            print(f"Running {name}", flush=True)
            if device_command(f"{name}-launch", ["process", "launch", "--terminate-existing",
                                                  "--device", device, APP, "--", *arguments]):
                raise RuntimeError(f"{name} could not launch through the developer channel")
            probe_launched = True
            time.sleep(14 if protected else 7)
            end = time.time()
            path = folder / f"{name}-controls.jsonl"
            if device_command(f"{name}-copy", ["copy", "from", "--device", device,
                                                "--domain-type", "appDataContainer", "--domain-identifier", APP,
                                                "--source", "Documents/AuMicDiagnostics/controls.jsonl",
                                                "--destination", str(path)]):
                raise RuntimeError(f"{name} Watch log could not be retrieved")
            mac_path = folder / f"{name}-mac.log"
            since = datetime.fromtimestamp(start).strftime("%Y-%m-%d %H:%M:%S")
            if captured_command(["/usr/bin/log", "show", "--start", since, "--info",
                                 "--predicate", PREDICATE], mac_path):
                raise RuntimeError(f"{name} Mac system log could not be retrieved")
            result = classify(read_events(path), mac_path.read_text(), start, end, protected)
            if name.endswith("-reconnect") and (previous_disconnect is None or previous_disconnect >= start):
                result.update(result="invalid", reason="preceding physical disconnect unconfirmed")
            report["phases"][name] = result
            if result["result"] != "success":
                break
            previous_disconnect = datetime.fromisoformat(result["disconnected_at"]).timestamp()

    except (OSError, subprocess.SubprocessError, RuntimeError) as error:
        report["blocked"] = str(error)
    finally:
        if probe_launched:
            try:
                relaunch = device_command("return-to-app", ["process", "launch", "--terminate-existing",
                                                            "--device", device, APP]) == 0
            except (OSError, subprocess.SubprocessError):
                relaunch = False
            report["app_relaunch"] = "succeeded" if relaunch else "developer channel unavailable"
        report["counts"] = {result: sum(phase["result"] == result for phase in report["phases"].values())
                            for result in ("success", "failure", "invalid")}
        (folder / "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0 if (len(report["phases"]) == 4 and
                 all(item["result"] == "success" for item in report["phases"].values())) else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="mode", required=True)
    run = commands.add_parser("run")
    run.add_argument("readback", type=Path, help="local devicectl version-readback JSON for the Watch")
    replay = commands.add_parser("replay")
    replay.add_argument("controls", type=Path)
    replay.add_argument("mac_log", type=Path)
    replay.add_argument("start", type=datetime.fromisoformat)
    replay.add_argument("end", type=datetime.fromisoformat)
    replay.add_argument("--protected", action="store_true")
    args = parser.parse_args()
    if args.mode == "run":
        return live(args)
    result = classify(read_events(args.controls), args.mac_log.read_text(),
                      args.start.timestamp(), args.end.timestamp(), args.protected)
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0 if result["result"] == "success" else 1


if __name__ == "__main__":
    raise SystemExit(main())
