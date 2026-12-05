#!/bin/bash
# SPDX-License-Identifier: MIT
#
# Run inside the Gentoo chroot in the build VM: bring the stage3 up to the
# ~arm64 tree and build every package in the aurora overlay as a binary
# package (PKGDIR, /var/cache/binpkgs) for the Mac.
#
#   /root/build-all.sh            log: /var/log/aurora-build.log
#
# --keep-going carries on past a failing package; the summary at the end of
# the log lists what failed, with each build log under /var/tmp/portage.
set -uo pipefail
source /etc/profile

targets=(
    sys-apps/aurora-meta
    sys-apps/aurora-xart
    sys-auth/aurora-fido
)

emerge --update --deep --newuse --with-bdeps=y --backtrack=100 \
    --keep-going=y --color=n --quiet-build=y \
    @world "${targets[@]}"
status=$?

echo "=== emerge exit status: $status"
echo "=== installed from ::aurora:"
grep -lx aurora /var/db/pkg/*/*/repository | sed 's|/var/db/pkg/||; s|/repository||' | sort
echo "=== overlay packages not installed:"
for dir in /var/db/repos/aurora/*/*/; do
    pkg=${dir#/var/db/repos/aurora/}; pkg=${pkg%/}
    compgen -G "/var/db/pkg/${pkg%/*}/${pkg#*/}-[0-9]*" >/dev/null || echo "$pkg"
done
exit "$status"
