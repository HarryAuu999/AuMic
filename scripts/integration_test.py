#!/usr/bin/env python3
"""Exercise the real NWListener over TCP using synthetic PCM, never microphone data."""
import base64, hashlib, hmac, http.client, json, math, os, pathlib, secrets, socket, struct, subprocess, sys, tempfile, time, urllib.error, urllib.request, uuid, wave
root = pathlib.Path(__file__).resolve().parents[1]
config = {'host': '127.0.0.1', 'token': secrets.token_hex(32)}


def check_migration(directory, settings):
    legacy = directory / 'legacy'
    recordings = legacy / 'recordings'
    recordings.mkdir(parents=True)
    settings = {**settings, 'inputDeviceUID': 'fixture-input', 'outputDeviceUID': 'fixture-output'}
    (legacy / 'config.json').write_text(json.dumps(settings))
    journal = legacy / 'input-recovery.json'
    journal.write_text('"original microphone"')
    sid = str(uuid.uuid4())
    original_wav = recordings / f'{sid}.wav'
    original_wav.write_bytes(b'fixture')
    sidecar = recordings / f'{sid}.json'
    sidecar.write_text(json.dumps({'sessionID': sid, 'file': str(original_wav)}))
    destination = directory / 'Application Support' / 'AuMic'
    migrate = [sys.executable, str(root / 'scripts/migrate-mac-data.py'), str(legacy), str(destination)]
    subprocess.run(migrate, check=True)
    assert json.loads((destination / 'config.json').read_text()) == settings
    journal_copy = destination / journal.name
    assert journal_copy.read_bytes() == journal.read_bytes()
    wav_copy = destination / 'recordings' / original_wav.name
    assert wav_copy.read_bytes() == original_wav.read_bytes()
    assert pathlib.Path(json.loads(wav_copy.with_suffix('.json').read_text())['file']).resolve() == wav_copy.resolve()
    assert json.loads(sidecar.read_text())['file'] == str(original_wav)
    # A completed recovery and newer recordings must survive a second install.
    journal_copy.unlink()
    wav_copy.write_bytes(b'new fixture')
    subprocess.run(migrate, check=True)
    assert not journal_copy.exists() and wav_copy.read_bytes() == b'new fixture'


def check_recovery_watcher(directory, receiver):
    """Kill a synthetic parent while the recovery executable waits on its pipe."""
    folder = directory / 'crash-fixture'
    folder.mkdir()
    generation = str(uuid.uuid4())
    journal = folder / 'input-recovery.json'
    # The fictitious target can never be the current Core Audio device.
    journal.write_text(json.dumps({'generation': generation, 'previous': 'fixture-original',
                                   'target': 'synthetic-never-selected-' + generation}))
    launch_parent = """
import os, signal, subprocess, sys
read_end, write_end = os.pipe()
subprocess.Popen(sys.argv[1:], stdin=read_end, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
os.close(read_end)
print("ready", flush=True)
signal.pause()
"""
    parent = subprocess.Popen([sys.executable, '-c', launch_parent, str(receiver),
                               '--recover-input-on-exit', generation],
                              env={**os.environ, 'AUMIC_RECOVERY_DIRECTORY': str(folder)},
                              stdout=subprocess.PIPE, text=True)
    try:
        assert parent.stdout.readline().strip() == 'ready'
        time.sleep(.15)
        assert journal.is_file(), 'watcher recovered while the parent was alive'
    finally:
        parent.kill()
        parent.wait(timeout=5)
        parent.stdout.close()
    for _ in range(100):
        if not journal.exists():
            return
        time.sleep(.05)
    raise AssertionError('watcher did not clean the matching journal after parent exit')


