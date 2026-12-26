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
# chainloads it from a GRUB entry, checks Gentoo's boot files, then installs
# Gentoo's GRUB as the removable EFI/BOOT/BOOTAA64.EFI that U-Boot starts, with
# its lookups confined to the startup disk. ALARM stays the default entry.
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

CFG=/boot/grub/grub.cfg

# Whether --take-over-boot has made Gentoo's GRUB the boot loader.
owns_boot() { grep -q '^AURORA_HARDEN_GRUB=1' /etc/default/update-m1n1 2>/dev/null; }

# While ALARM owns the boot, put its grub.cfg back however the script ends. A
# copy that is already there is ALARM's, from a run that was cut off.
keep_alarm_config() {
    if owns_boot || [[ ! -f $CFG ]]; then return 0; fi
    [[ -e $CFG.alarm ]] || cp -p "$CFG" "$CFG.alarm"
    trap 'mv -f "$CFG.alarm" "$CFG"' EXIT
}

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
    keep_alarm_config
    emerge --noreplace sys-apps/aurora-meta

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
    # Asks only for what is not set yet.
    systemd-firstboot --prompt-locale --prompt-timezone --prompt-hostname --prompt-root-password
    # The guide uses sudo from here on; members of wheel may use it.
    emerge --noreplace app-admin/sudo
    if [[ ! -e /etc/sudoers.d/10-aurora-wheel ]]; then
        install -Dm440 /dev/stdin /etc/sudoers.d/10-aurora-wheel <<< '%wheel ALL=(ALL:ALL) ALL'
    fi
    visudo -cq || die "the sudoers files have an error (visudo -c)"
    systemctl preset-all --preset-mode=enable-only
    # Every user's sound server. Not a global preset-all: Gentoo ships no
    # user preset policy, so that would enable every user unit installed.
    systemctl --global enable pipewire.socket pipewire-pulse.socket wireplumber.service

    cat <<EOF

The system is installed. ALARM still owns the boot loader, so the Mac still
boots ALARM. Create your user, then hand the boot loader to Gentoo:

    useradd -m -G wheel,video,audio,input <name> && passwd <name>
    /root/gentoo-setup.sh --take-over-boot
EOF
}

has_password() { [[ $(passwd -S "$1" 2>/dev/null | awk '{ print $2 }') == P ]]; }

# Someone must be able to log in to Gentoo and administer it.
check_admin() {
    local user
    if has_password root; then return 0; fi
    for user in $(getent group wheel | cut -d: -f4 | tr , ' '); do
        if [[ $user != root ]] && has_password "$user" &&
            sudo -l -U "$user" 2>/dev/null | grep -q '(ALL'; then return 0; fi
    done
    die "neither root nor a wheel user with sudo has a password; run passwd first"
}

