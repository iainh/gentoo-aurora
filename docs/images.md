# Installing Gentoo directly

`scripts/build-image` makes an image that Aurora's native installer can put on a Mac, so Gentoo no longer needs ALARM installed first. Only `gentoo-minimal` exists: a console system with the whole hardware stack (`sys-apps/aurora-meta`), NetworkManager and an SSH server that is off.

**No image from this repository has been installed on a Mac yet.** Until one has, [install.md](install.md) is the route to use.

The builder is a port of [nagasrinath/gentoo-aurora](https://github.com/nagasrinath/gentoo-aurora)'s. Its ebuilds are not used: this image carries [aurora-overlay](https://github.com/iainh/aurora-overlay).

## Build

The build needs root on a disposable native AArch64 Linux machine with loop devices. In GitHub Actions, run **Installer image** (`.github/workflows/image.yml`); pull requests that touch the builder run it too. By hand, with aurora-overlay checked out beside this repository:

```sh
sudo scripts/build-packages minimal   # hours the first time: kernel, Mesa, systemd
sudo scripts/build-image minimal      # out/gentoo-minimal-filesystems.tar.zst
```

`AURORA_OVERLAY` names another overlay checkout. `build-image` refuses one with uncommitted changes, because installed systems sync the overlay with git.

1. `fetch-base.py` downloads the stage3 and repository snapshot that `images/base.json` pins and checks both against Gentoo's signatures.
2. `build-packages` installs everything in `images/packages-minimal` into a clean root on the overlay's `aurora/minimal` profile. Gentoo's binary package host supplies most of it. What it has to compile, it signs with a key made for the build and keeps in `out/binpkgs`.
3. `build-image` partitions a disk image (EFI, ext4 `/boot`, btrfs with `root` and `home` subvolumes), installs the packages, applies `images/root` and the unit presets, and writes GRUB, the initramfs and Stage 2 for every board.
4. aurora-platform's `finalize-image` seals it. The pinned commit does not know Gentoo yet, so `images/finalize-image-gentoo.patch` adds it; that is [aurora-platform #179](https://github.com/aurora-silicon/aurora-platform/pull/179). Drop the patch when the pin in `images/sources.json` includes it.
5. `check-basics.py` checks the root, the EFI files and the sealed image.

## What an installed system gets

- Gentoo's packages stay on stable `arm64` and come as signed binaries where the USE flags match. Only the overlay, `sys-apps/bolt` and `sys-apps/zram-generator` are `~arm64`.
- Aurora's packages have no binary package host. `emerge --update` compiles them on the Mac, the kernel and Mesa included.
- The `aurora/minimal` profile carries the masks, keywords and USE flags that `portage/` holds for an ALARM-based install, so they follow the overlay.
- First boot asks for the owner's account on the console. With encryption chosen in the installer, it also encrypts the root.
- Suspend uses s2idle on every Mac, because deep sleep resets the J616s.
- The secure Stage 1 build is not packaged, so the installer offers only Aurora-managed boot keys.

## Install on a Mac

The installer does not list Gentoo. [aurora-installer #755](https://github.com/aurora-silicon/aurora-installer/pull/755) adds it, in Developer mode only. Until it is merged, build a private installer from that branch:

```sh
uv run --with cryptography python scripts/installer-test-inputs \
  --installer ../aurora-installer --output out/installer-test gentoo-minimal
```

Then on a Mac, in the installer's `macOS` directory:

```sh
AURORA_DEVELOPER_BUILD=1 AURORA_LOCAL_PAYLOAD_TEST_BUILD=1 \
  Packaging/build-app.sh /path/to/installer-test/release-inputs APP_OUTPUT
Packaging/build-developer-pkg.sh "APP_OUTPUT/Aurora Installer.app" Aurora-Installer-Dev.pkg
```

The package is needed because the app alone cannot install anything: a locally signed app cannot start the privileged helper that changes the disk. The package installs the app in `/Applications` and the helper as a root service that accepts only this build of the app.

On the target Mac:

1. Copy `out/installer-test/AuroraInstallerTestPayloads` to `/Users/Shared/AuroraInstallerTestPayloads`.
2. Install the package with `sudo installer -pkg Aurora-Installer-Dev.pkg -target /`.
3. Start Aurora Installer from `/Applications` and press Command-D for Developer mode.

The catalog is signed with a local test key that only this build of the app trusts.

The installer changes the Mac's partitions and boot policy. Back up macOS first, and have a second Mac at hand for a DFU restore.

## Updating the pins

- `images/base.json`: a newer stage3 release and snapshot, with the SHA-512 from Gentoo's signed files. Move both together.
- `images/sources.json`: `aurora-platform` must match `PLATFORM_COMMIT` in the overlay's `sys-apps/aurora-platform`, because the finalizer and the installed first-boot code are one release. `scripts/sync-pins.py` compares the overlay's side with alarm-aurora.
