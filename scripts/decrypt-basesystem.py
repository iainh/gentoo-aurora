#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Write a decrypted BaseSystem image from Apple's restore image, for
`aurora-upgrade --basesystem`.

    decrypt-basesystem.py ASAHI_FIRMWARE_DIR IPSW_URL MEMBER OUTPUT

Since macOS 27.2 the restore image ships BaseSystem encrypted (MEMBER is
the `.dmg.aea` that aurora-stub names when it refuses). aurora-installer's
asahi_firmware/aea_ro.py fetches the archive key from Apple's key service
and authenticates every segment it returns; this writes them all to OUTPUT.
Run it with `python3 -I`. It needs python's cryptography module and liblzfse.
"""
import os
import sys

if len(sys.argv) != 5:
    sys.exit(__doc__.strip())
sys.path.insert(0, sys.argv[1])
import aea_ro  # noqa: E402

url, member, out = sys.argv[2:5]
archive, _, _ = aea_ro.open_member(url, member)
total = archive.size
chunk = 64 << 20
tmp = out + ".part"
with open(tmp, "wb") as f:
    off = 0
    while off < total:
        n = min(chunk, total - off)
        f.write(archive.pread(n, off))
        off += n
        print(f"{off >> 20}/{total >> 20} MiB", flush=True)
    f.flush()
    os.fsync(f.fileno())

# aurora-stub checks for a UDIF image, which ends in a 512-byte koly trailer.
with open(tmp, "rb") as f:
    f.seek(-512, os.SEEK_END)
    if f.read(4) != b"koly":
        sys.exit("the decoded image has no UDIF trailer")
os.replace(tmp, out)
print(f"wrote {out}")
