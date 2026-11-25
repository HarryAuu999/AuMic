#!/usr/bin/env python3
"""Generate local-only development settings. Never prints credentials."""
import re, json, os, pathlib, plistlib, secrets, subprocess
root = pathlib.Path(__file__).resolve().parents[1]
local = root / '.local'
local.mkdir(exist_ok=True, mode=0o700)
os.chmod(local, 0o700)
# The Watch resolves this name again after DHCP changes the Mac's Wi-Fi address.
label = subprocess.check_output(['/usr/sbin/scutil', '--get', 'LocalHostName'], text=True).strip().lower()
if not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label):
    raise SystemExit('无法读取有效的 Mac 局域网名称')
host = label + '.local'
config_path = local / 'config.json'
previous = json.loads(config_path.read_text()) if config_path.exists() else {}
config = dict(host=host, port=18765, token=previous.get('token') or secrets.token_hex(32))
config_path.write_text(json.dumps(config, indent=2) + '\n')
os.chmod(config_path, 0o600)
# The development-only ATS exception is scoped to the selected local hostname.
# URLSession still decides whether Watch uses Wi-Fi or its paired phone's proxy.
watch = root / 'AuMic Watch App' / 'LocalConfig.swift'
watch.write_text('// Generated local settings. Do not commit.\nimport Foundation\nenum LocalConfig {\n    static let address = ' + json.dumps(f'http://{host}:18765') + '\n    static let token = ' + json.dumps(config['token']) + '\n}\n')
os.chmod(watch, 0o600)
(local / 'recordings').mkdir(exist_ok=True)
print(f'配置已准备：http://{host}:18765（凭据仅保存在本机ignored文件）')

info = plistlib.loads((root / 'WatchInfo.plist').read_bytes())
info['NSAppTransportSecurity']['NSExceptionDomains'] = {host: {'NSExceptionAllowsInsecureHTTPLoads': True}}
(local / 'WatchInfo.plist').write_bytes(plistlib.dumps(info))
