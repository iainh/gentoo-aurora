# Installing Gentoo on an M4 Pro Mac with the Aurora stack

This is the bootstrap route: Aurora's installer sets up the boot chain with its minimal Arch Linux ARM (ALARM) profile, and Gentoo is built beside it. Nothing here has been tested on hardware yet; read each step before running it.

Target: MacBook Pro 16" M4 Pro (J616s), the best-supported M4 Pro. The 14" (J614s) should work the same way, without speakers. The Mac mini (J773s) is not worth trying yet.

## How it fits together

```text
iBoot ─▶ aura Stage 1 ─▶ aura Stage 2 (ESP m1n1/boot-ctxr.bin) ─▶ U-Boot ─▶ EFI/BOOT/BOOTAA64.EFI ─▶ Linux
         enrolled once      aura + this Mac's DTB + U-Boot           (ALARM: Limine, later Gentoo's GRUB)
         by the installer   rewritten by update-m1n1
```

Disk layout after the Aurora installer: the ESP (`/boot/efi`), an ext4 `/boot`, and a btrfs root with subvolumes `root` and `home`. Gentoo gets its own subvolume `gentoo` and shares `/boot` and the ESP. Only the Linux partitions are touched. Never modify the APFS containers, the Apple ESP or the recovery partitions; damaging them means a DFU restore from a second Mac.

## 1. macOS: install Aurora ALARM minimal

1. Update macOS to 26.6.2 or later. Keep macOS installed: it is the only way to get firmware updates. The M4 Pro boots from a macOS 26.6.2 stub; the 27.2 stub currently panics.
2. Run the Aurora Installer and choose **Aurora Alarm, minimal**. Leave encryption off for this experiment. Give Linux enough space for both systems (150 GB or more).
3. Follow its Recovery handoff: shut down, hold the power button, choose the stub, authenticate.
4. Boot ALARM and finish its first-boot setup. Connect to the network.

## 2. ALARM: prepare the Gentoo root

```sh
sudo pacman -S --needed btrfs-progs gnupg curl git
git clone https://github.com/iainh/gentoo-aurora.git
sudo ./gentoo-aurora/scripts/install-from-alarm.sh
```

The script clones [aurora-overlay](https://github.com/iainh/aurora-overlay) itself. To test local overlay changes, pass the path of your own git checkout instead; it is cloned from there, with GitHub as its origin.

The script:

- checks the layout;
- creates the btrfs subvolume `gentoo`;
- downloads the latest `stage3-arm64-desktop-systemd`, verifies its signature against releng@gentoo.org and unpacks it;
- writes Gentoo's fstab (sharing ALARM's `/boot` and ESP);
- copies `portage/` into `/etc/portage` and clones the overlay into `/var/db/repos/aurora`, where `emerge --sync` keeps it up to date;
- mounts everything under `/mnt/gentoo`.

Nothing that boots changes.

## 3. Chroot: build Gentoo

```sh
sudo chroot /mnt/gentoo /bin/bash
/root/gentoo-setup.sh
```

This:

1. Syncs `::gentoo` and checks the profile is a 23.0 systemd (merged-usr) profile.
2. Sets `M1N1_UPDATE_DISABLED=1` in `/etc/default/update-m1n1`. While ALARM owns the boot, Gentoo must not write Stage 2. Gentoo's kernel is the same Aurora commit as ALARM's, so ALARM's Stage 2 already carries the right device tree.
3. Installs GRUB and adds `rootflags=subvol=gentoo user4k=on console=tty0` to `/etc/default/grub`.
4. Installs `sys-apps/aurora-meta`: the Aurora kernel (also a long build), aura, U-Boot, aurora-scripts and linux-firmware, plus by default Aurora's Mesa, audio stack and UPower. Add `bless` and `touchid` to its USE flags for aurora-bless and Touch ID; Touch ID's PAM lines are a manual step its postinst explains. installkernel runs dracut and grub-mkconfig. ALARM's `/boot/grub/grub.cfg` is kept as `grub.cfg.alarm` and put back afterwards, so ALARM still boots as before.
5. Installs NetworkManager, and runs `systemd-firstboot` (locale, timezone, hostname, root password) and the unit presets. The presets enable `aurora-stage2-commit`, `aurora-stage2-guard.timer` and `aurora-peripherals`.

Create a user before leaving the chroot:

```sh
useradd -m -G wheel,video,audio,input <name> && passwd <name>
```

Check that `/boot` has `vmlinuz-7.3.0-p20261205-aurora-dist` and its initramfs, and that `lsinitrd` lists `asahi-firmware`, `aurora-display` and `aurora-early-kms`.

## 4. Chroot: hand the boot loader to Gentoo

```sh
/root/gentoo-setup.sh --take-over-boot
```

This:

1. Copies ALARM's boot loader (Limine) to `EFI/aurora-alarm/` and adds a GRUB menu entry that chainloads it.
2. Installs Gentoo's GRUB as `EFI/BOOT/BOOTAA64.EFI`, the file U-Boot starts, and runs grub-mkconfig.
3. Runs `aurora-harden-grub`, so GRUB only looks at the startup disk. Probing U-Boot's extra NVMe namespaces can wedge it. It also sets `AURORA_HARDEN_GRUB=1`, so kernel updates reapply it.

Reboot. GRUB's menu offers Gentoo first, and also Aurora ALARM.

## 5. After the first Gentoo boot

1. In Gentoo: remove `M1N1_UPDATE_DISABLED=1` from `/etc/default/update-m1n1`, then run `sudo update-m1n1`. It writes Gentoo's Stage 2 to `m1n1/boot-ctxr.bin` as a trial.
2. Reboot. Check `systemctl status aurora-stage2-commit`: it commits the trial once the boot succeeds. A boot that never commits is rolled back after 12 minutes.
3. In ALARM: set `M1N1_UPDATE_DISABLED=1` in its `/etc/default/update-m1n1`. Only one OS may own Stage 2.
4. When Gentoo is stable, ALARM's `root` subvolume can be deleted. Keep the GRUB entry until then.

Things to check on the first boot:

- `ls /proc/device-tree/chosen/aurora,ctxr-exec-window` exists.
- `nproc` reports all cores. Missing secondaries mean a CTXR problem.
- Wi-Fi, the keyboard and the trackpad work.
- `journalctl -b -u aurora-peripherals` is clean.

## Recovering

- **Gentoo does not boot:** choose Aurora ALARM in GRUB, fix Gentoo in the chroot (step 2 remounts it), or restore ALARM's boot loader: copy `EFI/aurora-alarm/BOOTAA64.EFI` back over `EFI/BOOT/BOOTAA64.EFI`.
- **A Stage 2 update breaks booting:** do nothing for 12 minutes, or power off. The uncommitted trial is withdrawn, and the previous Stage 2 boots.
- **Nothing boots Linux:** hold the power button at startup and choose macOS. Re-run the Aurora Installer to repair the Linux boot loader.

## Keeping up with Aurora

Run `scripts/sync-pins.py`. When alarm-aurora moves its kernel, aura or U-Boot pins, bump all three in the overlay together and regenerate their Manifests (`pkgdev manifest`).
