#!/usr/bin/env python3
"""Check recorded digital loopback against the saved reference; no new recording."""
from pathlib import Path
import array, json, math, wave
root = Path(__file__).resolve().parent.parent / '.local' / 'm2'
def read(path):
    with wave.open(str(path)) as source:
        return (source.getnchannels(), source.getsampwidth(), source.getframerate()), array.array('h', source.readframes(source.getnframes()))
fmt, reference = read(root / 'reference.wav')
recorded_format, captured = read(root / 'loopback.wav')
assert fmt == recorded_format == (2, 2, 48000)
reference = reference[::2]
left, right = captured[::2], captured[1::2]
first_reference = next(i for i, value in enumerate(reference) if abs(value) > 100)
first_capture = next(i for i, value in enumerate(left) if abs(value) > 100)
offset = first_capture - first_reference
assert offset >= 0 and offset + len(reference) <= len(left)
errors = [abs(a-b) for a,b in zip(reference, left[offset:offset+len(reference)])]
right_errors = [abs(a-b) for a,b in zip(reference, right[offset:offset+len(reference)])]
result = dict(sourceFrames=len(reference), capturedFrames=len(left), offsetFrames=offset,
              sampleRate=48000, leftMaxAbsoluteError=max(errors), rightMaxAbsoluteError=max(right_errors),
              leftRMSError=math.sqrt(sum(error*error for error in errors)/len(errors)),
              allReferenceSamplesMatchedBothChannels=max(errors)==0 and max(right_errors)==0,
              defaultDevicesUnchanged=json.loads((root/'loopback-report.json').read_text())['defaultDevicesUnchanged'])
result['passed'] = result['allReferenceSamplesMatchedBothChannels'] and result['defaultDevicesUnchanged']
(root/'loopback-analysis.json').write_text(json.dumps(result, indent=2)+'\n')
print(json.dumps(result, indent=2))
raise SystemExit(0 if result['passed'] else 1)
