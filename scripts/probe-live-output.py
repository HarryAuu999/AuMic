#!/usr/bin/env python3
"""Isolated real HTTP -> continuous engine -> BlackHole input probe.
No Watch, no system-default changes, no M1 recordings overwritten.
"""
from pathlib import Path
import array, json, math, os, secrets, socket, subprocess, time, urllib.request, wave, uuid
root=Path(__file__).resolve().parent.parent
folder=root/'.local/m2'/('live-probe-'+str(int(time.time())))
local=folder/'.local';local.mkdir(parents=True)
port=18766
with socket.socket() as check: check.bind(('127.0.0.1',port))
token=secrets.token_hex(32)
(local/'config.json').write_text(json.dumps(dict(host='127.0.0.1',port=port,token=token)))
(local/'output-device.txt').write_text('BlackHole2ch_UID\n')
log=(folder/'receiver.log').open('w');env={**os.environ,'AUMIC_ROOT':str(folder)}
server=subprocess.Popen([str(root/'.local/build/debug/AuMicReceiver'),'--headless','--save-diagnostics'],env=env,stdout=log,stderr=log)
capture=None
base=f'http://127.0.0.1:{port}'
opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
def request(path,body=None,headers=None):
    h={'Authorization':'Bearer '+token,'Content-Type':'application/json'};h.update(headers or {})
    return json.loads(opener.open(urllib.request.Request(base+path,data=body,headers=h),timeout=4).read())
try:
    for _ in range(70):
        try: request('/health');break
        except Exception:time.sleep(.1)
    else:raise RuntimeError('Receiver did not become ready')
    captureLog=(folder/'capture.log').open('w');captureReport=(folder/'capture-report.json').open('w')
    capture=subprocess.Popen([str(root/'.local/m2/AuMicAudioProbe'),'capture','--uid','BlackHole2ch_UID','--capture',str(folder/'captured.wav'),'--seconds','6'],stdout=captureReport,stderr=captureLog)
    time.sleep(.5)
    spec=dict(format='PCM16LE',sampleRate=16000,channels=1)
    # Read protocol keys from the shared v1 spec, not an alternate test endpoint.
    session=request('/v1/sessions',json.dumps(spec).encode(),{'Idempotency-Key':str(uuid.uuid4())})['sessionID']
    samples=array.array('h',(int(.25*32767*math.cos(2*math.pi*(440 if i<1600 else 880)*i/16000)) if i<1600 or i>=17600 else 0 for i in range(19200)))
    raw=samples.tobytes();start=0
    for sequence,frames in enumerate([8000,8000,3200]):
        body=raw[start*2:(start+frames)*2]
        request(f'/v1/sessions/{session}/chunks/{sequence}',body,{'Content-Type':'application/octet-stream','X-Start-Frame':str(start),'X-Frame-Count':str(frames),'X-Queue-Frames':str(frames)})
        if sequence==0: # same bytes/retry must not enter live output twice
            request(f'/v1/sessions/{session}/chunks/{sequence}',body,{'Content-Type':'application/octet-stream','X-Start-Frame':str(start),'X-Frame-Count':str(frames),'X-Queue-Frames':str(frames)})
        start+=frames
        if sequence<2:time.sleep(.5)
    ack=request(f'/v1/sessions/{session}/stop',json.dumps(dict(finalSequence=2,totalFrames=19200)).encode())
    timeline=[]
    for _ in range(40):
        statuses=json.loads((local/'playback-status.json').read_text());status=next(s for s in statuses if s['sessionID']==session)
        timeline.append({'unix':time.time(),**status})
        if status['state'] in ['drained','failed']:break
        time.sleep(.1)
    capture.wait(timeout=10);captureReport.close();captureLog.close()
    if capture.returncode:raise RuntimeError('Virtual capture failed')
    snapshot=json.loads((local/f'recordings/{session}.json').read_text())
    with wave.open(str(folder/'captured.wav')) as w: sound=array.array('h',w.readframes(w.getnframes()))[::2]
    onset=next(i for i,v in enumerate(sound) if abs(v)>500)
    def rms(a,b):
        values=sound[onset+int(a*48000):onset+int(b*48000)];return math.sqrt(sum(v*v for v in values)/len(values))/32768
    def frequency(a,b):
        values=sound[onset+int(a*48000):onset+int(b*48000)];cross=sum(x<0<=y for x,y in zip(values,values[1:]));return cross*48000/len(values)
    result=dict(folder=str(folder.relative_to(root)),sessionID=session,ack=ack,upload=snapshot,playback=timeline[-1],timeline=timeline,onsetRMS=rms(.01,.08),middleRMS=rms(.4,.5),tailRMS=rms(1.12,1.18),onsetHz=frequency(.01,.08),tailHz=frequency(1.12,1.18))
    result['passed']=ack['complete'] and snapshot['frames']==19200 and status['state']=='drained' and status['receivedFrames']==status['playedFrames']==19200 and result['onsetRMS']>.1 and result['tailRMS']>.1 and result['middleRMS']<.001 and abs(result['onsetHz']-440)<20 and abs(result['tailHz']-880)<20
    (folder/'result.json').write_text(json.dumps(result,indent=2));(root/'.local/m2/live-output-probe.json').write_text(json.dumps(result,indent=2));print(json.dumps(result,indent=2))
    if not result['passed']:raise RuntimeError('Continuous output checks did not pass')
finally:
    if capture is not None and capture.poll() is None:capture.terminate();capture.wait(timeout=5)
    server.terminate();server.wait(timeout=5);log.close()
