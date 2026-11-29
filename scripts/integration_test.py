#!/usr/bin/env python3
"""Exercise the real NWListener over TCP using synthetic PCM, never microphone data."""
import base64, hashlib, hmac, json, math, os, pathlib, secrets, socket, struct, subprocess, tempfile, time, urllib.error, urllib.request, uuid, wave
root = pathlib.Path(__file__).resolve().parents[1]
config = {'host': '127.0.0.1', 'token': secrets.token_hex(32)}
# Keep synthetic test recordings away from user's real acceptance recordings.
with tempfile.TemporaryDirectory(prefix='aumic-network-') as directory:
    testroot = pathlib.Path(directory)
    (testroot / '.local').mkdir()
    probe = socket.socket(); probe.bind((config['host'], 0)); port = probe.getsockname()[1]; probe.close()
    config['port'] = port
    (testroot / '.local/config.json').write_text(json.dumps(config))
    log = (root / '.local/network-server.log').open('w')
    process = subprocess.Popen([str(root / '.local/build/debug/AuMicReceiver'), '--headless'], env={**os.environ, 'AUMIC_ROOT': directory}, stdout=log, stderr=log)
    base = f"http://{config['host']}:{port}"
    # Ignore proxy environment for this explicitly selected LAN service.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    def req(path, data=None, headers=None, auth=True):
        headers = dict(headers or {})
        if auth: headers['Authorization'] = 'Bearer ' + config['token']
        if isinstance(data, dict):
            data = json.dumps(data).encode(); headers['Content-Type'] = 'application/json'
        request = urllib.request.Request(base + path, data=data, headers=headers)
        try:
            with opener.open(request, timeout=4) as response: return response.status, json.load(response)
        except urllib.error.HTTPError as error: return error.code, json.load(error)
    def create(key=None):
        status, response = req('/v1/sessions', dict(format='PCM16LE', sampleRate=16000, channels=1), {'Idempotency-Key': key or str(uuid.uuid4())})
        assert status == 200, (status, response)
        return response['sessionID']
    def chunk(sid, seq, pcm, start):
        return req(f'/v1/sessions/{sid}/chunks/{seq}', pcm, {'X-Start-Frame': str(start), 'X-Frame-Count': str(len(pcm)//2)})
    results = []
    try:
        for _ in range(50):
            try:
                assert req('/health')[1]['protocolVersion'] == 1; break
            except (OSError, urllib.error.URLError): time.sleep(.1)
        else: raise AssertionError('server did not listen')
        assert req('/v1/sessions', {}, auth=False)[0] == 401
        results.append('health + unauthorized rejection')
        challenge = str(uuid.uuid4()).upper()
        status, health = req('/health', headers={'X-AuMic-Address-Challenge': challenge}, auth=False)
        expected = hmac.digest(config['token'].encode(), f'AuMic Wi-Fi address v1:{challenge}'.encode(), 'sha256')
        assert status == 200 and base64.b64decode(health['addressProof']) == expected
        results.append('receiver proved address without receiving credentials')
        # Deliberately split header and body across arbitrary TCP boundaries.
        sock = socket.create_connection((config['host'], port), timeout=3)
        for part in [b'GET /he', b'alth HTTP/1.1\r\nHo', b'st: localhost\r\n', b'\r\n']:
            sock.sendall(part); time.sleep(.01)
        response = b''
        while True:
            data = sock.recv(4096)
            if not data: break
            response += data
        sock.close(); assert response.startswith(b'HTTP/1.1 200')
        results.append('fragmented live TCP health')
        for duration in [1.2, 30, 120, 1.2, 1.2]:
            key = str(uuid.uuid4()); sid = create(key); assert create(key) == sid
            count = int(duration * 16000)
            pcm = b''.join(struct.pack('<h', round(9000 * math.sin(2 * math.pi * 440 * i / 16000))) for i in range(count))
            assert chunk(sid, 1, pcm[:16000], 8000)[0] == 409
            for seq, offset in enumerate(range(0, len(pcm), 16000)):
                part = pcm[offset:offset+16000]
                status, ack = chunk(sid, seq, part, offset//2)
                assert status == 200 and ack['totalFrames'] == offset//2 + len(part)//2
                if seq == 0:
                    assert chunk(sid, seq, part, offset//2) == (status, ack)
                    assert chunk(sid, seq, b'\0' * len(part), offset//2)[0] == 409
            stop = dict(finalSequence=seq, totalFrames=count)
            assert req(f'/v1/sessions/{sid}/stop', dict(finalSequence=seq+1, totalFrames=count))[0] == 409
            result = req(f'/v1/sessions/{sid}/stop', stop)
            assert result[0] == 200 and result[1]['complete']
            assert req(f'/v1/sessions/{sid}/stop', stop, {'X-Wait-For-Playback': '1'}) == result
            assert chunk(sid, seq+1, b'\0\0', count)[0] == 409
            file = testroot / f'.local/recordings/{sid}.wav'
            with wave.open(str(file)) as wav:
                assert (wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes()) == (1,2,16000,count)
                assert wav.readframes(count) == pcm
            results.append(f'{duration}s synthetic PCM: {seq+1} chunks, exact WAV bytes/frames, dedupe, missing/conflict/stop checks')
        # Partial header and excess body limits.
        for raw, status in [(b'POST / HTTP/1.1\r\nContent-Length: 999999\r\n\r\n', b'413'), (b'POST / HTTP/1.1\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n', b'400')]:
            with socket.create_connection((config['host'], port), timeout=3) as s:
                s.sendall(raw); assert status in s.recv(4096).split(b'\r\n')[0]
        results.append('live TCP oversized + duplicate-length rejected')
        with socket.create_connection((config['host'], port), timeout=7) as s:
            s.sendall(b'POST /v1/'); t = time.monotonic(); assert s.recv(1) == b''
            assert time.monotonic() - t < 6.5
        results.append('partial-request connection timeout <= 6.5s')
        sid = create(); assert chunk(sid, 0, b'\1\0' * 8000, 0)[0] == 200
        time.sleep(11.2)
        assert req(f'/v1/sessions/{sid}/stop', dict(finalSequence=0,totalFrames=8000))[0] == 409
        meta = json.loads((testroot / f'.local/recordings/{sid}.json').read_text())
        assert meta['state'] == 'failed'
        results.append('abandoned session timeout: partial WAV + failed metadata')
        try:
            opener.open('http://127.0.0.1:1/health', timeout=1)
            raise AssertionError('wrong address should fail')
        except urllib.error.URLError: pass
        results.append('wrong port refused')
    finally:
        process.terminate(); process.wait(timeout=5); log.close()
    output = {'result': 'PASS', 'scope': 'Mac real NWListener + synthetic PCM; not Watch hardware acceptance', 'checks': results}
    (root / '.local/network-test.json').write_text(json.dumps(output, ensure_ascii=False, indent=2)+'\n')
    print(json.dumps(output, ensure_ascii=False, indent=2))
