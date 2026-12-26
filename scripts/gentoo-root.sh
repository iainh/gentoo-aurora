# shellcheck shell=bash
# SPDX-License-Identifier: MIT
# Functions build-packages and build-image share to set up a Gentoo root from
# the base images/base.json pins. Sourced, with $root set to this repository.

overlay=$(realpath -- "${AURORA_OVERLAY:-$root/../aurora-overlay}")
[[ -d $overlay/profiles/aurora/minimal ]] ||
  { echo "no aurora profiles in $overlay; set AURORA_OVERLAY to an aurora-overlay checkout" >&2; exit 1; }
[[ $(id -u) == 0 && $(uname -m) == aarch64 ]] ||
  { echo 'Requires root on a disposable native AArch64 builder' >&2; exit 1; }

# The packages an image installs besides @world, one atom per line.
image_packages() { grep -v '^#' "$root/images/packages-$1"; }

# unpack_base PROFILE DIR: the verified stage3 and repository snapshot.
unpack_base() {
  local base stage3 snapshot
  base=$(python3 "$root/scripts/fetch-base.py" "gentoo-$1")
  { read -r stage3; read -r snapshot; } < <(python3 -c 'import json, sys
base = json.loads(sys.argv[1])
print(base["stage3"][sys.argv[2]], base["snapshot"], sep="\n")' "$base" "gentoo-$1")
  # /dev is bind-mounted from the builder; its nodes in the archive are not needed.
  tar --numeric-owner --xattrs-include='*.*' --exclude='./dev/*' -xpf "$stage3" -C "$2"
  install -d "$2/var/db/repos/gentoo"
  tar -xJf "$snapshot" --strip-components=1 -C "$2/var/db/repos/gentoo"
  # Installing the kernel, aura or U-Boot runs update-aura. build-image writes
  # Stage 2 once, when everything is in place.
  echo 'AURA_UPDATE_DISABLED=1' > "$2/etc/default/update-aura"
  # installkernel refuses to run dracut in a chroot, where it might copy the
  # builder's command line. finalize-image makes the final initramfs without it.
  install -d "$2/etc/kernel/install.d"
  touch "$2/etc/kernel/install.d/05-check-chroot.install"
}

# configure_portage PROFILE DIR: the aurora profile and repository. The stage3
# already names Gentoo's signed binary package host, and Portage's defaults
# sync ::gentoo.
configure_portage() {
  local portage=$2/etc/portage
  ln -sfn "../../var/db/repos/aurora/profiles/aurora/$1" "$portage/make.profile"
  install -Dm644 "$root/portage/repos.conf/aurora.conf" "$portage/repos.conf/aurora.conf"
  install -m644 "$root/images/make.conf" "$portage/make.conf"
}

# trust_key DIR KEY: accept binary packages signed with the public KEY, which
# the keyring's local key certifies as getuto certifies Gentoo's.
trust_key() {
  chroot "$1" getuto
  install -m644 "$2" "$1/tmp/aurora-packages.asc"
  chroot "$1" /bin/bash -euo pipefail -c '
    export GNUPGHOME=/etc/portage/gnupg
    gpg --batch --quiet --import /tmp/aurora-packages.asc
    fingerprint=$(gpg --batch --with-colons --show-keys /tmp/aurora-packages.asc | awk -F: "\$1 == \"fpr\" && !seen++ { print \$10 }")
    gpg --batch --yes --no-tty --pinentry-mode loopback --passphrase-file "$GNUPGHOME/pass" \
      --quick-lsign-key "$fingerprint"
    gpg --batch --check-trustdb
    chmod ugo+r "$GNUPGHOME/trustdb.gpg"
    gpgconf --kill all'
  rm "$1/tmp/aurora-packages.asc"
}
