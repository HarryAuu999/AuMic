#!/usr/bin/env python3
"""One user Watch/Codex trial; observe artifacts and always restore original input."""
from pathlib import Path
import datetime,json,signal,subprocess,time
root=Path(__file__).resolve().parent.parent;folder=root/'.local/m2';binary=folder/'AuMicAudioProbe'
baseline=json.loads((folder/'device-baseline.json').read_text());original=next(d['uid'] for d in baseline['devices'] if d['id']==baseline['defaultInputID'])
recording_baseline=set(json.loads((folder/'watch-recording-baseline.json').read_text()))
marker=folder/'watch-codex-confirmed';events=[];observations=[];changed=False;capture=None
if marker.exists():raise RuntimeError('Previous trial marker exists; inspect before rerun')
def inventory():return json.loads(subprocess.check_output([str(binary),'devices'],text=True))
def record(event,**data):
    row=dict(utc=datetime.datetime.now(datetime.timezone.utc).isoformat(),event=event,**data);events.append(row)
    (folder/'watch-input-events.json').write_text(json.dumps(events,indent=2));print(json.dumps(row),flush=True)
def restore():
    global changed
    if changed:
        subprocess.run([str(binary),'set-input','--uid',original],check=True,stdout=subprocess.DEVNULL)
        after=inventory();(folder/'devices-after-watch-probe.json').write_text(json.dumps(after,indent=2));changed=False
        record('original_input_restored',uid=original,defaultOutputID=after['defaultOutputID'],defaultSystemOutputID=after['defaultSystemOutputID'])
def stop_capture():
    if capture is not None and capture.poll() is None:capture.send_signal(signal.SIGINT);capture.wait(timeout=10)
def interrupted(signum,frame):
    stop_capture();restore();raise SystemExit(128+signum)
signal.signal(signal.SIGINT,interrupted);signal.signal(signal.SIGTERM,interrupted)
try:
    before=inventory();current=next(d['uid'] for d in before['devices'] if d['id']==before['defaultInputID'])
    if current!=original:raise RuntimeError('Original input no longer matches saved baseline')
    changed=True;subprocess.run([str(binary),'set-input','--uid','BlackHole2ch_UID'],check=True,stdout=subprocess.DEVNULL)
    during=inventory();(folder/'devices-during-watch-probe.json').write_text(json.dumps(during,indent=2))
    if during['defaultOutputID']!=before['defaultOutputID'] or during['defaultSystemOutputID']!=before['defaultSystemOutputID']:raise RuntimeError('Unexpected output change')
    captureReport=(folder/'watch-system-capture-report.json').open('w');captureLog=(folder/'watch-system-capture.log').open('w')
    capture=subprocess.Popen([str(binary),'capture','--uid','BlackHole2ch_UID','--capture',str(folder/'watch-system-input.wav'),'--seconds','110'],stdout=captureReport,stderr=captureLog)
    record('watch_window_ready',input='BlackHole2ch_UID',maximumSeconds=120)
    deadline=time.monotonic()+120;last_print=0
    while time.monotonic()<deadline:
        sessions=[]
        for p in (root/'.local/recordings').glob('*.json'):
            if p.name in recording_baseline:continue
            try:sessions.append(json.loads(p.read_text()))
            except (OSError,ValueError):pass
        try:playback=json.loads((root/'.local/playback-status.json').read_text())
        except (OSError,ValueError):playback=[]
        if sessions:
            row=dict(unix=time.time(),sessions=sessions,playback=playback);observations.append(row)
            (folder/'watch-observations.json').write_text(json.dumps(observations,indent=2))
            if time.monotonic()-last_print>10:
                record('watch_observed',sessions=[{k:s.get(k) for k in ['sessionID','state','frames','chunks']} for s in sessions],playback=playback);last_print=time.monotonic()
            if marker.exists() and all(s['state']!='receiving' for s in sessions) and all(p['state'] in ['drained','failed'] for p in playback):break
        time.sleep(.25)
    stop_capture();captureReport.close();captureLog.close();record('watch_window_finished')
finally:
    stop_capture();restore()
