#!/usr/bin/env python3
"""Generate local-only development settings. Never prints credentials."""
import ipaddress, re, json, os, pathlib, plistlib, secrets, subprocess


def wifi_address():
    try:
        ports = subprocess.check_output(['/usr/sbin/networksetup', '-listallhardwareports'], text=True, stderr=subprocess.DEVNULL)
        match = re.search(r'^Hardware Port: Wi-Fi\s*\nDevice: (en[0-9]+)$', ports, re.MULTILINE)
        if match:
            ip = subprocess.check_output(['/usr/sbin/ipconfig', 'getifaddr', match[1]], text=True, stderr=subprocess.DEVNULL)
            address = ipaddress.IPv4Address(ip.strip())
            private_ranges = ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')
            if any(address in ipaddress.IPv4Network(block) for block in private_ranges):
                return str(address)
    except (subprocess.CalledProcessError, ValueError):
        pass
    return None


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
installed_config = pathlib.Path.home() / 'Library/Application Support/AuMic/config.json'
if not previous.get('token') and installed_config.is_file():
    previous = json.loads(installed_config.read_text())
config = dict(host=host, port=18765, token=previous.get('token') or secrets.token_hex(32))
for field in ('inputDeviceUID', 'outputDeviceUID'):
    if field in previous:
        config[field] = previous[field]
config_path.write_text(json.dumps(config, indent=2) + '\n')
os.chmod(config_path, 0o600)
# The development-only ATS exception is scoped to the selected local hostname.
# URLSession still decides whether Watch uses Wi-Fi or its paired phone's proxy.
watch = root / 'AuMic Watch App' / 'LocalConfig.swift'
ipv4 = wifi_address()
port = config['port']
address = json.dumps(f'http://{host}:{port}')
fallback = json.dumps(f'http://{ipv4}:{port}') if ipv4 else 'nil'
token = json.dumps(config['token'])
watch.write_text(
    '// Generated local settings. Do not commit.\nimport Foundation\nenum LocalConfig {\n'
    f'    static let address = {address}\n'
    f'    static let fallbackAddress: String? = {fallback}\n'
    f'    static let token = {token}\n'
    '}\n'
)
os.chmod(watch, 0o600)
import runpy
runpy.run_path(str(root / 'scripts/prepare-return.py'))
(local / 'recordings').mkdir(exist_ok=True)
print(f'配置已准备：http://{host}:18765（凭据仅保存在本机ignored文件）')
print('Wi-Fi 数字地址备用已准备' if ipv4 else '未读取到可用的 Wi-Fi 私有 IPv4 地址')

info = plistlib.loads((root / 'WatchInfo.plist').read_bytes())
info['NSAppTransportSecurity']['NSExceptionDomains'] = {host: {'NSExceptionAllowsInsecureHTTPLoads': True}}
(local / 'WatchInfo.plist').write_bytes(plistlib.dumps(info))
