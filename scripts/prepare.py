#!/usr/bin/env python3
"""Generate local-only development settings. Never prints credentials."""
import ipaddress, json, os, pathlib, plistlib, secrets, subprocess
root = pathlib.Path(__file__).resolve().parents[1]
local = root / '.local'
local.mkdir(exist_ok=True, mode=0o700)
os.chmod(local, 0o700)
# VPNs can own the default route. Only choose a physical LAN interface.
route = subprocess.run(['/sbin/route', '-n', 'get', 'default'], capture_output=True, text=True).stdout
preferred = next((line.split(':', 1)[1].strip() for line in route.splitlines() if 'interface:' in line), 'en0')
interfaces = subprocess.run(['/sbin/ifconfig', '-l'], capture_output=True, text=True).stdout.split()
candidates = ([preferred] if preferred.startswith('en') else []) + ['en0'] + [x for x in interfaces if x.startswith('en')]
host = ''
for interface in dict.fromkeys(candidates):
    address = subprocess.run(['/usr/sbin/ipconfig', 'getifaddr', interface], capture_output=True, text=True).stdout.strip()
    if address and not ipaddress.ip_address(address).is_link_local:
        host = address
        break
if not host:
    raise SystemExit('未发现局域网IPv4地址，请连接可信Wi-Fi后重试。')
config_path = local / 'config.json'
previous = json.loads(config_path.read_text()) if config_path.exists() else {}
config = dict(host=host, port=18765, token=previous.get('token') or secrets.token_hex(32))
config_path.write_text(json.dumps(config, indent=2) + '\n')
os.chmod(config_path, 0o600)
# The development-only ATS exception is scoped to the selected LAN IP.
# URLSession still decides whether Watch uses Wi-Fi or its paired phone's proxy.
watch = root / 'AuMic Watch App' / 'LocalConfig.swift'
watch.write_text('// Generated local settings. Do not commit.\nimport Foundation\nenum LocalConfig {\n    static let address = ' + json.dumps(f'http://{host}:18765') + '\n    static let token = ' + json.dumps(config['token']) + '\n}\n')
os.chmod(watch, 0o600)
(local / 'recordings').mkdir(exist_ok=True)
print(f'配置已准备：http://{host}:18765（凭据仅保存在本机ignored文件）')

info = plistlib.loads((root / 'WatchInfo.plist').read_bytes())
info['NSAppTransportSecurity']['NSExceptionDomains'] = {host: {'NSExceptionAllowsInsecureHTTPLoads': True}}
(local / 'WatchInfo.plist').write_bytes(plistlib.dumps(info))
