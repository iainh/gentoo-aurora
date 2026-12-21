#!/bin/bash
# SPDX-License-Identifier: MIT
#
# Inside the Gentoo chroot that install-from-alarm.sh prepared:
#
#   /root/gentoo-setup.sh                 build and install the system
#   /root/gentoo-setup.sh --take-over-boot  make Gentoo's GRUB the boot loader
#
# The first run never touches the ESP: update-m1n1 stays disabled
# (M1N1_UPDATE_DISABLED=1), because Gentoo's kernel uses the same Aurora pin
# as ALARM's and ALARM's Stage 2 already carries its device trees.
#
# --take-over-boot keeps ALARM's boot loader (Limine) as EFI/aurora-alarm and
# chainloads it from a GRUB entry, installs Gentoo's GRUB as the removable
# EFI/BOOT/BOOTAA64.EFI that U-Boot starts, and confines GRUB's lookups to
# the startup disk.
set -euo pipefail

die() { echo "gentoo-setup: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

[[ $EUID == 0 ]] || die "run as root"
[[ -f /root/aurora-layout ]] || die "run inside the chroot install-from-alarm.sh prepared"
# shellcheck disable=SC1091
. /root/aurora-layout
mountpoint -q /boot/efi || die "/boot/efi (the ESP) is not mounted"

# Print rd.luks.name=<LUKS UUID>=<name> when / is on a LUKS volume, as when
# the Aurora installer encrypted the disk. ALARM's initramfs takes the volume
# from its crypttab.initramfs; Gentoo's dracut initramfs needs it on the
# command line, under the same /dev/mapper name grub-mkconfig puts in root=.
luks_option() {
    local src dm slaves
    src=$(findmnt -nro SOURCE /)
    src=${src%%\[*}
    [[ $src == /dev/mapper/* ]] || return 0
    dm=$(basename "$(readlink -f "$src")")
    [[ $(<"/sys/block/$dm/dm/uuid") == CRYPT-LUKS* ]] || die "$src is not a LUKS volume"
    slaves=("/sys/block/$dm/slaves/"*)
    [[ ${#slaves[@]} == 1 && -e ${slaves[0]} ]] || die "cannot tell the device under $src"
    printf 'rd.luks.name=%s=%s\n' "$(blkid -s UUID -o value "/dev/${slaves[0]##*/}")" "${src#/dev/mapper/}"
}

# Which driver gets the M3-and-later GPU: drm_aurora by default, the older
# aurora (drm/asahi) driver in the fallback entry.
GPU_DRM_AURORA="drm_aurora.g15_plus_support=1 aurora.g15_plus_support=0"
GPU_AURORA="drm_aurora.g15_plus_support=0 aurora.g15_plus_support=1"

# GRUB's settings and, on an encrypted disk, what the initramfs needs to
# unlock it. Safe to run again: it replaces its own block in /etc/default/grub
# and its fallback entry.
configure_boot() {
    local grub=/etc/default/grub luks
    step "Configuring GRUB"
    emerge --noreplace sys-boot/grub
    luks=$(luks_option)

    if grep -qx '# end aurora (gentoo-setup)' "$grub"; then
        sed -i '/^# aurora (gentoo-setup)$/,/^# end aurora (gentoo-setup)$/d' "$grub"
    else
        # Earlier versions wrote the marker and one GRUB_CMDLINE_LINUX line.
        sed -i '/^# aurora (gentoo-setup)$/{N;d}' "$grub"
    fi
    cat >> "$grub" <<EOF
# aurora (gentoo-setup)
# grub-mkconfig adds rootflags=subvol=$SUBVOL itself. quiet, loglevel=3 and
# logo.nologo hide the kernel's messages and boot logos; splash shows Plymouth.
# The g15_plus_support options give the GPU to drm_aurora rather than the
# older aurora driver; 42_aurora_gpu_fallback swaps them back.
GRUB_CMDLINE_LINUX="$GPU_DRM_AURORA user4k=on console=tty0 quiet splash loglevel=3 rd.udev.log_level=3 logo.nologo${luks:+ $luks}"
# Show the menu for 5 seconds so the GPU fallback entry can be picked. GRUB
# cannot save its environment on this Mac, so a grub-reboot entry that fails
# is retried on every boot: test entries from the menu instead. Where the
# keyboard does not work in GRUB, the menu just times out to the default.
GRUB_DEFAULT=saved
GRUB_TIMEOUT=5
GRUB_TIMEOUT_STYLE=menu
# ALARM's /boot/vmlinuz-linux-aurora sorts ahead of Gentoo's kernels, and
# grub-mkconfig gives it no initramfs: make the newest Gentoo kernel the
# first entry.
GRUB_TOP_LEVEL=\$(ls -1 /boot/kernel-*-aurora-dist 2>/dev/null | sort -V | tail -n 1)
# end aurora (gentoo-setup)
EOF

    # The newest kernel with the older GPU driver, for when drm_aurora does
    # not come up. grub-mkconfig exports the UUIDs and the command line. The
    # kernel is gzip-compressed, so the entry needs gzio like 10_linux's.
    cat > /etc/grub.d/42_aurora_gpu_fallback <<'EOF'
#!/bin/sh
# Written by gentoo-setup.sh (configure_boot).
k=$(ls -1 /boot/kernel-*-aurora-dist 2>/dev/null | sort -V | tail -n 1)
[ -n "$k" ] && [ -n "$GRUB_DEVICE_BOOT_UUID" ] && [ -n "$GRUB_DEVICE_UUID" ] || exit 0
v=${k#/boot/kernel-}
boot=$(grub-mkrelpath /boot)
args=$(printf '%s\n' "$GRUB_CMDLINE_LINUX" | sed 's/@GPU_DRM_AURORA@/@GPU_AURORA@/')
cat <<MENU
menuentry 'Gentoo with the aurora GPU driver (fallback)' --id aurora-gpu-fallback {
	load_video
	insmod gzio
	search --no-floppy --fs-uuid --set=root $GRUB_DEVICE_BOOT_UUID
	linux $boot/kernel-$v root=UUID=$GRUB_DEVICE_UUID ro rootflags=subvol=@SUBVOL@ $args
	initrd $boot/initramfs-$v.img
}
MENU
EOF
    sed -i -e "s|@GPU_DRM_AURORA@|$GPU_DRM_AURORA|" -e "s|@GPU_AURORA@|$GPU_AURORA|" \
        -e "s|@SUBVOL@|$SUBVOL|" /etc/grub.d/42_aurora_gpu_fallback
    chmod 755 /etc/grub.d/42_aurora_gpu_fallback

    step "Installing the Plymouth boot splash"
    # The initramfs starts on simpledrm and appledrm replaces it a few seconds
    # later, clearing the console and any password prompt on it. Plymouth
    # follows the new display and redraws its prompt there. dracut adds
    # Plymouth to the initramfs when it is installed.
    emerge --noreplace sys-boot/plymouth
    plymouth-set-default-theme spinner

    if [[ -n $luks ]]; then
        step "Preparing the initramfs to unlock ${luks##*=}"
        # dracut unlocks with systemd-cryptsetup (sys-apps/systemd[cryptsetup],
        # set in package.use/aurora).
        emerge --oneshot --update --newuse sys-apps/systemd sys-fs/cryptsetup
        mkdir -p /etc/dracut.conf.d
        echo 'add_dracutmodules+=" systemd-cryptsetup "' > /etc/dracut.conf.d/50-aurora-luks.conf
    fi
}

install_system() {
    step "Syncing ::gentoo"
    emerge-webrsync
    # ::aurora syncs with git.
    emerge --noreplace dev-vcs/git

    step "Checking the profile"
    local profile
    profile=$(eselect profile show | awk 'NR==2{print $1}')
    echo "profile: $profile"
    [[ $profile == */23.0/* && $profile == *systemd* ]] ||
        die "use a 23.0 systemd profile (merged-usr), for example default/linux/arm64/23.0/desktop/systemd"
    [[ -L /lib ]] || die "/lib is not merged into /usr"

    step "Holding update-m1n1 until Gentoo has booted once"
    mkdir -p /etc/default
    if ! grep -q '^M1N1_UPDATE_DISABLED=' /etc/default/update-m1n1 2>/dev/null; then
        printf '# gentoo-setup.sh: remove after the first Gentoo boot\nM1N1_UPDATE_DISABLED=1\n' \
            >> /etc/default/update-m1n1
    fi

    configure_boot

    step "Installing the Aurora boot chain and kernel"
    # installkernel runs grub-mkconfig, which would replace the grub.cfg on the
    # shared /boot that ALARM's GRUB may read. Keep ALARM's until --take-over-boot.
    local alarm_cfg=/boot/grub/grub.cfg
    if [[ -f $alarm_cfg && ! -e $alarm_cfg.alarm ]]; then
        cp -p "$alarm_cfg" "$alarm_cfg.alarm"
    fi
    emerge --noreplace sys-apps/aurora-meta
    if [[ -f $alarm_cfg.alarm ]]; then
        cp -p "$alarm_cfg.alarm" "$alarm_cfg"
    fi

    step "Installing networking"
    emerge --noreplace net-misc/networkmanager
    systemctl enable NetworkManager.service

    step "Suspending to idle"
    # The kernel defaults to deep sleep on the J616s, which still resets the
    # Mac on entry or wake here. Remove this drop-in once deep sleep passes.
    mkdir -p /etc/systemd/sleep.conf.d
    printf '[Sleep]\nMemorySleepMode=s2idle\n' > /etc/systemd/sleep.conf.d/50-aurora-s2idle.conf

    step "Swapping to compressed memory"
    # Fedora's default: a zram device of up to 8 GiB, set up at every boot.
    # Gentoo's zram-generator ships no configuration, so write one.
    emerge --noreplace sys-apps/zram-generator
    printf '[zram0]\nzram-size = min(ram, 8192)\ncompression-algorithm = zstd\n' > /etc/systemd/zram-generator.conf

    step "Setting up the system"
    systemd-machine-id-setup
    systemd-firstboot --prompt-locale --prompt-timezone --prompt-hostname --prompt-root-password ||
        echo "systemd-firstboot: settings already present, kept"
    systemctl preset-all --preset-mode=enable-only
    # Every user's sound server. Not a global preset-all: Gentoo ships no
    # user preset policy, so that would enable every user unit installed.
    systemctl --global enable pipewire.socket pipewire-pulse.socket wireplumber.service

    cat <<EOF

The system is installed. ALARM still owns the boot loader, so the Mac still
boots ALARM. When you are ready to boot Gentoo:

    /root/gentoo-setup.sh --take-over-boot
EOF
}

take_over_boot() {
    local esp=/boot/efi removable=/boot/efi/EFI/BOOT/BOOTAA64.EFI keep=/boot/efi/EFI/aurora-alarm
    [[ -f $removable ]] || die "$removable is missing"
    command -v grub-install >/dev/null || die "sys-boot/grub is not installed (emerge sys-apps/aurora-meta)"

    step "Keeping ALARM's boot loader as EFI/aurora-alarm"
    if [[ ! -e $keep/BOOTAA64.EFI ]]; then
        mkdir -p "$keep"
        cp -p "$removable" "$keep/BOOTAA64.EFI"
    fi
    # aurora-harden-grub turns this ESP lookup into "the partition GRUB started from".
    cat > /etc/grub.d/40_aurora_alarm <<EOF
#!/bin/sh
cat <<'MENU'
menuentry 'Aurora ALARM (its own boot loader)' --id aurora-alarm {
	insmod part_gpt
	insmod fat
	insmod chain
	search --no-floppy --fs-uuid --set=root $EFI_UUID
	chainloader /EFI/aurora-alarm/BOOTAA64.EFI
}
MENU
EOF
    chmod 755 /etc/grub.d/40_aurora_alarm

    step "Installing GRUB as $removable"
    grub-install --target=arm64-efi --efi-directory="$esp" --boot-directory=/boot --removable --no-nvram
    grub-mkconfig -o /boot/grub/grub.cfg
    check_first_entry

    step "Confining GRUB's lookups to the startup disk"
    /usr/lib/aurora/aurora-harden-grub --flavor arch
    if ! grep -q '^AURORA_HARDEN_GRUB=1' /etc/default/update-m1n1; then
        echo 'AURORA_HARDEN_GRUB=1' >> /etc/default/update-m1n1
    fi

    step "Booting Gentoo once, keeping ALARM as the default"
    # The keyboard does not work in GRUB: if Gentoo fails to boot, the next
    # power-on goes back to ALARM by itself.
    grub-set-default aurora-alarm
    grub-reboot 0

    cat <<EOF

Gentoo's GRUB now starts first. The next boot tries Gentoo once; any boot
after that goes to ALARM until you commit. Reboot. Once Gentoo has booted:

  1. Run /root/gentoo-setup.sh --commit-boot, so GRUB boots Gentoo by default.
  2. Remove M1N1_UPDATE_DISABLED=1 from /etc/default/update-m1n1, run
     update-m1n1, and reboot once so aurora-stage2-commit.service commits the
     trial (systemctl status aurora-stage2-commit).
  3. In ALARM, set M1N1_UPDATE_DISABLED=1 in /etc/default/update-m1n1, so
     only Gentoo writes Stage 2.

If Gentoo does not come up, power the Mac off and on: it boots ALARM.
EOF
}

# The first menu entry must be a Gentoo kernel: --take-over-boot and
# --commit-boot boot entry 0.
check_first_entry() {
    local first
    first=$(grep -m1 -E '^[[:space:]]*linux[[:space:]]' /boot/grub/grub.cfg)
    [[ $first == *kernel-*-aurora-dist* ]] ||
        die "GRUB's first entry does not boot a Gentoo kernel: $first"
}

commit_boot() {
    check_first_entry
    grub-set-default 0
    echo "GRUB now boots Gentoo by default. To boot ALARM once: grub-reboot aurora-alarm"
}

# After changing the boot settings: rewrite them, rebuild the initramfs and
# regenerate grub.cfg.
update_boot() {
    configure_boot
    step "Reinstalling the kernel (initramfs and grub.cfg)"
    emerge --config sys-kernel/aurora-kernel
    check_first_entry
}

case ${1:-} in
    '') install_system ;;
    --take-over-boot) take_over_boot ;;
    --commit-boot) commit_boot ;;
    --update-boot) update_boot ;;
    *) die "usage: $0 [--take-over-boot | --commit-boot | --update-boot]" ;;
esac
