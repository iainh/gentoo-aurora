#!/bin/bash
# SPDX-License-Identifier: MIT
#
# Prepare a Gentoo root beside a running Aurora ALARM install on an Apple
# Silicon Mac, ready to chroot into.
#
#   sudo ./install-from-alarm.sh [/path/to/aurora-overlay]
#
# It creates the btrfs subvolume "gentoo" next to ALARM's "root", unpacks a
# verified stage3 (arm64 desktop systemd, merged-usr) into it, writes its
# fstab (sharing ALARM's /boot and ESP), copies the Portage configuration,
# clones the aurora overlay, and mounts everything under /mnt/gentoo.
#
# The overlay is cloned from GitHub, or from a local git checkout if one is
# given; either way its origin is GitHub, so Portage keeps it synced.
#
# It changes nothing that boots: the ESP, /boot and ALARM's root are only
# mounted. Run gentoo-setup.sh inside the chroot next.
set -euo pipefail

TARGET=/mnt/gentoo
TOP=/mnt/aurora-top
SUBVOL=${GENTOO_SUBVOL:-gentoo}
STAGE3_FLAVOUR=desktop-systemd
MIRROR=${GENTOO_MIRROR:-https://distfiles.gentoo.org}
AUTOBUILDS="$MIRROR/releases/arm64/autobuilds"
HERE=$(cd "$(dirname "$0")/.." && pwd)
OVERLAY_URL=https://github.com/iainh/aurora-overlay.git

die() { echo "install-from-alarm: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

overlay=${1:-$OVERLAY_URL}
if [[ $overlay != "$OVERLAY_URL" ]]; then
    [[ -d $overlay/.git && -f $overlay/profiles/repo_name ]] ||
        die "usage: $0 [/path/to/aurora-overlay git checkout]"
    [[ $(<"$overlay/profiles/repo_name") == aurora ]] || die "$overlay is not the aurora overlay"
fi
[[ $EUID == 0 ]] || die "run as root"
[[ $(uname -m) == aarch64 ]] || die "run on the Mac, under Aurora ALARM"
grep -aq 'apple,' /proc/device-tree/compatible 2>/dev/null || die "this is not an Apple Silicon Mac"
for tool in btrfs findmnt gpg curl tar xz git; do
    command -v "$tool" >/dev/null || die "missing $tool (pacman -S --needed btrfs-progs gnupg curl tar xz git)"
done

step "Checking ALARM's layout"
root_src=$(findmnt -nro SOURCE /)
root_dev=${root_src%%\[*}
[[ $(findmnt -nro FSTYPE /) == btrfs ]] || die "/ is not btrfs"
[[ $(findmnt -nro FSTYPE /boot) == ext4 ]] || die "/boot is not ALARM's ext4 boot partition"
[[ $(findmnt -nro FSTYPE /boot/efi) == vfat ]] || die "/boot/efi is not the ESP"
root_uuid=$(findmnt -nro UUID /)
boot_uuid=$(findmnt -nro UUID /boot)
efi_uuid=$(findmnt -nro UUID /boot/efi)
model=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo unknown)
echo "Mac:   $model"
echo "root:  $root_dev (btrfs $root_uuid)"
echo "boot:  $(findmnt -nro SOURCE /boot) (ext4 $boot_uuid)"
echo "ESP:   $(findmnt -nro SOURCE /boot/efi) (vfat $efi_uuid)"
if [[ $root_dev == /dev/mapper/* ]]; then
    echo "note: the root is LUKS-encrypted; gentoo-setup.sh sets Gentoo's initramfs up to unlock it"
fi

step "Creating btrfs subvolume '$SUBVOL'"
mkdir -p "$TOP"
mountpoint -q "$TOP" || mount -o subvolid=5 "$root_dev" "$TOP"
if [[ -e $TOP/$SUBVOL ]]; then
    [[ -n ${RESUME:-} ]] || die "$TOP/$SUBVOL exists; set RESUME=1 to reuse it"
else
    btrfs subvolume create "$TOP/$SUBVOL"
fi

step "Fetching and verifying the stage3"
work=/var/tmp/gentoo-stage3
mkdir -p "$work"
latest=$(curl -fsSL "$AUTOBUILDS/latest-stage3-arm64-$STAGE3_FLAVOUR.txt" |
    awk '/^[0-9].*\.tar\.xz /{print $1; exit}')
[[ -n $latest ]] || die "cannot find the latest stage3-arm64-$STAGE3_FLAVOUR"
tarball=$work/${latest##*/}
[[ -s $tarball ]] || curl -fL --retry 3 -o "$tarball" "$AUTOBUILDS/$latest"
curl -fsSL -o "$tarball.asc" "$AUTOBUILDS/$latest.asc"
export GNUPGHOME=$work/gnupg
install -d -m 700 "$GNUPGHOME"
gpg --quiet --auto-key-locate=clear,nodefault,wkd --locate-keys releng@gentoo.org
gpg --verify "$tarball.asc" "$tarball" || die "stage3 signature did not verify"

if [[ -z $(ls -A "$TOP/$SUBVOL") ]]; then
    step "Unpacking $(basename "$tarball")"
    tar xpf "$tarball" --xattrs-include='*.*' --numeric-owner -C "$TOP/$SUBVOL"
fi
[[ -L $TOP/$SUBVOL/lib ]] || die "the stage3 is not merged-usr; update-m1n1 needs /usr/lib/modules"

step "Mounting the Gentoo root at $TARGET"
mkdir -p "$TARGET"
mountpoint -q "$TARGET" || mount -o "subvol=$SUBVOL,compress=zstd:1" "$root_dev" "$TARGET"
mkdir -p "$TARGET/boot"
mountpoint -q "$TARGET/boot" || mount "UUID=$boot_uuid" "$TARGET/boot"
mkdir -p "$TARGET/boot/efi"
mountpoint -q "$TARGET/boot/efi" || mount "UUID=$efi_uuid" "$TARGET/boot/efi"
for fs in proc sys dev run; do
    mountpoint -q "$TARGET/$fs" || mount --rbind "/$fs" "$TARGET/$fs"
    mount --make-rslave "$TARGET/$fs"
done

step "Writing fstab and Portage configuration"
cat > "$TARGET/etc/fstab" <<EOF
# Gentoo beside Aurora ALARM: its own btrfs subvolume, ALARM's /boot and ESP.
UUID=$root_uuid  /          btrfs  subvol=$SUBVOL,compress=zstd:1  0 0
UUID=$boot_uuid  /boot      ext4   defaults                        0 2
UUID=$efi_uuid   /boot/efi  vfat   umask=0077                      0 2
EOF
cp -L /etc/resolv.conf "$TARGET/etc/resolv.conf"

portage=$TARGET/etc/portage
for dir in package.mask package.accept_keywords package.use package.license repos.conf; do
    mkdir -p "$portage/$dir"
    cp "$HERE/portage/$dir/"* "$portage/$dir/"
done
cp -r "$HERE/portage/patches" "$portage/"
install -Dm644 -t "$TARGET/etc/fonts/conf.d" "$HERE"/fonts/*.conf
grep -q 'aurora (gentoo-aurora)' "$portage/make.conf" || {
    printf '\n# aurora (gentoo-aurora)\n'
    cat "$HERE/portage/make.conf.aurora"
} >> "$portage/make.conf"

mkdir -p "$TARGET/var/db/repos"
rm -rf "$TARGET/var/db/repos/aurora"
git clone "$overlay" "$TARGET/var/db/repos/aurora"
git -C "$TARGET/var/db/repos/aurora" remote set-url origin "$OVERLAY_URL"

install -Dm755 "$HERE/scripts/gentoo-setup.sh" "$TARGET/root/gentoo-setup.sh"
printf 'ROOT_UUID=%s\nBOOT_UUID=%s\nEFI_UUID=%s\nSUBVOL=%s\n' \
    "$root_uuid" "$boot_uuid" "$efi_uuid" "$SUBVOL" > "$TARGET/root/aurora-layout"

step "Ready"
cat <<EOF
Enter the Gentoo root and run the setup script:

    chroot $TARGET /bin/bash
    /root/gentoo-setup.sh

Nothing that boots has changed yet. To undo, unmount $TARGET and delete the
subvolume: btrfs subvolume delete $TOP/$SUBVOL
EOF
