# gentoo-aurora

Tooling and documentation for installing Gentoo on an Apple Silicon Mac (first target: M4 Pro MacBook Pro) with Aurora Silicon's Linux stack. The ebuilds live in the companion [aurora-overlay](https://github.com/iainh/aurora-overlay).

## Why it installs from Aurora ALARM

Gentoo's Asahi route (UEFI-only environment, then a live USB) does not work on an M4. Aurora's U-Boot does not boot USB on t6040, its installer has no UEFI-only profile, and the M4 needs Aurora's kernel and its aura bootloader. So the Aurora installer sets up the boot chain with its minimal Arch Linux ARM profile, and Gentoo is built in a second btrfs subvolume from that running system. Gentoo then takes over the boot loader and Stage 2. See [docs/install.md](docs/install.md).

An image that Aurora's installer can put on the Mac directly is being tested: see [docs/images.md](docs/images.md).

## Layout

| Path | What |
| --- | --- |
| `docs/install.md` | The install procedure, step by step |
| `docs/images.md` | Building the `gentoo-minimal` installer image, and installing it without ALARM |
| `docs/touchid.md` | Touch ID for sudo, polkit and WayStep's lock screen: taking over ALARM's enclave identity, installing, enrolling and recovering |
| `portage/` | Portage configuration for the Mac: `make.conf` additions, masks, keywords, USE flags, `repos.conf`, and user patches (three Zink fixes from Gravity Linux's Mesa: clears before texture barriers, query buffer growth, and vertex buffers bound past their end; Firefox's sandbox patch for the hardware video decoder; FreeType's macOS-style glyph dilation and small-size hinting, and the Firefox patch that routes Skia's and WebRender's glyphs through it, with the amount following each text colour; `FREETYPE_PROPERTIES=smooth:dilation=-1` to turn it off or `4` for light text on dark) |
| `fonts/` | Fontconfig settings for `/etc/fonts/conf.d`: unhinted grayscale text, as macOS draws it |
| `scripts/install-from-alarm.sh` | From ALARM: create the `gentoo` subvolume, unpack a verified stage3, write fstab, copy the configuration, clone the overlay, mount the chroot |
| `scripts/gentoo-setup.sh` | In the chroot: build the system; `--take-over-boot` makes Gentoo's GRUB the boot loader and keeps ALARM its default entry, `--commit-boot` makes Gentoo the default, `--update-boot` rewrites the boot settings and rebuilds the initramfs |
| `scripts/fetch-stage3` | Download the latest arm64 stage3 and check Gentoo's signature on it; the install and VM scripts use it |
| `scripts/move-sep-state.sh` | From Gentoo: move ALARM's Secure Enclave state over before Touch ID is first used |
| `images/` | The installer image's inputs: pinned stage3, snapshot and Aurora sources, package list, and the files it adds to the root |
| `scripts/build-packages`, `scripts/build-image` | Build the installer image's packages, then the image (`.github/workflows/image.yml` runs both) |
| `scripts/installer-test-inputs` | Turn an image into the inputs of a private Aurora installer build |
| `scripts/sync-pins.py` | Compare the overlay's pins with alarm-aurora's |
| `scripts/manifest-dist.py` | Write Manifest DIST entries from local distfiles when Portage is not available |
| `scripts/game-perf-log.py` | Log a running game's GPU busy time and per-thread CPU (P or E core), then say whether the GPU or one CPU thread limits it |

## Status

Untested on hardware. The scripts pass `bash -n` and shellcheck; the overlay passes `pkgcheck scan`.
