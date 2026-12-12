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
autobuilds=https://distfiles.gentoo.org/releases/arm64/autobuilds
step() { printf '\n==> %s\n' "$*"; }

[[ $EUID == 0 ]] || { echo "run as root" >&2; exit 1; }
[[ -b $disk ]] || { echo "$disk is not a block device" >&2; exit 1; }
[[ $(<"$overlay/profiles/repo_name") == aurora ]] || { echo "$overlay is not the aurora overlay" >&2; exit 1; }

if [[ -z ${RESUME:-} ]]; then
    [[ -z $(lsblk -nro FSTYPE "$disk" | tr -d '[:space:]') ]] ||
        { echo "$disk already holds filesystems; set RESUME=1 to reuse it" >&2; exit 1; }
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
mkdir -p "$target"
mountpoint -q "$target" || mount "${disk}2" "$target"

if [[ ! -e $target/etc/gentoo-release ]]; then
    step "Fetching and verifying the stage3"
    work=/var/tmp/stage3
    mkdir -p "$work"
    latest=$(curl -fsSL "$autobuilds/latest-stage3-arm64-desktop-systemd.txt" |
        awk '/^[0-9].*\.tar\.xz /{print $1; exit}')
    tarball=$work/${latest##*/}
    [[ -s $tarball ]] || curl -fL --retry 3 -o "$tarball" "$autobuilds/$latest"
    curl -fsSL -o "$tarball.asc" "$autobuilds/$latest.asc"
    export GNUPGHOME=$work/gnupg
    install -d -m 700 "$GNUPGHOME"
    gpg --quiet --auto-key-locate=clear,nodefault,wkd --locate-keys releng@gentoo.org
    gpg --verify "$tarball.asc" "$tarball"
    step "Unpacking $(basename "$tarball")"
    tar xpf "$tarball" --xattrs-include='*.*' --numeric-owner -C "$target"
fi

mkdir -p "$target/boot/efi"
mountpoint -q "$target/boot/efi" || mount "${disk}1" "$target/boot/efi"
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
} >> "$portage/make.conf"

# The overlay is synced from the host checkout by sync-overlay.sh; copy it once here.
rm -rf "$target/var/db/repos/aurora"
mkdir -p "$target/var/db/repos"
cp -a "$overlay" "$target/var/db/repos/aurora"
rm -rf "$target/var/db/repos/aurora/.git"

step "Ready: chroot $target /bin/bash"
