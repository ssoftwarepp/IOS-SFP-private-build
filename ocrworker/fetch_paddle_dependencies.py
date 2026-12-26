#!/usr/bin/env python3
"""Fetch pinned upstream ncnn + OpenCV sources and PP-OCRv5 model metadata."""
import hashlib
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / '.codex-session-data/paddle-build'
LOCK = ROOT / 'third_party/paddleocr/dependencies.lock.json'


def main():
    for item in json.loads(LOCK.read_text(encoding='utf-8'))['downloads']:
        path = ROOT / item['path']
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists():
            temporary = path.with_suffix(path.suffix + '.download')
            subprocess.run(['curl', '-fL', '--retry', '2', '--max-time', '300', item['url'], '-o', str(temporary)], check=True)
            if hashlib.sha256(temporary.read_bytes()).hexdigest() != item['sha256']:
                raise RuntimeError('Checksum mismatch: ' + item['url'])
            temporary.rename(path)
        if hashlib.sha256(path.read_bytes()).hexdigest() != item['sha256']:
            raise RuntimeError('Existing file checksum mismatch: ' + str(path))
        print('Verified', path.name)
    for name in ('ncnn-20261020', 'opencv-4.10.0'):
        if not (WORK / name).exists():
            subprocess.run(['tar', '-xzf', str(WORK / (name + '.tar.gz')), '-C', str(WORK)], check=True)


if __name__ == '__main__':
    main()
