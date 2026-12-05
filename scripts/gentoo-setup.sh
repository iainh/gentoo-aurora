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

install_system() {
    step "Syncing ::gentoo"
    emerge-webrsync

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

    step "Building dev-lang/rust with the aarch64-unknown-none-softfloat target"
    # rust-bin lacks the bare-metal target aura needs; this is a long build.
    emerge --oneshot --noreplace dev-lang/rust

    step "Configuring GRUB"
    emerge --noreplace sys-boot/grub
    local cmdline="rootflags=subvol=$SUBVOL user4k=on console=tty0"
    if ! grep -q 'aurora (gentoo-setup)' /etc/default/grub; then
        printf '\n# aurora (gentoo-setup)\nGRUB_CMDLINE_LINUX="%s"\n' "$cmdline" >> /etc/default/grub
    fi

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

    step "Setting up the system"
    systemd-machine-id-setup
    systemd-firstboot --prompt-locale --prompt-timezone --prompt-hostname --prompt-root-password ||
        echo "systemd-firstboot: settings already present, kept"
    systemctl preset-all --preset-mode=enable-only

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
menuentry 'Aurora ALARM (its own boot loader)' {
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

    step "Confining GRUB's lookups to the startup disk"
    /usr/lib/aurora/aurora-harden-grub --flavor arch
    if ! grep -q '^AURORA_HARDEN_GRUB=1' /etc/default/update-m1n1; then
        echo 'AURORA_HARDEN_GRUB=1' >> /etc/default/update-m1n1
    fi

    cat <<EOF

Gentoo's GRUB now starts first; its menu also has an entry for ALARM.
Reboot. Once Gentoo has booted:

  1. In Gentoo, remove M1N1_UPDATE_DISABLED=1 from /etc/default/update-m1n1,
     run update-m1n1, and reboot once so aurora-stage2-commit.service commits
     the trial (systemctl status aurora-stage2-commit).
  2. In ALARM, set M1N1_UPDATE_DISABLED=1 in /etc/default/update-m1n1, so
     only Gentoo writes Stage 2.
EOF
}

case ${1:-} in
    '') install_system ;;
    --take-over-boot) take_over_boot ;;
    *) die "usage: $0 [--take-over-boot]" ;;
esac
