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

1. Update macOS to 27.2 or later. Keep macOS installed: it is the only way to get firmware updates. Since Dec 19, 2026 the Aurora Installer gives every Mac a macOS 27.2 stub (26B123 on the M4 Pro), which Aurora's J616s board runs without trouble. drm_aurora, the default GPU driver, only starts the GPU on 27.2 firmware. A Mac set up earlier on a 26.6.2 stub can be upgraded in place: see [Upgrading a 26.6.2 stub](#upgrading-a-2662-stub-to-272).
2. Run the Aurora Installer and choose **Aurora Alarm, minimal**. Encryption works: `gentoo-setup.sh` finds the LUKS volume under ALARM's root and has Gentoo's initramfs unlock it. Give Linux enough space for both systems (150 GB or more).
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
- downloads the latest `stage3-arm64-desktop-systemd`, verifies its signature against Gentoo's release key (`keys/gentoo-release.asc`) and unpacks it;
- writes Gentoo's fstab (sharing ALARM's `/boot` and ESP);
- copies `portage/` into `/etc/portage` and clones the overlay into `/var/db/repos/aurora`, where `emerge --sync` keeps it up to date;
- mounts everything under `/mnt/gentoo`.

Nothing that boots changes. If the script is interrupted, run it again with `sudo RESUME=1`: it reuses only a subvolume it made itself, and refuses if something else is mounted where it wants to work.

## 3. Chroot: build Gentoo

```sh
sudo chroot /mnt/gentoo /bin/bash
/root/gentoo-setup.sh
```

This:

1. Syncs `::gentoo` and checks the profile is a 23.0 systemd (merged-usr) profile.
2. Sets `M1N1_UPDATE_DISABLED=1` in `/etc/default/update-m1n1`. While ALARM owns the boot, Gentoo must not write Stage 2. Gentoo's kernel is the same Aurora commit as ALARM's, so ALARM's Stage 2 already carries the right device tree.
3. Installs GRUB and adds `rootflags=subvol=gentoo user4k=on console=tty0` to `/etc/default/grub`.
4. Installs `sys-apps/aurora-meta`: the Aurora kernel (also a long build), aura, U-Boot, aurora-scripts and linux-firmware, plus by default Aurora's Mesa, audio stack and UPower. Add `bless` and `touchid` to its USE flags for aurora-bless and Touch ID. Touch ID needs ALARM's Secure Enclave state moved into Gentoo before Gentoo first loads the driver, and PAM lines added by hand: follow [touchid.md](touchid.md). installkernel runs dracut and grub-mkconfig. If ALARM has a `/boot/grub/grub.cfg`, the script puts it back when it ends, even after an error.
5. Installs Aurora's NetworkManager with iwd for Wi-Fi, and `sudo` with a rule that lets members of `wheel` use it (`/etc/sudoers.d/10-aurora-wheel`). It runs `systemd-firstboot` (locale, timezone, hostname, root password) and the unit presets. The presets enable `aurora-stage2-commit`, `aurora-stage2-guard.timer` and `aurora-peripherals`. It also enables PipeWire, pipewire-pulse and WirePlumber for every user (`systemctl --global enable`).

Create a user before leaving the chroot. The steps below use `sudo`, which `wheel` membership allows, and step 4 refuses to continue while nobody can log in and administer Gentoo:

```sh
useradd -m -G wheel,video,audio,input <name> && passwd <name>
```

Check that `/boot` has a kernel and an initramfs of the same version, and that the initramfs has Aurora's modules:

```sh
ls /boot/kernel-*-aurora-dist /boot/initramfs-*-aurora-dist.img
lsinitrd -m "$(ls /boot/initramfs-*-aurora-dist.img | sort -V | tail -n 1)" | grep -E 'asahi-firmware|aurora-display|aurora-early-kms'
```

## 4. Chroot: hand the boot loader to Gentoo

```sh
/root/gentoo-setup.sh --take-over-boot
```