# Keep synthetic test recordings away from user's real acceptance recordings.
with tempfile.TemporaryDirectory(prefix='aumic-network-') as directory:
    testroot = pathlib.Path(directory)
    (testroot / '.local').mkdir()
    probe = socket.socket(); probe.bind((config['host'], 0)); port = probe.getsockname()[1]; probe.close()
    config['port'] = port
    check_migration(testroot, config)
    receiver = root / '.local/build/debug/AuMicReceiver'
    check_recovery_watcher(testroot, receiver)
    (testroot / '.local/config.json').write_text(json.dumps(config))
    log = (root / '.local/network-server.log').open('w')
    process = subprocess.Popen([str(receiver), '--headless', '--save-diagnostics'], env={**os.environ, 'AUMIC_ROOT': directory}, stdout=log, stderr=log)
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
    def abort(key, auth=True):
        return req('/v1/sessions/abort', b'', {'Idempotency-Key': key}, auth=auth)[0]
    results = ['device UIDs and recovery record migrate without changing originals or replaying an old recovery',
               'matching crash journal survives while the parent is alive and clears after fixture parent SIGKILL']
    try:
        for _ in range(50):
            try:
                assert req('/health')[1]['protocolVersion'] == 1; break
            except (OSError, urllib.error.URLError): time.sleep(.1)
        else: raise AssertionError('server did not listen')
        status_files = [testroot / '.local' / name for name in ('playback-status.json', 'dictation-link-status.json')]
        for _ in range(50):
            if all(path.exists() for path in status_files):
                break
            time.sleep(.02)
        before = [path.stat().st_mtime_ns for path in status_files]
        time.sleep(.65)  # Cross multiple receiver timer periods while nothing changes.
        assert [path.stat().st_mtime_ns for path in status_files] == before
        results.append('idle status files are not rewritten on the receiver timer')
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
        connection = http.client.HTTPConnection(config['host'], port, timeout=4)
        try:
            connection.connect()
            original_socket = connection.sock
            auth = {'Authorization': 'Bearer ' + config['token']}
            connection.request('POST', '/v1/sessions', json.dumps(dict(format='PCM16LE', sampleRate=16000, channels=1)),
                               {**auth, 'Idempotency-Key': str(uuid.uuid4())})
            response = connection.getresponse()
            assert response.status == 200 and response.getheader('Connection') == 'keep-alive'
            session = json.load(response)['sessionID']
            assert connection.sock is original_socket
            connection.request('POST', f'/v1/sessions/{session}/chunks/0', b'\x01\x00',
                               {**auth, 'X-Start-Frame': '0', 'X-Frame-Count': '1'})
            response = connection.getresponse()
            assert response.status == 200 and json.load(response)['totalFrames'] == 1
            assert connection.sock is original_socket
            connection.request('POST', f'/v1/sessions/{session}/stop', json.dumps(dict(finalSequence=0, totalFrames=1)),
                               {**auth, 'Connection': 'close'})
            response = connection.getresponse()
            assert response.status == 200 and response.getheader('Connection') == 'close'
            assert json.load(response)['complete']
            assert connection.sock is None
        finally:
            connection.close()
        results.append('one TCP connection handled create, chunk and stop; client close honored')
        for duration, batch_ms in [(1.2, 500), (30, 500), (120, 500), (1.25, 200), (1.2, 500), (1.2, 500)]:
            key = str(uuid.uuid4()); sid = create(key); assert create(key) == sid
            count = int(duration * 16000)
            pcm = b''.join(struct.pack('<h', round(9000 * math.sin(2 * math.pi * 440 * i / 16000))) for i in range(count))
            assert chunk(sid, 1, pcm[:16000], 8000)[0] == 409
            batch_bytes = batch_ms * 32
            for seq, offset in enumerate(range(0, len(pcm), batch_bytes)):
                part = pcm[offset:offset+batch_bytes]
                # This generator runs faster than the Watch's real-time tap.
                # A full archival queue rejects admission before changing the cursor.
                for _ in range(100):
                    status, ack = chunk(sid, seq, part, offset//2)
                    if status != 503 or ack.get('error') != '录音写盘积压，请重新开始':
                        break
                    time.sleep(.01)
                assert status == 200 and ack['totalFrames'] == offset//2 + len(part)//2, (duration, seq, status, ack)
                if seq == 0:
                    assert chunk(sid, seq, part, offset//2) == (status, ack)
                    assert chunk(sid, seq, b'\0' * len(part), offset//2)[0] == 409
            stop = dict(finalSequence=seq, totalFrames=count)
            assert req(f'/v1/sessions/{sid}/stop', dict(finalSequence=seq+1, totalFrames=count))[0] == 409
            result = req(f'/v1/sessions/{sid}/stop', stop)
            assert result[0] == 200 and result[1]['complete']
            assert req(f'/v1/sessions/{sid}/stop', stop, {'X-Wait-For-Playback': '1'}) == result
            assert abort(key) == 200 and req(f'/v1/sessions/{sid}/stop', stop) == result
            assert chunk(sid, seq+1, b'\0\0', count)[0] == 409
            file = testroot / f'.local/recordings/{sid}.wav'
            with wave.open(str(file)) as wav:
                assert (wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes()) == (1,2,16000,count)
                assert wav.readframes(count) == pcm
            results.append(f'{duration}s synthetic PCM: {seq+1} chunks ({batch_ms} ms), exact WAV bytes/frames, dedupe, missing/conflict/stop checks')
        early_key = str(uuid.uuid4())
        assert abort(early_key, auth=False) == 401
        assert abort(early_key) == 200
        start_spec = dict(format='PCM16LE', sampleRate=16000, channels=1)
        assert req('/v1/sessions', start_spec, {'Idempotency-Key': early_key})[0] == 409
        active_key = str(uuid.uuid4())
        aborted_sid = create(active_key)
        assert chunk(aborted_sid, 0, b'\x01\x00', 0)[0] == 200
        assert abort(active_key) == 200
        assert req(f'/v1/sessions/{aborted_sid}/stop', dict(finalSequence=0,totalFrames=1))[0] == 409
        current = create()
        assert abort(active_key) == 200
        assert chunk(current, 0, b'\x01\x00', 0)[0] == 200
        assert req(f'/v1/sessions/{current}/stop', dict(finalSequence=0,totalFrames=1))[0] == 200
        results.append('authenticated abort handles reversed request order, duplicate abort, and committed stop')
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
    recordings = testroot / '.local' / 'recordings'
    before_files = {p.name: hashlib.sha256(p.read_bytes()).digest() for p in recordings.iterdir()}
    before_status = [path.read_bytes() for path in status_files]
    process = subprocess.Popen([str(root / '.local/build/debug/AuMicReceiver'), '--headless'],
                               env={**os.environ, 'AUMIC_ROOT': directory},
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(50):
            try:
                assert req('/health')[0] == 200
                break
            except (OSError, urllib.error.URLError):
                time.sleep(.1)
        else:
            raise AssertionError('receiver without diagnostic saving did not start')
        sid = create()
        pcm = b'\x02\x00' * 32
        assert chunk(sid, 0, pcm, 0)[1]['totalFrames'] == 32
        assert chunk(sid, 0, pcm, 0)[1]['totalFrames'] == 32
        assert req(f'/v1/sessions/{sid}/stop', dict(finalSequence=0, totalFrames=32))[1]['complete']
        assert {p.name: hashlib.sha256(p.read_bytes()).digest() for p in recordings.iterdir()} == before_files
        assert [path.read_bytes() for path in status_files] == before_status
        results.append('diagnostics off by default; live Wi-Fi stop and idempotency work without creating files, saved recordings retained')
    finally:
        process.terminate(); process.wait(timeout=5)
    output = {'result': 'PASS', 'scope': 'Mac real NWListener + synthetic PCM; not Watch hardware acceptance', 'checks': results}
    (root / '.local/network-test.json').write_text(json.dumps(output, ensure_ascii=False, indent=2)+'\n')
    print(json.dumps(output, ensure_ascii=False, indent=2))
