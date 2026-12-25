#!/usr/bin/env python3
"""Report local expiry of an actual Watch install bundle, including complications."""
import argparse
import plistlib
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path


def inspect(bundle):
    info = plistlib.loads((bundle / 'Info.plist').read_bytes())
    data = subprocess.check_output(
        ['security', 'cms', '-D', '-i', str(bundle / 'embedded.mobileprovision')],
        stderr=subprocess.DEVNULL,
    )
    profile = plistlib.loads(data)
    expiry = profile['ExpirationDate']
    if expiry.tzinfo is None:
        expiry = expiry.replace(tzinfo=timezone.utc)
    return info['CFBundleVersion'], expiry.astimezone()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path, help='Watch .app to install (not the iPhone wrapper)')
    args = parser.parse_args()
    bundles = [args.app, *sorted((args.app / 'PlugIns').glob('*.appex'))]
    now = datetime.now().astimezone()
    expired = False
    for bundle in bundles:
        try:
            version, expiry = inspect(bundle)
        except (OSError, KeyError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError):
            print(f'{bundle.name} 无法读取开发许可', file=sys.stderr)
            return 2
        remaining = int((expiry - now).total_seconds() // 60)
        expired |= expiry <= now
        status = '已过期' if expiry <= now else f'剩余 {remaining//1440} 天 {remaining//60%24} 小时 {remaining%60} 分钟'
        print(f'{bundle.name} ({version})  {expiry:%Y-%m-%d %H:%M:%S %z}  {status}')
    return int(expired)


if __name__ == '__main__':
    sys.exit(main())
