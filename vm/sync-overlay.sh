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
conf=$portage/make.conf
if grep -qx '# end aurora (gentoo-aurora)' "$conf"; then
    sed -i '/^# aurora (gentoo-aurora)$/,/^# end aurora (gentoo-aurora)$/d' "$conf"
elif grep -qx '# aurora (gentoo-aurora)' "$conf"; then
    # Blocks from before the end marker ran to the end of the file, with any
    # settings added after them.
    cp -p "$conf" "$conf.before-sync"
    sed -i '/^# aurora (gentoo-aurora)$/,$d' "$conf"
    echo "Copy back settings you added after the aurora block from $conf.before-sync"
fi
{
    printf '# aurora (gentoo-aurora)\n'
    cat "$tooling/portage/make.conf.aurora"
    cat "$tooling/vm/make.conf.vm"
    printf '# end aurora (gentoo-aurora)\n'
} >> "$conf"
echo "synced overlay and Portage configuration into $target"
