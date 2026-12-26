#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Fetch and verify the Gentoo base pinned in images/base.json.

    scripts/fetch-base.py [--cache DIR] [PROFILE...]

For each profile (default: all), the arm64 stage3 the profile starts
from, and once the Gentoo repository snapshot. Every file is checked twice:
against the SHA-512 pinned in images/base.json, and against Gentoo's own
signature, made by the release key fingerprints pinned there
(keys/gentoo-release.asc holds the public keys). The stage3's signed
DIGESTS file must name the same SHA-512 as the pin. Nothing is extracted.

Prints a JSON object naming the verified files.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
PROFILES = ('gentoo-minimal',)


class VerificationError(Exception):
    pass


def sha512(path):
    with open(path, 'rb') as stream:
        return hashlib.file_digest(stream, 'sha512').hexdigest()


def digests_sha512(text, filename):
    """The SHA-512 a stage3 DIGESTS file gives for filename."""
    lines = text.splitlines()
    for index, line in enumerate(lines):
        if line.strip() == '# SHA512 HASH':
            for candidate in lines[index + 1:index + 3]:
                fields = candidate.split()
                if len(fields) == 2 and fields[1] == filename and re.fullmatch(r'[0-9a-f]{128}', fields[0]):
                    return fields[0]
    raise VerificationError(f'DIGESTS names no SHA-512 for {filename}')


def signed_by(status, fingerprint):
    """Whether gpgv's --status-fd output holds a good signature by the primary key fingerprint."""
    good = any(line.startswith('[GNUPG:] GOODSIG ') for line in status.splitlines())
    for line in status.splitlines():
        fields = line.split()
        # VALIDSIG <signing key> <date> <time> <expire> <version> <reserved>
        #          <pubkey algo> <hash algo> <sig class> <primary key>
        if fields[:2] == ['[GNUPG:]', 'VALIDSIG'] and fields[-1].upper() == fingerprint.upper():
            return good
    return False


def verify_signature(keyring, fingerprint, signature, data=None):
    command = ['gpgv', '--status-fd', '1', '--keyring', str(keyring), str(signature)]
    if data is not None:
        command.append(str(data))
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if result.returncode != 0 or not signed_by(result.stdout, fingerprint):
        raise VerificationError(f'{signature} is not signed by {fingerprint}:\n{result.stderr.strip()}')


def download(url, destination, attempts=4):
    """Download url to destination, unless it is already there."""
    if destination.exists():
        return destination
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_name(destination.name + '.part')
    for attempt in range(1, attempts + 1):
        try:
            request = urllib.request.Request(url, headers={'User-Agent': 'gentoo-aurora-fetch-base'})
            with urllib.request.urlopen(request, timeout=120) as response, partial.open('wb') as stream:
                shutil.copyfileobj(response, stream, 1 << 20)
            os.replace(partial, destination)
            return destination
        except OSError as error:
            partial.unlink(missing_ok=True)
            if attempt == attempts:
                raise VerificationError(f'{url}: {error}') from error
            time.sleep(10 * attempt)
    return destination


def keyring(base, workdir):
    """A gpgv keyring of the pinned release key file."""
    armored = ROOT / base['release_key']
    binary = Path(workdir) / 'gentoo-release.gpg'
    subprocess.run(['gpg', '--batch', '--yes', '--dearmor', '--output', str(binary), str(armored)], check=True)
    return binary


def fetch_stage3(base, profile, cache, ring):
    stage3 = base['stage3']
    variant = stage3['variants'][stage3['profiles'][profile]]
    url = f"{stage3['base_url']}/{stage3['release']}/{variant['file']}"
    archive = download(url, cache / variant['file'])
    digests = download(url + '.DIGESTS', cache / (variant['file'] + '.DIGESTS'))
    verify_signature(ring, base['release_key_fingerprints']['stage3'], digests)
    signed = digests_sha512(digests.read_text(), variant['file'])
    if signed != variant['sha512']:
        raise VerificationError(f"{variant['file']}: signed DIGESTS name {signed}, images/base.json pins {variant['sha512']}")
    actual = sha512(archive)
    if actual != variant['sha512']:
        archive.unlink()
        raise VerificationError(f"{variant['file']}: SHA-512 {actual}, pinned {variant['sha512']}")
    return archive


def fetch_snapshot(base, cache, ring):
    snapshot = base['snapshot']
    name = snapshot['url'].rsplit('/', 1)[1]
    archive = download(snapshot['url'], cache / name)
    signature = download(snapshot['url'] + '.gpgsig', cache / (name + '.gpgsig'))
    verify_signature(ring, base['release_key_fingerprints']['snapshot'], signature, archive)
    actual = sha512(archive)
    if actual != snapshot['sha512']:
        archive.unlink()
        raise VerificationError(f"{name}: SHA-512 {actual}, pinned {snapshot['sha512']}")
    return archive


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--cache', type=Path, default=ROOT / 'cache/base')
    parser.add_argument('profiles', nargs='*', metavar='PROFILE')
    args = parser.parse_args(argv)
    unknown = sorted(set(args.profiles) - set(PROFILES))
    if unknown:
        parser.error(f"unknown profile {', '.join(unknown)}; choose from {', '.join(PROFILES)}")
    args.profiles = args.profiles or list(PROFILES)
    base = json.loads((ROOT / 'images/base.json').read_text())
    with tempfile.TemporaryDirectory() as workdir:
        ring = keyring(base, workdir)
        try:
            result = {'stage3': {}, 'snapshot': str(fetch_snapshot(base, args.cache, ring))}
            for profile in args.profiles:
                result['stage3'][profile] = str(fetch_stage3(base, profile, args.cache, ring))
        except VerificationError as error:
            print(f'fetch-base: {error}', file=sys.stderr)
            return 1
    print(json.dumps(result, indent=2))
    return 0


if __name__ == '__main__':
    sys.exit(main())
