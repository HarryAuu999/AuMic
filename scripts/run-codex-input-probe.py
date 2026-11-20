#!/usr/bin/env python3
"""Temporarily select BlackHole as input, play known audio, always restore input.

No control over Codex UI. User starts/stops dictation and reports actual text.
The default and system output devices are never changed by this script.
"""
from pathlib import Path
import datetime, json, signal, subprocess
root=Path(__file__).resolve().parent.parent
folder=root/'.local/m2'; binary=folder/'AuMicAudioProbe'
baseline=json.loads((folder/'device-baseline.json').read_text())
original=next(d['uid'] for d in baseline['devices'] if d['id']==baseline['defaultInputID'])
events=[]; player=None; changed=False

def record(event, **data):
    row=dict(event=event, utc=datetime.datetime.now(datetime.timezone.utc).isoformat(), **data)
    events.append(row); (folder/'codex-probe-events.json').write_text(json.dumps(events, indent=2))
    print(json.dumps(row), flush=True)

def inventory():
    return json.loads(subprocess.check_output([str(binary),'devices'],text=True))

def restore():
    global changed
    if changed:
        subprocess.run([str(binary),'set-input','--uid',original],check=True,stdout=subprocess.DEVNULL)
        after=inventory();(folder/'devices-after-codex-probe.json').write_text(json.dumps(after,indent=2))
        record('restored_original_input', uid=original, defaultOutputID=after['defaultOutputID'], defaultSystemOutputID=after['defaultSystemOutputID'])
        changed=False

def interrupted(signum, frame):
    if player is not None and player.poll() is None: player.terminate();player.wait(timeout=10)
    restore();raise SystemExit(128+signum)

signal.signal(signal.SIGTERM,interrupted);signal.signal(signal.SIGINT,interrupted)
try:
    before=inventory()
    current=next(d['uid'] for d in before['devices'] if d['id']==before['defaultInputID'])
    if current!=original: raise RuntimeError('Default input changed since baseline; inspect before switching')
    record('baseline_confirmed',uid=original,defaultOutputID=before['defaultOutputID'],defaultSystemOutputID=before['defaultSystemOutputID'])
    changed=True
    subprocess.run([str(binary),'set-input','--uid','BlackHole2ch_UID'],check=True,stdout=subprocess.DEVNULL)
    during=inventory();(folder/'devices-during-codex-probe.json').write_text(json.dumps(during,indent=2))
    if during['defaultOutputID']!=before['defaultOutputID'] or during['defaultSystemOutputID']!=before['defaultSystemOutputID']:raise RuntimeError('Output device unexpectedly changed')
    record('input_is_blackhole',uid='BlackHole2ch_UID',windowSeconds=95)
    with (folder/'codex-source-report.json').open('w') as report, (folder/'codex-source.log').open('w') as log:
        player=subprocess.Popen([str(binary),'play','--uid','BlackHole2ch_UID','--wav',str(folder/'reference.wav'),'--seconds','95'],stdout=report,stderr=log)
        player.wait(timeout=115)
        if player.returncode:raise RuntimeError('Known audio playback failed')
    record('known_audio_window_finished')
finally:
    if player is not None and player.poll() is None:player.terminate();player.wait(timeout=10)
    restore()
