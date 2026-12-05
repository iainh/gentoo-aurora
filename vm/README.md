# Build VM

A Gentoo build host for the aurora overlay on an Apple Silicon Mac, using Apple's Virtualization framework through [tart](https://github.com/cirruslabs/tart). It compiles every overlay package with real `emerge` and keeps each one as a binary package for the Mac. It cannot test the boot chain or Apple hardware: the guest sees generic virtual devices, not Apple's.

The host VM is Ubuntu (cirruslabs' image, with tart's guest agent); Gentoo lives on a second disk as a chroot.

## Setup

```sh
tart clone ghcr.io/cirruslabs/ubuntu:latest gentoo-builder
tart set gentoo-builder --cpu 12 --memory 32768 --disk-size 60
truncate -s 200G ~/VMs/gentoo-aurora/gentoo.img
tart run gentoo-builder --no-graphics \
    --disk ~/VMs/gentoo-aurora/gentoo.img \
    --dir aurora:/path/to/aurora-gentoo:ro &
```

In the VM (`tart exec gentoo-builder sudo bash`):

```sh
mount -t virtiofs com.apple.virtio-fs.automount /mnt/shared
apt-get install -y dosfstools gnupg xz-utils rsync
S=/mnt/shared/aurora
bash $S/gentoo-aurora/vm/prepare-root.sh /dev/vdb $S/aurora-overlay $S/gentoo-aurora
chroot /mnt/gentoo bash -c 'source /etc/profile; emerge-webrsync;
    eselect profile set default/linux/arm64/23.0/desktop/systemd; getuto'
printf 'M1N1_UPDATE_DISABLED=1\n' > /mnt/gentoo/etc/default/update-m1n1   # not a Mac
install -m755 $S/gentoo-aurora/vm/build-all.sh /mnt/gentoo/root/
systemd-run --unit=aurora-build sh -c \
    'chroot /mnt/gentoo /root/build-all.sh > /mnt/gentoo/var/log/aurora-build.log 2>&1'
```

`systemd-run` keeps the build independent of the `tart exec` session. `build-all.sh` updates `@world` to `~arm64` and builds `sys-apps/aurora-meta` (with the flags in `/etc/portage/package.use`), aurora-xart and aurora-fido. Follow it in `/mnt/gentoo/var/log/aurora-build.log`. After editing the overlay on the host, run `vm/sync-overlay.sh` in the VM to copy it into the chroot again.

Binary packages collect in the chroot's `/var/cache/binpkgs`.
