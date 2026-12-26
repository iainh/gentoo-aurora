#!/usr/bin/env python3
"""Compare the aurora overlay's pins with Aurora's Arch Linux ARM pins.

    sync-pins.py [--overlay PATH] [--ref REF]

alarm-aurora's sources.json and PKGBUILDs (Testing channel) are the reference:
the overlay builds the same kernel, aura and U-Boot commits, so the device
trees, bootloader and kernel stay a qualified set. Prints one line per pin and
exits 1 when any differ. Bump the kernel, aura and U-Boot together.
"""
import argparse
import json
import re
import sys
import urllib.request
from pathlib import Path

RAW = 'https://raw.githubusercontent.com/aurora-silicon/alarm-aurora/{ref}/{path}'


def fetch(ref, path):
    with urllib.request.urlopen(RAW.format(ref=ref, path=path), timeout=30) as response:
        return response.read().decode()


def ebuild(overlay, package):
    files = sorted((overlay / package).glob('*.ebuild'))
    if not files:
        raise SystemExit(f'sync-pins: no ebuild for {package} in {overlay}')
    path = files[-1]
    return path, path.read_text()


def variable(text, name):
    match = re.search(rf'^{name}="?([^"\n]*)"?$', text, re.MULTILINE)
    return match[1] if match else None


def pkgbuild_value(text, name):
    match = re.search(rf'^{name}=["\']?([^"\'\n]*)', text, re.MULTILINE)
    return match[1] if match else None


def aura_key(version):
    """Sort key for aura versions such as 1.0.0b19 or 1.0.0b23.1; a release sorts after its betas."""
    match = re.fullmatch(r'([\d.]+?)(?:b(\d+)(?:\.(\d+))?)?', version)
    release = tuple(int(part) for part in match[1].split('.'))
    return release, (0, int(match[2]), int(match[3] or 0)) if match[2] else (1, 0, 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--overlay', type=Path,
                        default=Path(__file__).resolve().parents[2] / 'aurora-overlay')
    parser.add_argument('--ref', default='main', help='alarm-aurora branch, tag or commit')
    args = parser.parse_args()

    sources = json.loads(fetch(args.ref, 'sources.json'))
    linux_pkgbuild = fetch(args.ref, 'packages/linux-aurora/PKGBUILD')
    scripts_pkgbuild = fetch(args.ref, 'packages/update-aura/PKGBUILD')
    dtb_abi = fetch(args.ref, 'packages/linux-aurora/dtb-abi').strip()

    kernel_path, kernel = ebuild(args.overlay, 'sys-kernel/aurora-kernel')
    aura_path, _ = ebuild(args.overlay, 'sys-boot/aura')
    uboot_path, uboot = ebuild(args.overlay, 'sys-boot/u-boot-aurora')
    scripts_path, _ = ebuild(args.overlay, 'sys-apps/aurora-scripts')
    bindgen_path, bindgen = ebuild(args.overlay, 'dev-util/bindgen')
    platform_path, platform = ebuild(args.overlay, 'sys-apps/aurora-platform')

    # 1.0.0_beta23_p1-r1 is aura 1.0.0b23.1.
    aura_pv = re.search(r'aura-(.+?)(?:-r\d+)?\.ebuild$', aura_path.name)[1].replace('_beta', 'b').replace('_p', '.')
    scripts_pv = re.search(r'aurora-scripts-(.+)\.ebuild$', scripts_path.name)[1]
    alarm_scripts = (f"{pkgbuild_value(scripts_pkgbuild, 'pkgver')}_p"
                     f"{pkgbuild_value(scripts_pkgbuild, 'pkgrel')}")

    rows = [
        ('kernel commit', kernel_path, variable(kernel, 'AURORA_COMMIT'), sources['kernel-aurora']['commit']),
        ('kernel DT ABI', kernel_path, variable(kernel, 'AURORA_DTB_ABI'), dtb_abi),
        ('bindgen patches (kernel commit)', bindgen_path, variable(bindgen, 'AURORA_COMMIT'),
         sources['kernel-aurora']['commit']),
        ('aura version', aura_path, aura_pv, sources['aura']['version']),
        # linux-aurora depends on aura>=_aura_version, so any newer aura satisfies it.
        ('aura the kernel needs', kernel_path, aura_pv, '>=' + pkgbuild_value(linux_pkgbuild, '_aura_version')),
        ('U-Boot commit', uboot_path, variable(uboot, 'UBOOT_COMMIT'), sources['uboot-aurora']['commit']),
        ('update-aura', scripts_path, scripts_pv, alarm_scripts),
        ('aurora-platform commit', platform_path, variable(platform, 'PLATFORM_COMMIT'),
         sources['aurora-firstboot']['commit']),
    ]
    drift = False
    for label, path, ours, theirs in rows:
        if theirs.startswith('>='):
            same = aura_key(ours) >= aura_key(theirs[2:])
        else:
            same = ours == theirs
        drift |= not same
        mark = 'ok   ' if same else 'DRIFT'
        print(f'{mark} {label:32} overlay {ours}  alarm-aurora {theirs}  ({path.parent.name})')
    if drift:
        print('\nBump the kernel, aura and U-Boot together, then regenerate their Manifests.')
    return 1 if drift else 0


if __name__ == '__main__':
    sys.exit(main())