# check_config FILE: its first entry must be a complete Gentoo system, because
# --commit-boot boots entry 0.
check_config() {
    local cfg=$1 entry linux initrd version
    grub-script-check "$cfg" || die "$cfg has a syntax error"
    entry=$(awk '/^[[:space:]]*linux[[:space:]]/ { if (found) exit; found = 1; print; next }
        found && /^[[:space:]]*initrd[[:space:]]/ { print; exit }
        found && /^[[:space:]]*}/ { exit }' "$cfg")
    linux=$(awk '$1 == "linux" { print $2 }' <<< "$entry")
    initrd=$(awk '$1 == "initrd" { print $2 }' <<< "$entry")
    entry=" ${entry//[$'\n\t']/ } "
    [[ $linux == /kernel-*-aurora-dist ]] || die "GRUB's first entry does not boot a Gentoo kernel: $entry"
    version=${linux#/kernel-}
    [[ -s /boot$linux && -d /usr/lib/modules/$version ]] || die "kernel $version is not completely installed"
    [[ $initrd == "/initramfs-$version.img" && -s /boot$initrd ]] || die "GRUB's first entry has no initramfs for $version"
    [[ $entry == *" root=UUID=$ROOT_UUID "* || $entry == *" root=/dev/mapper/"* ]] ||
        die "GRUB's first entry does not boot this root ($ROOT_UUID)"
    [[ $entry == *" rootflags=subvol=$SUBVOL"[\ ,]* ]] ||
        die "GRUB's first entry does not boot the subvolume $SUBVOL"
}

# GRUB cannot clear a one-time entry on this Mac, so one left by grub-reboot
# would win over the default on every boot.
set_default_entry() {
    grub-set-default "$1"
    grub-editenv /boot/grub/grubenv unset next_entry
    if grub-editenv /boot/grub/grubenv list | grep -q '^next_entry=.'; then
        die "cannot clear GRUB's one-time entry"
    fi
}

ESP_BOOT=/boot/efi/EFI/BOOT
KEEP=/boot/efi/EFI/aurora-alarm
STAGING=/boot/efi/EFI/aurora-staging

save() { if [[ -e $1 ]]; then cp "$1" "$2"; fi; }
put_back() { if [[ -e $1 ]]; then cp "$1" "$2"; else rm -f "$2"; fi; }

# Put the boot loader back as it was if anything fails half way.
restore_boot() {
    local status=$? failed=0
    trap - EXIT
    echo "gentoo-setup: failed; restoring the previous boot loader" >&2
    { cp "$saved/BOOTAA64.EFI" "$ESP_BOOT/BOOTAA64.EFI.restore" &&
        mv "$ESP_BOOT/BOOTAA64.EFI.restore" "$ESP_BOOT/BOOTAA64.EFI"; } || failed=1
    put_back "$saved/stub.cfg" "$ESP_BOOT/grub.cfg" || failed=1
    put_back "$saved/grub.cfg" "$CFG" || failed=1
    put_back "$saved/grubenv" /boot/grub/grubenv || failed=1
    rm -rf "$STAGING" "$CFG.gentoo" "$ESP_BOOT/BOOTAA64.EFI.new"
    sync
    if (( failed )); then
        echo "gentoo-setup: RESTORING FAILED. Do not restart before copying $saved/BOOTAA64.EFI to $ESP_BOOT/" >&2
    else
        rm -rf "$saved"
    fi
    exit "$(( status ? status : 1 ))"
}

take_over_boot() {
    local removable=$ESP_BOOT/BOOTAA64.EFI
    [[ -f $removable ]] || die "$removable is missing"
    command -v grub-install >/dev/null || die "sys-boot/grub is not installed (emerge sys-apps/aurora-meta)"
    [[ -x /usr/lib/aurora/aurora-harden-grub ]] || die "sys-apps/aurora-scripts is not installed"
    check_admin

    step "Keeping ALARM's boot loader as EFI/aurora-alarm"
    if [[ ! -e $KEEP/BOOTAA64.EFI ]]; then
        if owns_boot; then die "$KEEP/BOOTAA64.EFI is missing, and $removable is already Gentoo's"; fi
        mkdir -p "$KEEP"
        cp "$removable" "$KEEP/BOOTAA64.EFI.new"
        cmp "$removable" "$KEEP/BOOTAA64.EFI.new"
        mv "$KEEP/BOOTAA64.EFI.new" "$KEEP/BOOTAA64.EFI"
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

    saved=$(mktemp -d /root/boot-before-takeover.XXXXXX)
    cp "$removable" "$saved/BOOTAA64.EFI"
    save "$ESP_BOOT/grub.cfg" "$saved/stub.cfg"
    save "$CFG" "$saved/grub.cfg"
    save /boot/grub/grubenv "$saved/grubenv"
    trap restore_boot EXIT

    step "Preparing GRUB beside the current boot loader"
    # Installs GRUB's modules in /boot/grub. Its own core image is not used:
    # aurora-harden-grub builds one that searches only the startup disk.
    grub-install --target=arm64-efi --efi-directory=/boot/efi --boot-directory=/boot \
        --bootloader-id="${STAGING##*/}" --no-nvram
    rm -rf "$STAGING"
    grub-mkconfig -o "$CFG.gentoo"
    check_config "$CFG.gentoo"
    grep -q -- '--id aurora-alarm ' "$CFG.gentoo" || die "GRUB's menu has no entry for ALARM"
    mv "$CFG.gentoo" "$CFG"
    set_default_entry aurora-alarm

    step "Installing GRUB as $removable, confined to the startup disk"
    # Builds the new boot loader beside the old one and renames it into place.
    /usr/lib/aurora/aurora-harden-grub --flavor arch
    check_config "$CFG"
    grep -q '^# Aurora: look for this installation only' "$CFG" || die "$CFG is not confined to the startup disk"
    if grep -E '^[[:space:]]*search[[:space:]]' "$CFG" | grep -v -- --hint; then
        die "$CFG still searches every disk"
    fi
    grep -qi "$BOOT_UUID" "$ESP_BOOT/grub.cfg" || die "$ESP_BOOT/grub.cfg does not find /boot"
    grep -aq /EFI/BOOT "$removable" || die "$removable is not the confined GRUB"
    owns_boot || echo 'AURORA_HARDEN_GRUB=1' >> /etc/default/update-m1n1
    sync
    trap - EXIT
    rm -rf "$saved"

    cat <<EOF

Gentoo's GRUB now starts first. It shows its menu for 5 seconds and then boots
ALARM, until you commit. Restart and choose Gentoo, the first entry. If Gentoo
does not come up, power the Mac off and on and leave the menu alone.

If the keyboard does not work in the menu, the Mac just boots ALARM: see
docs/install.md, step 4. Once Gentoo has booted:

  1. Run /root/gentoo-setup.sh --commit-boot, so GRUB boots Gentoo by default.
  2. Remove M1N1_UPDATE_DISABLED=1 from /etc/default/update-m1n1, run
     update-m1n1, and reboot once so aurora-stage2-commit.service commits the
     trial (systemctl status aurora-stage2-commit).
  3. In ALARM, set M1N1_UPDATE_DISABLED=1 in /etc/default/update-m1n1, so
     only Gentoo writes Stage 2.
EOF
}

commit_boot() {
    check_config "$CFG"
    set_default_entry 0
    echo "GRUB now boots Gentoo by default. ALARM stays in its menu."
}

# After changing the boot settings: rewrite them, rebuild the initramfs and
# regenerate grub.cfg.
update_boot() {
    configure_boot
    step "Reinstalling the kernel (initramfs and grub.cfg)"
    keep_alarm_config
    emerge --config sys-kernel/aurora-kernel
    check_config "$CFG"
}

case ${1:-} in
    '') install_system ;;
    --take-over-boot) take_over_boot ;;
    --commit-boot) commit_boot ;;
    --update-boot) update_boot ;;
    *) die "usage: $0 [--take-over-boot | --commit-boot | --update-boot]" ;;
esac
