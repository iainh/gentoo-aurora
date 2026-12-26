#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Fetch a source pinned in images/sources.json, check it and unpack it.

    scripts/fetch-pin.py KEY [--output DIR] [--cache DIR]

The archive (source_url) must have the pinned SHA-256. It is unpacked into
DIR (default out/pins), where its top-level directory is archive_root, and
that directory is printed. An archive already cached is checked again
before use, and an earlier unpacked copy is replaced.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import sys
import tarfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parent.parent


def sha256(path):
    with open(path, 'rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def download(url, destination, digest, attempts=4):
    if destination.exists() and sha256(destination) == digest:
        return destination
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_name(destination.name + '.part')
    for attempt in range(1, attempts + 1):
        try:
            request = urllib.request.Request(url, headers={'User-Agent': 'gentoo-aurora-fetch-pin'})
            with urllib.request.urlopen(request, timeout=120) as response, partial.open('wb') as stream:
                shutil.copyfileobj(response, stream, 1 << 20)
        except OSError as error:
            partial.unlink(missing_ok=True)
            if attempt == attempts:
                raise SystemExit(f'fetch-pin: {url}: {error}') from error
            time.sleep(10 * attempt)
            continue
        actual = sha256(partial)
        if actual != digest:
            partial.unlink()
            raise SystemExit(f'fetch-pin: {url} has SHA-256 {actual}, pinned {digest}')
        os.replace(partial, destination)
        return destination
    return destination


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('key')
    parser.add_argument('--output', type=Path, default=ROOT / 'out/pins')
    parser.add_argument('--cache', type=Path, default=ROOT / 'cache/sources')
    args = parser.parse_args(argv)
    pins = json.loads((ROOT / 'images/sources.json').read_text())
    if args.key not in pins:
        parser.error(f'images/sources.json has no pin {args.key}')
    pin = pins[args.key]
    archive = download(pin['source_url'], args.cache / f"{pin['archive_root']}.tar.gz", pin['sha256'])
    destination = args.output / pin['archive_root']
    if destination.is_dir():
        shutil.rmtree(destination)
    args.output.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive) as tar:
        names = {Path(member.name).parts[0] for member in tar.getmembers() if member.name not in ('', '.')}
        if names != {pin['archive_root']}:
            raise SystemExit(f"fetch-pin: {archive} does not unpack to {pin['archive_root']}")
        tar.extractall(args.output, filter='data')
    print(destination)
    return 0


if __name__ == '__main__':
    sys.exit(main())
