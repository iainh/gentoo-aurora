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
HERE=$(cd "$(dirname "$0")/.." && pwd)
OVERLAY_URL=https://github.com/iainh/aurora-overlay.git

die() { echo "install-from-alarm: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

# mount_at DIR UUID FSROOT MOUNT_ARGUMENTS...: mount DIR, or accept what is
# mounted there only if it is that file system and subvolume.
mount_at() {
    local dir=$1 want="$2 $3"
    shift 3
    mkdir -p "$dir"
    mountpoint -q "$dir" || mount "$@" "$dir"
    [[ $(findmnt -nro UUID,FSROOT --mountpoint "$dir") == "$want" ]] ||
        die "$dir is mounted from somewhere else (expected: $want); unmount it first"
}

overlay=${1:-$OVERLAY_URL}
if [[ $overlay != "$OVERLAY_URL" ]]; then
    [[ -d $overlay/.git && -f $overlay/profiles/repo_name ]] ||
        die "usage: $0 [/path/to/aurora-overlay git checkout]"
    [[ $(<"$overlay/profiles/repo_name") == aurora ]] || die "$overlay is not the aurora overlay"
fi
[[ $SUBVOL =~ ^[A-Za-z0-9._-]+$ && $SUBVOL != .* ]] || die "GENTOO_SUBVOL must be a plain name"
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
[[ $(findmnt -nro FSROOT /) != "/$SUBVOL" ]] || die "this system is running from '$SUBVOL'"
mount_at "$TOP" "$root_uuid" / -o subvolid=5 "$root_dev"
# Says that this script made the subvolume, and whether the stage3 is
# unpacked. Roots from before it existed have root/aurora-layout instead.
marker=$TOP/$SUBVOL/.gentoo-aurora
if [[ -e $TOP/$SUBVOL ]]; then
    [[ -n ${RESUME:-} ]] || die "$TOP/$SUBVOL exists; set RESUME=1 to reuse it"
    if [[ ! -e $marker ]]; then
        grep -qx "SUBVOL=$SUBVOL" "$TOP/$SUBVOL/root/aurora-layout" 2>/dev/null ||
            die "$TOP/$SUBVOL was not made by this script; choose another name with GENTOO_SUBVOL"
        echo unpacked > "$marker"
    fi
else
    btrfs subvolume create "$TOP/$SUBVOL"
    echo empty > "$marker"
fi

if [[ $(<"$marker") != unpacked ]]; then
    step "Fetching and verifying the stage3"
    work=$(mktemp -d /var/tmp/gentoo-stage3.XXXXXX)
    trap 'rm -rf "$work"' EXIT
    tarball=$("$HERE/scripts/fetch-stage3" "$STAGE3_FLAVOUR" "$work")
    step "Unpacking $(basename "$tarball")"
    tar xpf "$tarball" --xattrs-include='*.*' --numeric-owner -C "$TOP/$SUBVOL"
    echo unpacked > "$marker"
    rm -rf "$work"
    trap - EXIT
fi
[[ -L $TOP/$SUBVOL/lib ]] || die "the stage3 is not merged-usr; update-m1n1 needs /usr/lib/modules"

step "Mounting the Gentoo root at $TARGET"
mount_at "$TARGET" "$root_uuid" "/$SUBVOL" -o "subvol=$SUBVOL,compress=zstd:1" "$root_dev"
mount_at "$TARGET/boot" "$boot_uuid" / "UUID=$boot_uuid"
mount_at "$TARGET/boot/efi" "$efi_uuid" / "UUID=$efi_uuid"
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
