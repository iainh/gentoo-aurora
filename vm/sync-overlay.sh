#!/bin/bash
# SPDX-License-Identifier: MIT
#
# Run as root in the build VM: copy the host's overlay checkout and Portage
# configuration into the Gentoo chroot again after editing them on the host.
#
#   sudo ./sync-overlay.sh /path/to/aurora-overlay /path/to/gentoo-aurora
set -euo pipefail

overlay=${1:?usage: $0 OVERLAY GENTOO_AURORA}
tooling=${2:?usage: $0 OVERLAY GENTOO_AURORA}
target=${TARGET:-/mnt/gentoo}

[[ $EUID == 0 ]] || { echo "run as root" >&2; exit 1; }
[[ -d $target/var/db/repos ]] || { echo "$target is not a prepared Gentoo root" >&2; exit 1; }

rsync -a --delete --exclude=.git "$overlay/" "$target/var/db/repos/aurora/"

portage=$target/etc/portage
for dir in package.mask package.accept_keywords package.use package.license repos.conf; do
    mkdir -p "$portage/$dir"
    cp "$tooling/portage/$dir/"* "$portage/$dir/"
done
cp -r "$tooling/portage/patches" "$portage/"
install -Dm644 -t "$target/etc/fonts/conf.d" "$tooling"/fonts/*.conf
# The overlay comes from the host checkout, not from git.
sed -i 's/^auto-sync = yes$/auto-sync = no/' "$portage/repos.conf/aurora.conf"

# Rewrite the block this tooling appended to make.conf.
sed -i '/^# aurora (gentoo-aurora)$/,$d' "$portage/make.conf"
{
    printf '# aurora (gentoo-aurora)\n'
    cat "$tooling/portage/make.conf.aurora"
    cat "$tooling/vm/make.conf.vm"
} >> "$portage/make.conf"
echo "synced overlay and Portage configuration into $target"
