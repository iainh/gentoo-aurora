#!/bin/bash
# SPDX-License-Identifier: MIT
#
# Move ALARM's Secure Enclave state into Gentoo, before Gentoo first loads the
# enclave driver (docs/touchid.md, step 1).
#
#   sudo ./move-sep-state.sh [--check] [ALARM_ROOT GENTOO_ROOT]
#
# Run it from Gentoo. By default it finds ALARM's subvolume "root" on Gentoo's
# btrfs. It first stops ALARM from ever loading the driver again, because two
# systems must not write the enclave's anti-replay counters. Then it copies
# every state file, compares the copies, and only then removes ALARM's. It
# changes nothing if a check fails, and can be run again after an
# interruption. --check only runs the checks.
set -euo pipefail

die() { echo "move-sep-state: $*" >&2; exit 1; }

check_only=
[[ ${1:-} != --check ]] || { check_only=1; shift; }
[[ $# == 0 || $# == 2 ]] || die "usage: $0 [--check] [ALARM_ROOT GENTOO_ROOT]"
[[ $EUID == 0 ]] || die "run as root"
# With the driver loaded, the running system may write the state at any time.
[[ ! -e /sys/module/apple_sep ]] ||
    die "the enclave driver is loaded; run this from Gentoo before it first loads the driver"

mounted=
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n $mounted ]]; then umount "$mounted" && rmdir "$mounted"; fi
    exit "$status"
}
trap cleanup EXIT
if [[ $# == 2 ]]; then
    alarm=${1%/} gentoo=${2%/}
else
    [[ $(findmnt -nro FSTYPE /) == btrfs ]] || die "/ is not btrfs"
    source=$(findmnt -nro SOURCE /)
    mounted=$(mktemp -d)
    mount -o subvolid=5 "${source%%\[*}" "$mounted"
    alarm=$mounted/root gentoo=
fi
[[ -x $alarm/usr/bin/pacman ]] || die "$alarm is not ALARM's root"
[[ -e $gentoo/etc/gentoo-release ]] || die "${gentoo:-/} is not a Gentoo root"
[[ ! $alarm -ef ${gentoo:-/} ]] || die "ALARM and Gentoo are the same root"

# ALARM's initramfs would load the driver before systemd can be told not to.
if grep -rqsE '^[^#]*HOOKS.*aurora-sep' "$alarm/etc/mkinitcpio.conf" "$alarm/etc/mkinitcpio.conf.d"; then
    die "ALARM unlocks its disk with the enclave (the aurora-sep hook in mkinitcpio.conf); undo that in ALARM first"
fi

shopt -s nullglob
files=()
for file in "$alarm"/var/lib/{aurora,apple}-sep-*.bin; do files+=("${file##*/}"); done
if (( ${#files[@]} == 0 )); then
    [[ -e $gentoo/var/lib/aurora-sep-keybag.bin ]] || echo "ALARM has no enclave state."
else
    # What the driver loader requires. A part of the set is worse than none.
    # After an interruption a file may already have left ALARM.
    for file in aurora-sep-keybag.bin aurora-sep-refkey.bin; do
        [[ -s $alarm/var/lib/$file || -s $gentoo/var/lib/$file ]] || die "ALARM's state is incomplete: no $file"
    done
fi
for file in "${files[@]}"; do
    [[ -f $alarm/var/lib/$file && ! -L $alarm/var/lib/$file ]] || die "$alarm/var/lib/$file is not a plain file"
    if [[ -e $gentoo/var/lib/$file ]]; then
        cmp -s "$alarm/var/lib/$file" "$gentoo/var/lib/$file" ||
            die "Gentoo already has a different $file; the driver has run here, so do not mix the two"
    fi
done
for file in "$gentoo"/var/lib/{aurora,apple}-sep-*.bin; do
    [[ -e $alarm/var/lib/${file##*/} || -e $gentoo/var/lib/.sep-move ]] ||
        die "Gentoo already has enclave state (${file##*/})"
done
prints=
if [[ -d $alarm/var/lib/fprint && -n $(ls -A "$alarm/var/lib/fprint") ]]; then
    prints=1
    if [[ -d $gentoo/var/lib/fprint && -n $(ls -A "$gentoo/var/lib/fprint") ]]; then
        diff -rq "$alarm/var/lib/fprint" "$gentoo/var/lib/fprint" >/dev/null || die "both systems have enrolled prints"
    fi
fi
echo "To move: ${files[*]:-no state files}${prints:+, enrolled prints}"
[[ -z $check_only ]] || exit 0

# fprintd.service requires aurora-sep.service itself, so disabling the timer
# is not enough: mask both, and fprintd.
for unit in aurora-sep.service aurora-sep.timer fprintd.service; do
    path=$alarm/etc/systemd/system/$unit
    [[ ! -e $path || -L $path ]] || die "$path is a local unit file; remove it first"
done
for unit in aurora-sep.service aurora-sep.timer fprintd.service; do
    ln -sfn /dev/null "$alarm/etc/systemd/system/$unit"
done
sync -f "$alarm/etc/systemd/system"
echo "ALARM no longer loads the enclave driver."

if (( ${#files[@]} )) || [[ -n $prints ]]; then
    # Copies become visible under their names only once all of them are good.
    staging=$gentoo/var/lib/.sep-move
    # An interrupted run is recognized by this directory, so empty it in place.
    install -d -m 700 "$staging"
    rm -rf "${staging:?}"/*
    for file in "${files[@]}"; do
        cp -p "$alarm/var/lib/$file" "$staging/$file"
        cmp "$alarm/var/lib/$file" "$staging/$file"
    done
    if [[ -n $prints ]]; then
        cp -a "$alarm/var/lib/fprint" "$staging/fprint"
        diff -r "$alarm/var/lib/fprint" "$staging/fprint"
    fi
    sync -f "$staging"
    for file in "${files[@]}"; do mv -f "$staging/$file" "$gentoo/var/lib/$file"; done
    if [[ -n $prints ]]; then
        rm -rf "$gentoo/var/lib/fprint"
        mv "$staging/fprint" "$gentoo/var/lib/fprint"
    fi
    sync -f "$gentoo/var/lib"
    for file in "${files[@]}"; do
        cmp "$alarm/var/lib/$file" "$gentoo/var/lib/$file"
    done
    for file in "${files[@]}"; do rm "$alarm/var/lib/$file"; done
    # Renamed first: half a deleted directory would look like other prints.
    if [[ -n $prints ]]; then
        rm -rf "$alarm/var/lib/.fprint-moved"
        mv "$alarm/var/lib/fprint" "$alarm/var/lib/.fprint-moved"
    fi
    sync -f "$alarm/var/lib"
fi
rm -rf "$alarm/var/lib/.fprint-moved" "$gentoo/var/lib/.sep-move"
if (( ${#files[@]} )); then
    for file in aurora-sep-keybag.bin aurora-sep-refkey.bin; do
        [[ -s $gentoo/var/lib/$file ]] || die "$gentoo/var/lib/$file is missing after the move; do not load the driver"
    done
fi
echo "Done. Gentoo now owns the enclave state."
