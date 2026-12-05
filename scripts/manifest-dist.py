#!/usr/bin/env python3
"""Write DIST entries into an ebuild directory's Manifest from local distfiles.

For use where Portage is not available (for example on macOS). On a Gentoo
host, `pkgdev manifest` or `ebuild <file>.ebuild manifest` does the same from
SRC_URI and should be preferred.

    manifest-dist.py PACKAGE_DIR DISTFILE...

Existing DIST lines for other files are kept, so entries copied from ::gentoo
(such as a crate tarball) survive. Entries are sorted by file name.
"""
import hashlib
import sys
from pathlib import Path


def entry(path: Path) -> str:
    blake2b, sha512 = hashlib.blake2b(), hashlib.sha512()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1 << 20), b''):
            blake2b.update(block)
            sha512.update(block)
    return (f'DIST {path.name} {path.stat().st_size} '
            f'BLAKE2B {blake2b.hexdigest()} SHA512 {sha512.hexdigest()}')


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    manifest = Path(argv[1]) / 'Manifest'
    lines = {}
    if manifest.exists():
        for line in manifest.read_text().splitlines():
            fields = line.split()
            if len(fields) > 1:
                lines[fields[1]] = line
    for name in argv[2:]:
        path = Path(name)
        if not path.is_file():
            print(f'manifest-dist: no such distfile: {path}', file=sys.stderr)
            return 1
        lines[path.name] = entry(path)
    manifest.write_text(''.join(lines[name] + '\n' for name in sorted(lines)))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
