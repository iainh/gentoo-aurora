#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Fail an image build that lacks the basics every Aurora image must have.

Checked against the finished root and, with --esp, the EFI and boot file
systems the installer writes. These are alarm-aurora's and debian-aurora's
checks as https://github.com/nagasrinath/gentoo-aurora reads them for Gentoo
(MIT, Copyright Aurora Silicon), for console images:

  locale        a UTF-8 default that is actually generated
  network       NetworkManager is enabled
  lid           logind suspends on lid close, and sleep is not masked
  power button  a short press suspends and a long one powers off
  ssh           no ssh unit is enabled; remote login is the owner's choice
  units         no unit file or drop-in is executable (systemd warns every boot)
  privileges    sudo, su, passwd and mount are root's and keep their
                set-user-ID bit, and polkit's agent helper can run as root
  portage       the overlay can sync, the profile is Aurora's, binary packages
                come signed from Gentoo's host, and nothing of the build is left
  stage2        kernel updates write Stage 2 and confine GRUB's lookups again
  boot          GRUB finds /boot by file system UUID on the startup disk only
"""
import argparse
import os
from pathlib import Path, PurePosixPath
import re
import stat
import subprocess
import sys

PREAMBLE = 'Aurora: look for this installation only on the disk GRUB started from.'
# systemd, the display managers and localed read /etc/locale.conf; Gentoo's
# login shells read /etc/env.d/02locale (through /etc/profile.env) when
# eselect locale wrote one.
LOCALE_FILES = ('/etc/locale.conf',)
OPTIONAL_LOCALE_FILES = ('/etc/env.d/02locale',)


class Root:
    """Paths inside an image root; absolute symbolic links stay inside it."""

    def __init__(self, root):
        self.root = Path(root)

    def path(self, name, depth=0):
        if depth > 40:
            raise RuntimeError(f'too many symbolic links: {name}')
        current = self.root
        parts = PurePosixPath(name).parts[1:]
        for index, part in enumerate(parts):
            candidate = current / part
            if candidate.is_symlink():
                target = os.readlink(candidate)
                rest = '/'.join(parts[index + 1:])
                if target.startswith('/'):
                    joined = target + ('/' + rest if rest else '')
                else:
                    inside = '/' + str(current.relative_to(self.root)) if current != self.root else ''
                    joined = os.path.normpath(f'{inside}/{target}') + ('/' + rest if rest else '')
                return self.path(joined, depth + 1)
            current = candidate
        return current

    def text(self, name):
        path = self.path(name)
        return path.read_text(errors='replace') if path.is_file() else None


def normalize_locale(name):
    language, _, codeset = name.partition('.')
    codeset, _, modifier = codeset.partition('@')
    codeset = re.sub(r'[^0-9a-z]', '', codeset.lower())
    return f'{language}.{codeset}' + (f'@{modifier}' if modifier else '')


def assignments(text):
    values = {}
    for line in (text or '').splitlines():
        line = line.strip()
        if line.startswith('export '):
            line = line[7:]
        if '=' in line and not line.startswith('#'):
            key, _, value = line.partition('=')
            values[key.strip()] = value.strip().strip('"\'')
    return values


def locale_generated(root, lang):
    name = normalize_locale(lang)
    if name == 'C.utf8' or root.path(f'/usr/lib/locale/{name}/LC_CTYPE').is_file():
        return True
    # locale-gen compiles glibc's locales into the archive.
    archive = root.path('/usr/lib/locale/locale-archive')
    return archive.is_file() and (name.encode() + b'\0') in archive.read_bytes()


def check_locale(root):
    files = LOCALE_FILES + tuple(name for name in OPTIONAL_LOCALE_FILES if root.text(name) is not None)
    for file in files:
        lang = assignments(root.text(file)).get('LANG', '')
        if not re.search(r'\.(utf-?8)(@|$)', lang, re.IGNORECASE):
            return f'no UTF-8 default locale: {file} has LANG={lang or "(unset)"}'
        if not locale_generated(root, lang):
            return f'the default locale {lang} ({file}) is not generated'
    return None


def check_network(root):
    unit = root.path('/etc/systemd/system/multi-user.target.wants') / 'NetworkManager.service'
    if not (unit.is_symlink() or unit.exists()):
        return 'NetworkManager.service is not enabled'
    return None


def logind_files(root):
    """logind.conf and its drop-ins in the order logind reads them; later settings win.

    The first main file found is the only one read. Drop-ins sort by name across the directories;
    one in /etc replaces a vendor drop-in of the same name.
    """
    files = []
    for name in ('/etc/systemd/logind.conf', '/usr/local/lib/systemd/logind.conf', '/usr/lib/systemd/logind.conf'):
        if root.path(name).is_file():
            files.append(root.path(name))
            break
    dropins = {}
    for directory in ('/usr/lib/systemd/logind.conf.d', '/usr/local/lib/systemd/logind.conf.d',
                      '/etc/systemd/logind.conf.d'):
        path = root.path(directory)
        if path.is_dir():
            for item in path.glob('*.conf'):
                dropins[item.name] = item
    return files + [dropins[name] for name in sorted(dropins) if dropins[name].is_file()]


def check_lid(root):
    for path in logind_files(root):
        for line in path.read_text(errors='replace').splitlines():
            found = re.match(r'\s*HandleLidSwitch\s*=\s*(\S+)', line)
            if found and found[1] != 'suspend':
                return f'{path.name} sets HandleLidSwitch={found[1]}'
    units = root.path('/etc/systemd/system')
    for unit in ('sleep.target', 'suspend.target', 'systemd-suspend.service', 'systemd-logind.service'):
        path = units / unit
        if path.is_symlink() and os.readlink(path) == '/dev/null':
            return f'{unit} is masked'
    return None


# Gentoo's OpenSSH units are sshd.service, sshd.socket and sshd@.service;
# Debian's names stay so a unit of either name is caught.
SSH_UNITS = ('sshd.service', 'sshd.socket', 'ssh.service', 'ssh.socket')


def check_ssh(root):
    units = root.path('/etc/systemd/system')
    if not units.is_dir():
        return None
    for wants in sorted(units.glob('*.wants')) + sorted(units.glob('*.requires')):
        for unit in SSH_UNITS:
            path = wants / unit
            if path.is_symlink() or path.exists():
                return f'{unit} is enabled ({wants.name})'
    return None


# Programs that only work set-user-ID root. A file system image keeps the bit,
# but a build or packing step that copies files can drop it, and then every
# password change, su, sudo and user mount fails.
SETUID_ROOT = ('/usr/bin/sudo', '/usr/bin/su', '/usr/bin/passwd', '/usr/bin/mount', '/usr/bin/umount')
SETUID_IF_PRESENT = ('/usr/bin/chfn', '/usr/bin/chsh', '/usr/bin/gpasswd', '/usr/bin/newgrp',
                     '/usr/bin/pkexec', '/usr/bin/fusermount3', '/usr/lib64/misc/ssh-keysign',
                     '/usr/libexec/dbus-daemon-launch-helper')
POLKIT_HELPER = '/usr/lib/polkit-1/polkit-agent-helper-1'
POLKIT_SOCKET = 'polkit-agent-helper.socket'


def setuid_root(path):
    """Whether path is a program that runs as root for every user."""
    status = path.lstat()
    return stat.S_ISREG(status.st_mode) and status.st_uid == 0 and status.st_mode & 0o4100 == 0o4100


def check_privileges(root):
    """Set-user-ID programs are root's and keep their bit; polkit's agent helper can run as root.

    polkitd 127 and later installs polkit-agent-helper-1 without the
    set-user-ID bit on systemd systems: agents reach it through
    polkit-agent-helper.socket instead. With the socket off, libpolkit-agent
    runs the helper directly, which refuses ("needs to be setuid root"), and
    no graphical authentication prompt works.
    """
    for name in SETUID_ROOT + SETUID_IF_PRESENT:
        path = root.path(name)
        if not path.exists():
            if name in SETUID_ROOT:
                return f'{name} is missing'
            continue
        if not setuid_root(path):
            status = path.lstat()
            return f'{name} is not a set-user-ID root program ({stat.filemode(status.st_mode)}, owner {status.st_uid})'
    helper = root.path(POLKIT_HELPER)
    if helper.exists() and not setuid_root(helper):
        unit = root.path(f'/usr/lib/systemd/system/{POLKIT_SOCKET}')
        wants = root.path('/etc/systemd/system/sockets.target.wants') / POLKIT_SOCKET
        if not unit.is_file():
            return f'{POLKIT_HELPER} is not set-user-ID and {POLKIT_SOCKET} is not installed'
        if not wants.is_symlink():
            return f'{POLKIT_HELPER} is not set-user-ID and {POLKIT_SOCKET} is not enabled'
    return None


UNIT_SUFFIXES = ('.service', '.socket', '.target', '.path', '.timer', '.mount', '.automount',
                 '.swap', '.slice', '.scope', '.device')


def check_unit_modes(root):
    for directory in ('/usr/lib/systemd/system', '/usr/lib/systemd/user',
                      '/etc/systemd/system', '/etc/systemd/user'):
        base = root.path(directory)
        if not base.is_dir():
            continue
        for path in sorted(base.rglob('*')):
            drop_in = path.suffix == '.conf' and path.parent.name.endswith('.d')
            if path.is_symlink() or not path.is_file() or not (drop_in or path.suffix in UNIT_SUFFIXES):
                continue
            if path.stat().st_mode & 0o111:
                return f'{directory}/{path.relative_to(base)} is marked executable'
    return None


def config_value(texts, section, key):
    value = None
    for text in texts:
        current = None
        for line in text.splitlines():
            line = line.strip()
            if line.startswith('['):
                current = line
            elif current == section and re.match(rf'{key}\s*=', line):
                value = line.split('=', 1)[1].strip()
    return value


def check_power_button(root):
    texts = [path.read_text(errors='replace') for path in logind_files(root)]
    # An unset HandlePowerKey would power off on a touch meant for Touch ID.
    for key, wanted in (('HandlePowerKey', 'suspend'), ('HandlePowerKeyLongPress', 'poweroff')):
        value = config_value(texts, '[Login]', key)
        if value != wanted:
            return f'logind {key}={value or "(default)"}, not {wanted}'
    return None


def boot_reader(args):
    def read(name):
        # debugfs exits 0 even on lookup/filesystem errors; stderr has a version banner plus errors.
        result = subprocess.run(['debugfs', '-R', f'cat /{name}', args.boot_image],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        errors = [line for line in result.stderr.decode(errors='replace').splitlines()
                  if line.strip() and not line.startswith('debugfs ')]
        if result.returncode != 0 or errors:
            return None
        return result.stdout
    return read


def unhinted_searches(text):
    return [line.strip() for line in text.splitlines()
            if re.match(r'\s*search\b', line) and ('--hint' not in line or '--no-floppy' not in line)]


def check_boot(args):
    # aurora-platform's harden-grub.py, arch flavour: Gentoo's GRUB has
    # Arch's layout (/boot/grub, EFI/BOOT/BOOTAA64.EFI).
    esp, uuid = Path(args.esp), args.boot_uuid.lower()
    fsck = subprocess.run(['e2fsck', '-fn', args.boot_image],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if fsck.returncode != 0:
        summary = next((line.strip() for line in fsck.stdout.splitlines() if line.strip()), f'exit {fsck.returncode}')
        return f'boot filesystem image failed e2fsck: {summary}'
    read = boot_reader(args)
    core = esp / 'EFI/BOOT/BOOTAA64.EFI'
    if not core.is_file():
        return 'EFI/BOOT/BOOTAA64.EFI is missing'
    data = core.read_bytes()
    # grub-install embeds either a partition number or an early
    # "search.fs_uuid <boot>" that falls back to every disk; Aurora's core
    # embeds neither and runs EFI/BOOT/grub.cfg instead.
    if re.search(rb'\((hd\d+)?,gpt\d+\)', data) or uuid.encode() in data.lower():
        return 'the GRUB core names /boot by partition number or by an all-disk search'
    if b'/EFI/BOOT' not in data:
        return 'the GRUB core does not load its configuration from EFI/BOOT'
    stub = esp / 'EFI/BOOT/grub.cfg'
    if not stub.is_file():
        return 'the EFI GRUB stub configuration is missing'
    text = stub.read_text()
    if PREAMBLE not in text or uuid not in text.lower():
        return f'{stub.relative_to(esp)} does not find /boot ({uuid}) by UUID on the startup disk'
    if unhinted_searches(text):
        return f'{stub.relative_to(esp)} has a lookup without a hint: {unhinted_searches(text)[0]}'
    main = read('grub/grub.cfg')
    if main is None:
        return '/boot/grub/grub.cfg is missing'
    if not main.strip():
        return '/boot/grub/grub.cfg is empty'
    if unhinted_searches(main.decode(errors='replace')):
        return f'/boot/grub/grub.cfg has a lookup without a hint: {unhinted_searches(main.decode())[0]}'
    return None


REPO = '/etc/portage/repos.conf/aurora.conf'
PROFILE = '/var/db/repos/aurora/profiles/aurora/minimal'
GENTOO_BINHOST = 'https://distfiles.gentoo.org/releases/arm64/binpackages/'


def ini_sections(text):
    """The sections of a Portage repos.conf or binrepos.conf file."""
    sections, current = {}, None
    for line in (text or '').splitlines():
        line = line.split('#', 1)[0].strip()
        if line.startswith('[') and line.endswith(']'):
            current = sections.setdefault(line[1:-1].strip(), {})
        elif current is not None and '=' in line:
            key, _, value = line.partition('=')
            current[key.strip()] = value.strip()
    return sections


def git(root, *arguments):
    """git in the image's overlay checkout, whoever owns it."""
    location = str(root.path('/var/db/repos/aurora'))
    result = subprocess.run(['git', '-c', f'safe.directory={location}', '-C', location, *arguments],
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return result.stdout.strip() if result.returncode == 0 else None


def check_portage(root, overlay_url):
    repository = ini_sections(root.text(REPO)).get('aurora', {})
    if (repository.get('location'), repository.get('sync-type'), repository.get('sync-uri')) != (
            '/var/db/repos/aurora', 'git', overlay_url):
        return f'{REPO} does not sync /var/db/repos/aurora from {overlay_url} with git'
    # Portage's git sync fails without an upstream branch.
    if git(root, 'rev-parse', '--abbrev-ref', '@{upstream}') != 'origin/main':
        return '/var/db/repos/aurora does not track origin/main, so it cannot sync'
    link = root.root / 'etc/portage/make.profile'
    target = os.path.normpath(os.path.join('/etc/portage', os.readlink(link))) if link.is_symlink() else ''
    if target != PROFILE or not root.path(PROFILE).is_dir():
        return f'/etc/portage/make.profile is {target or "missing"}, not {PROFILE}'
    hosts = {}
    for path in sorted(root.path('/etc/portage/binrepos.conf').glob('*.conf')):
        hosts.update(ini_sections(path.read_text()))
    if not hosts.get('gentoo', {}).get('sync-uri', '').startswith(GENTOO_BINHOST):
        return f'the [gentoo] binary package host is not {GENTOO_BINHOST}'
    for name, values in hosts.items():
        if not values.get('sync-uri', '').startswith('https://'):
            return f"binary package host [{name}] is {values.get('sync-uri')!r}, not https"
        if values.get('verify-signature') != 'true':
            return f'signatures of binary package host [{name}] are not verified'
    features = assignments(root.text('/etc/portage/make.conf')).get('FEATURES', '').split()
    if 'getbinpkg' not in features:
        return "make.conf does not use Gentoo's binary packages (FEATURES=getbinpkg)"
    if 'binpkg-request-signature' not in features:
        return 'make.conf does not refuse unsigned binary packages (FEATURES=binpkg-request-signature)'
    if root.path('/etc/portage/gnupg').exists():
        return "the image carries the build's Portage keyring (/etc/portage/gnupg)"
    for directory in ('/var/cache/binpkgs', '/var/cache/binhost', '/var/cache/distfiles', '/var/tmp/portage'):
        path = root.path(directory)
        if path.is_dir() and any(path.iterdir()):
            return f'build-time files were left in {directory}'
    return None


def check_stage2(root):
    values = {}
    for name in ('/etc/default/update-m1n1', '/etc/default/update-aura'):
        values.update(assignments(root.text(name)))
    for key in ('AURA_UPDATE_DISABLED', 'M1N1_UPDATE_DISABLED'):
        if values.get(key):
            return f'{key} is set, so kernel updates never reach Stage 2'
    if values.get('AURORA_HARDEN_GRUB') != '1':
        return 'AURORA_HARDEN_GRUB=1 is not set, so a kernel update lets GRUB search every disk'
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--root', help='the finished image root')
    parser.add_argument('--overlay-url', help='where the installed system syncs the aurora repository')
    parser.add_argument('--esp', help='the EFI partition contents')
    parser.add_argument('--boot-image', help='the /boot file system image (ext4)')
    parser.add_argument('--boot-uuid', help='the /boot file system UUID')
    args = parser.parse_args()
    if not args.root and not args.esp:
        parser.error('nothing to check: give --root, --esp or both')
    if args.root and not args.overlay_url:
        parser.error('--root needs --overlay-url')
    if args.esp and not (args.boot_uuid and args.boot_image):
        parser.error('--esp needs --boot-uuid and --boot-image')
    checks = []
    if args.root:
        root = Root(args.root)
        checks += [('locale', check_locale(root)), ('network', check_network(root)), ('lid', check_lid(root)),
                   ('power button', check_power_button(root)), ('ssh', check_ssh(root)),
                   ('units', check_unit_modes(root)), ('privileges', check_privileges(root)),
                   ('portage', check_portage(root, args.overlay_url)), ('stage2', check_stage2(root))]
    if args.esp:
        checks.append(('boot', check_boot(args)))
    failures = [(name, problem) for name, problem in checks if problem]
    for name, problem in checks:
        print(f'aurora basics: {name}: {"FAIL: " + problem if problem else "ok"}')
    if failures:
        print('aurora basics: this image is missing basics every Aurora image must have', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
