"""Provision one development pair without touching audio credentials or installed apps."""
import base64
import os
from pathlib import Path
import secrets

root = Path(__file__).resolve().parents[1]
key = root / '.local/return.key'
watch = root / 'AuMic Watch App/LocalConfig.swift'
source = watch.read_text().split('// Local Return key')[0]
if not key.exists():
    with os.fdopen(os.open(key, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as output:
        output.write(secrets.token_bytes(32))
raw = key.read_bytes()
if len(raw) != 32:
    raise SystemExit("Invalid local Return key")
watch.write_text(source.rstrip() + '\n// Local Return key\nextension LocalConfig { static let returnKey = "' +
                 base64.b64encode(raw).decode() + '" }\n')
