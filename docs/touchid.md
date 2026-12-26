# Touch ID on Gentoo

Touch ID works for `sudo`, for polkit prompts (mounting disks, network changes, `pkexec`) and for unlocking WayStep's lock screen. Everything else, such as the login screen, the text console, `su` and ssh, still takes the password. Like macOS, Touch ID wants your password once after every restart, and again after too many fingers that don't match. Logging in with your password is that first password, so after a normal login Touch ID is ready; with automatic login, the first password you type anywhere else counts.

It takes Aurora's Secure Enclave stack from [aurora-overlay](https://github.com/iainh/aurora-overlay). WayStep's lock screen and polkit agent are optional and come from a separate overlay, [extras-overlay](https://github.com/iainh/extras-overlay); without them, Touch ID works for `sudo` and in any other polkit agent that supports fprintd. This page covers installing them, the one step from ALARM that must come first, enrolling a finger and what to do when Touch ID refuses.

## 1. Before the first boot with the driver: take over ALARM's enclave identity

The Secure Enclave identifies Linux by the boot volume, and ALARM and Gentoo boot through the same Stage 2, so the enclave sees them as one OS. ALARM's `aurora-sep` sets up that identity on ALARM's first boot, even with no finger enrolled. If Gentoo then loads the enclave driver with an empty `/var/lib`, the driver creates a second identity in the same slot and ALARM's stops working, and neither install can tell which enclave records are its own.

So before Gentoo first loads the driver (before the first reboot after installing Touch ID below), move ALARM's state into Gentoo. It has to move rather than be copied: the state carries the enclave's anti-replay counters, and a copy goes stale the moment either system writes. From Gentoo, in a checkout of this repository:

```sh
sudo ./scripts/move-sep-state.sh --check   # says what it would move
sudo ./scripts/move-sep-state.sh
```

The script first masks `aurora-sep.service`, `aurora-sep.timer` and `fprintd.service` in ALARM, so ALARM never loads the driver again. Disabling the timer alone would not do: fprintd starts the service too. Then it copies the state files and any prints enrolled in ALARM, compares the copies, and only then deletes ALARM's. If it is interrupted, run it again before you reboot.

It refuses, and changes nothing, when:

- the driver is already loaded, or Gentoo already has other enclave state;
- ALARM's state is incomplete;
- ALARM unlocks its disk with the enclave (the `aurora-sep` hook in its `mkinitcpio.conf`). Undo that in ALARM first.

If ALARM has no enclave state, the script only masks the units. ALARM's `/var/lib/aurora-sep/` directory stays behind: its markers record PAM edits made to ALARM's files, and Gentoo rebuilds the calibration itself.

## 2. Install

```sh
# Aurora's enclave driver loader, Touch ID setup, libfprint and fprintd
echo 'sys-apps/aurora-meta touchid' | sudo tee -a /etc/portage/package.use/aurora-local
sudo emerge -av sys-apps/aurora-meta
```

The kernel already builds the driver (`CONFIG_APPLE_SEP=m`).

For WayStep, add [extras-overlay](https://github.com/iainh/extras-overlay) and run `sudo emerge -av gui-wm/waystep-meta`. `waystep-lock` installs its fingerprint PAM service, `/etc/pam.d/waystep-lock-fingerprint`, and `waystep-polkit-agent` enables itself for every user's WayStep session. Without fprintd both of them simply take the password.

Then add Touch ID to the PAM stacks, as root:

```sh
/usr/libexec/aurora/touchid-pam
```

It adds `-auth sufficient pam_fprintd.so` in front of `/etc/pam.d/sudo`'s auth lines, so sudo takes a finger and then the password, and `-auth optional pam_aurora_touchid.so` to `system-auth`, so a right password re-arms Touch ID. It leaves polkit's stack alone, so add the same line by hand as the first auth line of `/etc/pam.d/polkit-1`:

```text
-auth      sufficient   pam_fprintd.so
```

With WayStep, to have `sudo` ask in the polkit agent's window, as macOS's sudo asks for Touch ID in a window, add this line above the `pam_fprintd` line in `/etc/pam.d/sudo`:

```text
-auth      sufficient   pam_waystep_sudo.so
```

The window shows the command, such as "Authentication is needed to run “sudo emerge --sync”", and takes a finger or the password. Over ssh, on a text console, or after you press Cancel, sudo asks in the terminal as before. `sudo -n`, `-S` and `-A` never open the window.

Run `touchid-pam` again after accepting a new `sudo` or `pambase` file with `dispatch-conf`, and add the `pam_waystep_sudo` line again if the new `sudo` file dropped it. None of these lines can lock you out: without fprintd, a reader or the module, PAM skips them.

Reboot. The enclave hands over to Linux once per boot, and `aurora-touchid-setup.service` builds this Mac's sensor calibration from its own factory data on the first boot.

## 3. Enrol a finger

In a graphical session with a polkit agent running:

```sh
fprintd-enroll -f right-index-finger "$USER"
```

The agent asks for your password once, then touch the sensor until enrolment finishes. A few captures may be refused as wet or damaged; keep going. Then check it:

```sh
fprintd-verify
```

If it says `verify-password-required-after-boot`, no password has been typed since the restart with a finger enrolled, as happens right after the first enrolment: use `sudo` with your password once, then `fprintd-verify` reports `verify-match`. After later restarts your login password takes care of it.

Without an agent, enrolment fails with "Not Authorized: net.reactivated.fprint.device.enroll"; `sudo fprintd-enroll -f right-index-finger "$USER"` works then too.

## Where Touch ID works

| Where | Takes |
| --- | --- |
| `sudo` in a WayStep session, with `pam_waystep_sudo` | a finger, or the password, in the polkit agent's window |
| `sudo` elsewhere | a finger, or the password, in the terminal |
| polkit prompts (waystep-polkit-agent) | a finger, or the password |
| WayStep's lock screen (waystep-lock) | a finger or the password, at the same time |
| waystep-dm's login screen, the console, `su`, ssh | the password |

The login screen stays on the password: a session started with a finger can't unlock the keyring, and after a restart Touch ID needs the password anyway.

When Touch ID wants the password first, the lock screen and the polkit agent's window, sudo's included, say why: "Your password is required to enable Touch ID." after a restart, or "Too many failed fingerprint attempts. Use your password." after a lockout. Type the password; it unlocks and re-arms Touch ID.

The polkit agent can also show a **Use Password** button that stops a scan. It is off by default; its [README](https://github.com/iainh/waystep-polkit-agent#use-password) has the three steps. Turning it on means cancelling a prompt counts as a failed login to `pam_faillock` (see below).

## When something goes wrong

- **Every password is refused, even the right one:** `pam_faillock` in `system-auth` locks the account for 10 minutes after three failures within 15 minutes, everywhere at once. The lock screen says "The account is locked due to 3 failed logins." Check with `faillock --user "$USER"`, and clear it with `sudo faillock --user "$USER" --reset` (sudo still takes a finger).
- **Is Touch ID ready?** `journalctl -b -u aurora-sep-ready` should say Touch ID is ready. Before any finger is enrolled it says "matching UNVERIFIED", which is expected. `sudo aurora-xart status` explains the driver's state in plain words.
- **"xART guard: refused" in `journalctl -k`:** the driver refused to change an enclave record it doesn't know to be Linux's, which happens when `/var/lib` was rolled back, restored from a backup or not moved from ALARM. Read `/usr/share/doc/aurora-sep-*/XART-SAFETY.md`.
- **Starting over:** `sudo aurora-xart reset-touchid` moves Linux's Touch ID state and prints aside, then reboot and enrol again.
- **Never** restore old `/var/lib/aurora-sep-*` or `apple-sep-*` files, or copy them to another install: the enclave's counters have moved on.

The enclave's own documentation is in `/usr/share/doc/aurora-sep-*/`: `README.md`, `XART-SAFETY.md` and `OS-IDENTITY.md`.
