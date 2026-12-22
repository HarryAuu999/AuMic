"""Read-only summary of a Mac's Apple Watch developer Bluetooth handshake events."""
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

def summarize(lines):
    counts = Counter()
    opening = False
    watch = set()
    for line in lines:
        if 'DidOpenL2CAPChannel' in line:
            opening = 'Apple Watch' in line and 'error kNoErr' in line
            if opening:
                counts['打开通道'] += 1
            continue
        match = re.search(r'bluetooth-(\d+)', line)
        if not match:
            continue
        channel = match[1]
        if opening and 'CBConnection ' in line:
            watch.add(channel)
            opening = False
        if channel not in watch:
            continue
        for pattern, name in [('CBConnection failed to activate', '激活失败'),
                              ('CBConnection activated', '已激活'),
                              ('received error reading message', '读取应答失败'),
                              ('to "Completed"', '蓝牙准备完成'),
                              ('errorCode: 1035', '连接被拒')]:
            if pattern in line:
                counts[name] += 1
                if name == "蓝牙准备完成":
                    watch.discard(channel)
    return dict(counts)

if __name__ == '__main__':
    if len(sys.argv) > 1:
        lines = Path(sys.argv[1]).read_text().splitlines()
    else:
        lines = subprocess.check_output(['/usr/bin/log','show','--last','10m','--style','compact',
            '--predicate','process == "remotepairingd" AND (eventMessage CONTAINS "DidOpenL2CAPChannel" OR eventMessage CONTAINS "bluetooth-")'], text=True).splitlines()
    print('按通道打开与相邻事件估计，多个设备同时连接时需人工核对。')
    print(summarize(lines) or '无可匹配事件')
