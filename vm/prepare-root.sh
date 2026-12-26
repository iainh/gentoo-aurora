#!/bin/bash
# SPDX-License-Identifier: MIT
#
# Run as root inside the Ubuntu build VM (see vm/README.md). Formats the
# attached Gentoo disk, unpacks a verified stage3 onto it, copies the overlay
# and the Portage configuration, and mounts it as a chroot at /mnt/gentoo.
#
#   sudo ./prepare-root.sh /dev/vdb /path/to/aurora-overlay /path/to/gentoo-aurora
#
# The disk gets a small ESP and an ext4 root, so it can later boot on its own
# as a tart VM. RESUME=1 skips formatting and unpacking when the disk is
# already prepared.
set -euo pipefail

disk=${1:?usage: $0 DISK OVERLAY GENTOO_AURORA}
overlay=${2:?usage: $0 DISK OVERLAY GENTOO_AURORA}
tooling=${3:?usage: $0 DISK OVERLAY GENTOO_AURORA}
target=/mnt/gentoo
step() { printf '\n==> %s\n' "$*"; }
die() { echo "prepare-root: $*" >&2; exit 1; }

# mount_at DIR PARTITION: mount it there, or accept only it being there.
mount_at() {
    mkdir -p "$1"
    mountpoint -q "$1" || mount "$2" "$1"
    [[ $(findmnt -nro SOURCE,FSROOT --mountpoint "$1") == "$2 /" ]] ||
        die "$1 is mounted from somewhere else than $2; unmount it first"
}

[[ $EUID == 0 ]] || { echo "run as root" >&2; exit 1; }
[[ -b $disk ]] || { echo "$disk is not a block device" >&2; exit 1; }
[[ $(<"$overlay/profiles/repo_name") == aurora ]] || { echo "$overlay is not the aurora overlay" >&2; exit 1; }

if [[ -z ${RESUME:-} ]]; then
    # Only a blank whole disk that nothing uses.
    types=$(lsblk -nro TYPE "$disk") || die "cannot examine $disk"
    [[ $types == disk ]] || die "$disk is not a whole disk without partitions; set RESUME=1 to reuse a prepared one"
    signatures=$(wipefs --no-act --noheadings "$disk") || die "cannot examine $disk"
    [[ -z $signatures ]] || die "$disk holds data: $signatures"
    holders=("/sys/class/block/${disk##*/}/holders/"*)
    [[ ! -e ${holders[0]} ]] || die "$disk is in use by ${holders[0]##*/}"
    [[ -z $(lsblk -nro MOUNTPOINTS "$disk") ]] || die "$disk is mounted"
    cmp -s -n 1048576 "$disk" /dev/zero || die "$disk does not start blank; wipe it first if nothing on it matters"
    step "Partitioning $disk"
    sfdisk "$disk" <<EOF
label: gpt
size=512MiB, type=uefi, name=esp
type=linux, name=gentoo
EOF
    udevadm settle
    mkfs.vfat -F32 -n GENTOO_EFI "${disk}1"
    mkfs.ext4 -F -L gentoo "${disk}2"
fi

step "Mounting at $target"
[[ $(blkid -s LABEL -o value "${disk}2") == gentoo && $(blkid -s LABEL -o value "${disk}1") == GENTOO_EFI ]] ||
    die "$disk was not prepared by this script"
mount_at "$target" "${disk}2"

if [[ ! -e $target/.gentoo-aurora && ! -e $target/var/db/repos/aurora ]]; then
    step "Fetching and verifying the stage3"
    work=$(mktemp -d /var/tmp/gentoo-stage3.XXXXXX)
    trap 'rm -rf "$work"' EXIT
    tarball=$("$tooling/scripts/fetch-stage3" desktop-systemd "$work")
    step "Unpacking $(basename "$tarball")"
    tar xpf "$tarball" --xattrs-include='*.*' --numeric-owner -C "$target"
    echo unpacked > "$target/.gentoo-aurora"
    rm -rf "$work"
    trap - EXIT
fi

mount_at "$target/boot/efi" "${disk}1"
for fs in proc sys dev run; do
    mountpoint -q "$target/$fs" || { mount --rbind "/$fs" "$target/$fs"; mount --make-rslave "$target/$fs"; }
done

step "Writing configuration"
cp -L /etc/resolv.conf "$target/etc/resolv.conf"
cat > "$target/etc/fstab" <<EOF
LABEL=gentoo      /          ext4  defaults    0 1
LABEL=GENTOO_EFI  /boot/efi  vfat  umask=0077  0 2
EOF
portage=$target/etc/portage
for dir in package.mask package.accept_keywords package.use package.license repos.conf; do
    mkdir -p "$portage/$dir"
    cp "$tooling/portage/$dir/"* "$portage/$dir/"
done
cp -r "$tooling/portage/patches" "$portage/"
install -Dm644 -t "$target/etc/fonts/conf.d" "$tooling"/fonts/*.conf
# The overlay comes from the host checkout (sync-overlay.sh), not from git.
sed -i 's/^auto-sync = yes$/auto-sync = no/' "$portage/repos.conf/aurora.conf"
grep -q 'aurora (gentoo-aurora)' "$portage/make.conf" || {
    printf '\n# aurora (gentoo-aurora)\n'
    cat "$tooling/portage/make.conf.aurora"
    cat "$tooling/vm/make.conf.vm"
    printf '# end aurora (gentoo-aurora)\n'
} >> "$portage/make.conf"

# The overlay is synced from the host checkout by sync-overlay.sh; copy it once here.
rm -rf "$target/var/db/repos/aurora"
mkdir -p "$target/var/db/repos"
cp -a "$overlay" "$target/var/db/repos/aurora"
rm -rf "$target/var/db/repos/aurora/.git"

step "Ready: chroot $target /bin/bash"