Before you run it, learn how to put ALARM's boot loader back from macOS: read [Restoring ALARM's boot loader from macOS](#restoring-alarms-boot-loader-from-macos) and check that macOS can mount the Linux ESP. You need that route if GRUB itself does not start.

The script:

1. Checks that root or a `wheel` user has a password.
2. Copies ALARM's boot loader (Limine) to `EFI/aurora-alarm/` and adds a GRUB menu entry that chainloads it.
3. Runs grub-mkconfig beside the current boot files and checks the result: its first entry must be the installed Gentoo kernel, with its initramfs, root and subvolume.
4. Runs `aurora-harden-grub`, which installs Gentoo's GRUB as `EFI/BOOT/BOOTAA64.EFI`, the file U-Boot starts, and makes it look only at the startup disk. Probing U-Boot's extra NVMe namespaces can wedge it. The script also sets `AURORA_HARDEN_GRUB=1`, so kernel updates reapply it.
5. Leaves ALARM as GRUB's default.

If a step fails, the script puts the previous boot loader and GRUB files back. If it says `RESTORING FAILED`, follow what it prints before you restart.

Restart. GRUB shows its menu for 5 seconds and then boots ALARM. **Choose Gentoo, the first entry.** If Gentoo does not come up, power off and on and leave the menu alone: GRUB boots ALARM. That covers a Gentoo that fails to boot, but not a GRUB that fails to start; for that, use the macOS route.

If the keyboard does not work in the menu, GRUB can only boot its default. To try Gentoo then, make it the default from the chroot with `/root/gentoo-setup.sh --commit-boot` and restart. A Gentoo that fails is then retried on every boot, and the macOS route is the only way back to ALARM.

Do not use `grub-reboot`: GRUB on the M4 Pro cannot clear a one-time entry, so the Mac would boot it every time. Choose entries from the menu.

The first entry is always the newest Gentoo kernel, with the GPU on drm_aurora. `/etc/default/grub` sets `GRUB_TOP_LEVEL`, because ALARM's `vmlinuz-linux-aurora` in the shared `/boot` would otherwise sort first, and grub-mkconfig finds no initramfs for it. The last entry, "Gentoo with the aurora GPU driver (fallback)", boots the same kernel with the older aurora driver.

## 5. After the first Gentoo boot

1. In Gentoo: run `sudo /root/gentoo-setup.sh --commit-boot`, so GRUB boots Gentoo by default. To boot ALARM later, choose it from GRUB's menu.
2. In Gentoo: remove `M1N1_UPDATE_DISABLED=1` from `/etc/default/update-m1n1`, then run `sudo update-m1n1`. It writes Gentoo's Stage 2 to `m1n1/boot-ctxr.bin` as a trial.
3. Reboot. Check `systemctl status aurora-stage2-commit`: it commits the trial once the boot succeeds. A boot that never commits is rolled back after 12 minutes.
4. In ALARM: set `M1N1_UPDATE_DISABLED=1` in its `/etc/default/update-m1n1`. Only one OS may own Stage 2.
5. When Gentoo is stable, ALARM's `root` subvolume can be deleted. If you want Touch ID, first move ALARM's Secure Enclave state with [touchid.md](touchid.md), step 1. Keep the GRUB entry until then.

Things to check on the first boot:

- `ls /proc/device-tree/chosen/aurora,ctxr-exec-window` exists.
- `nproc` reports all cores. Missing secondaries mean a CTXR problem.
- Wi-Fi, the keyboard and the trackpad work.
- `journalctl -b -u aurora-peripherals` is clean.
- `readlink /sys/bus/platform/devices/28a600000.gpu/driver` ends in `drm_aurora`. On a 26.6.2 stub drm_aurora logs "runs only 27.2.0 (26B123) GPU firmware" and leaves the GPU alone; boot the fallback entry, which uses the older aurora driver, or upgrade the stub.

Suspend uses s2idle for now. Deep sleep still resets this Mac on entry or wake, so `gentoo-setup.sh` writes `MemorySleepMode=s2idle` to `/etc/systemd/sleep.conf.d/50-aurora-s2idle.conf`. Delete that file to try deep sleep again.

Swap is compressed memory, as on Fedora: `gentoo-setup.sh` installs zram-generator and writes `/etc/systemd/zram-generator.conf` for a zstd zram device of up to 8 GiB. `swapon --show` lists `/dev/zram0` after a reboot.

## Upgrading a 26.6.2 stub to 27.2

`aurora-upgrade` (from `sys-boot/aurora-stub-tools`) upgrades the stub that boots Linux in place, from Linux. It worked on this J616s on Dec 20, 2026 with apfs `a4d8533f` and aurora-installer `861e11b8`, but Aurora has not qualified it for the J616s yet (`aurora-stub upgrade-stub` refuses for that reason), and the single-stub route is still open as [aurora-installer#392](https://github.com/aurora-silicon/aurora-installer/issues/392). Know what you are giving up before you start:

- Once the old boot policy is set aside, Linux cannot start until the Recovery step succeeds. `sudo aurora-upgrade --cancel` undoes everything only before you enter Recovery.
- macOS must boot: it is the temporary startup disk meanwhile.
- Keep the power adapter connected.

Steps:

1. Install the tools: `sys-apps/aurora-bless` needs the `bless nvram` USE flags (in `portage/package.use/aurora`), then `sudo emerge -av1 sys-boot/aurora-stub-tools`.
2. Run `sudo aurora-upgrade --check`. It reports the fallback startup disk (it should name macOS), the free space in the stub and Stage 1's alignment, then stops at the encrypted BaseSystem: `refusing: the BaseSystem 022-22150-174.dmg.aea is encrypted (AEA)`.
3. Decrypt that BaseSystem (about 1.8 GB written). aurora-installer's restore image reader does it, from the distfile `aurora-stub-tools` already fetched:

   ```sh
   mkdir -p ~/aurora-basesystem/src && tar xzf "$(ls -t /var/cache/distfiles/aurora-installer-*.tar.gz | head -1)" -C ~/aurora-basesystem/src
   python3 -I ~/gentoo-aurora/scripts/decrypt-basesystem.py ~/aurora-basesystem/src/aurora-installer-*/asahi_firmware \
       https://updates.cdn-apple.com/2026FallFCS/c9671975-52db-4fb5-9af2-00217169ba8d/UniversalMac_27.2_26B123_Restore.ipsw \
       022-22150-174.dmg.aea ~/aurora-basesystem/022-22150-174.dmg
   ```

   Use the restore image URL and member name that `--check` printed.
4. Run `sudo aurora-upgrade --check --basesystem ~/aurora-basesystem/022-22150-174.dmg` and `sudo aurora-upgrade --owners`. The first now shows Apple's personalisation and everything it would write; the second names the macOS owner whose password Recovery asks for.
5. Run `sudo aurora-upgrade --basesystem ~/aurora-basesystem/022-22150-174.dmg`. It backs up the stub to `/var/lib/aurora-upgrade`, stages 27.2, makes macOS the startup disk and prints the Recovery steps. Photograph them before rebooting.
6. Follow them: authorise the stub in Startup Disk, then shut down, hold the power button, choose the stub, and enter the owner's password when its Recovery asks.
7. Back in Linux, run the `aurora-upgrade --booted-from <UUID>` command it printed. It confirms the stub and 27.2 firmware. Keep `/var/lib/aurora-upgrade` until a few more boots have worked; then it and `~/aurora-basesystem` can go.

The upgrade keeps Stage 1 as it is.

## Recovering

- **Gentoo does not boot, before `--commit-boot`:** power off and on and leave GRUB's menu alone; ALARM boots.
- **Gentoo does not boot, after `--commit-boot`:** choose "Aurora ALARM (its own boot loader)" from GRUB's menu.
- **GRUB does not start, or its menu does not take the keyboard:** restore ALARM's boot loader from macOS, as below.
- **Repairing Gentoo from ALARM:** mount Gentoo and enter the chroot. Do not re-run `install-from-alarm.sh`, which unpacks a new stage3.

  ```sh
  sudo mount -o subvol=gentoo,compress=zstd:1 /dev/mapper/root /mnt/gentoo   # unencrypted: ALARM's root device
  sudo mount --bind /boot /mnt/gentoo/boot
  sudo mount --bind /boot/efi /mnt/gentoo/boot/efi
  for fs in proc sys dev run; do sudo mount --rbind /$fs /mnt/gentoo/$fs; sudo mount --make-rslave /mnt/gentoo/$fs; done
  sudo chroot /mnt/gentoo /bin/bash
  ```

  After pulling a newer gentoo-aurora, copy `scripts/gentoo-setup.sh` to the chroot's `/root/` and `portage/package.use/aurora` to its `/etc/portage/package.use/`, then run `/root/gentoo-setup.sh --update-boot` to rewrite the boot settings, rebuild the initramfs and regenerate `grub.cfg`.
- **A Stage 2 update breaks booting:** do nothing for 12 minutes, or power off. The uncommitted trial is withdrawn, and the previous Stage 2 boots.
- **Nothing boots Linux:** hold the power button at startup and choose macOS. Re-run the Aurora Installer to repair the Linux boot loader.

### Restoring ALARM's boot loader from macOS

1. Hold the power button at startup and choose macOS.
2. In Terminal, run `diskutil list`. The Linux ESP is a small `EFI` (FAT32) partition beside the Linux partitions. Do not touch any other EFI or APFS volume.
3. Mount it with `sudo diskutil mount diskXsY` and check that it holds `EFI/aurora-alarm/BOOTAA64.EFI`. Before the takeover it holds only `EFI/BOOT/BOOTAA64.EFI`, which is ALARM's.
4. Copy ALARM's boot loader back and restart:

   ```sh
   cp /Volumes/<ESP>/EFI/aurora-alarm/BOOTAA64.EFI /Volumes/<ESP>/EFI/BOOT/BOOTAA64.EFI
   ```

U-Boot then starts Limine again, which boots ALARM without a keyboard.

## Keeping up with Aurora

Run `scripts/sync-pins.py`. When alarm-aurora moves its kernel, aura or U-Boot pins, bump all three in the overlay together and regenerate their Manifests (`pkgdev manifest`).
