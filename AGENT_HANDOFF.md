# Copper Linux handoff

Updated: 2026-12-14 (Asia/Calcutta)

## Current state

- Branch: `fix/wifi`, tracking `origin/fix/wifi`.
- PR: [#12 — fix/wifi](https://github.com/12hrformat/copperlinux/pull/12), open against `main`.
- Latest commit: `dbe2e59` (`Update systemd sabotage for serial console`).
- Git operations must be done from PowerShell. This working tree contains unrelated untracked scratch/build files; never stage them with `git add .`.
- Do not cherry-pick Farcrowx's commits from `main`. The SCSI QEMU fix on this branch independently adds a WWN to its emulated SAS disk.

## User requirements

1. Remove Copper-init completely; systemd must be PID 1.
2. Fix physical USB live boot and same-stick persistence without weakening boot-disk protection.
3. Provide a usable Wi-Fi menu with scan/connect/hotspot and `iwctl`; broad chipset support is desired, but cannot be guaranteed for every adapter.
4. Start network services after first-user setup, show a usable login/TTY, and start the GUI after login.
5. Investigate the reported PulseAudio startup failure.

## Implemented on `fix/wifi`

- `iso/src-init/copper-init.c` and `/etc/copper-init` were removed. Live init switches root directly to systemd; build/readback checks require systemd at `/sbin/init` and reject stale Copper-init files.
- Systemd owns first boot, network, login, and power operations. The wizard uses `/dev/console` so serial boot tests can see it; the first-boot unit conflicts with tty1 and serial gettys. User login on tty1 starts XFCE; tty2–tty6 stay available.
- Wi-Fi packages, firmware, regulatory database, and broad built-in kernel driver options are requested. NetworkManager is configured to use iwd. `copper-wifi` starts inactive managers with systemctl and reports failures; desktop entry exposes scan/connect/hotspot/iwctl.
- The boot gate's mptsas SAS1068 disk now has a nonzero WWN, allowing QEMU's controller to enumerate the disk. This is a QEMU test-device fix, not a change to physical storage discovery.
- USB live-media retry, persistence protection/discovery, rescue commands, audio launchers, and other adjacent systemd migration updates are present in the PR.

## Verification

- CI run [#322](https://github.com/12hrformat/copperlinux/actions/runs/49351363205) succeeded: image build, ISO readback, default boot, USB mass-storage boot, SCSI persistence discovery, first-boot wizard visibility, and systemd PID 1 boot all passed. The checks job also passed after the systemd sabotage test was updated for the new serial-getty conflict.
- Earlier CI failures exposed and led to fixes: the SCSI emulated disk lacked a WWN; the serial wizard gate could not see a wizard pinned to tty1; then a sabotage fixture expected the old `Conflicts=` line. Do not report those earlier failures as unresolved on the latest commit.
- Rootless/structural local checks passed: config gate, kernel config gate (201 assertions), systemd gate, network, console/font, bootloader, Plymouth, polkit, and shutdown gates. Systemd sabotage gate passed after its fixture update.
- No physical USB/Wi-Fi/audio device validation has been done. CI QEMU USB success proves the tested virtual xHCI path, not every physical USB controller.

## Newly reported runtime problems — unresolved

User-provided VMware screenshots show the fresh image still has failed units:

- `iwd.service` repeatedly exits with status 1 from `/usr/libexec/iwd`. `NetworkManager.service` then fails its dependency on iwd. The screenshots do not show iwd's stderr or the journal's first failure reason, so the precise cause is not established. Obtain `systemctl status iwd -l` and `journalctl -b -u iwd --no-pager` from the VM before deciding on a fix.
- `systemd-tmpfiles-setup-dev-early.service`, `systemd-tmpfiles-setup-dev.service`, and `systemd-tmpfiles-setup.service` are listed failed. Their logs were not included; inspect `systemctl status` and `journalctl -b -u 'systemd-tmpfiles-setup*'` next. These failures may affect device nodes and services; investigate before claiming runtime health.
- Kernel log reports `regulatory.db` missing and cfg80211 fails to load it. The build currently asserts firmware presence but runtime screenshot shows the regulatory database is absent/unavailable. Verify actual ISO paths/package payload and fix readback assertions.
- Screenshot shows `copper-network.service` started successfully. Do not conflate that wired DHCP service with failed iwd/NetworkManager Wi-Fi units.
- Audio hardware is detected in the screenshot (Ensoniq AudioPCI ENS1371), but working PulseAudio playback is not proven.

## Runtime fixes in the working tree (boot validation still required)

These address the screenshots above; none has been proven in a rebuilt ISO yet:

- tty1 keeps `agetty --noclear`, so boot/systemd messages stay visible. After the wizard writes `/etc/copper-firstboot.done`, `copper-console` autologins that account; before the marker (or if the wizard failed) it falls back to a plain login prompt.
- `/etc/skel/.bash_profile` no longer execs `startxfce`: autologin lands in a shell, and the desktop is opt-in.
- `ping` now comes from `iputils-ping`, with `net.ipv4.ping_group_range = 0 2147483647`, so ordinary users can open ping sockets without sudo.
- iwd gets `/var/lib/iwd` in the image, an `/etc/tmpfiles.d` rule, and a `StateDirectory=iwd` drop-in. NetworkManager no longer `Requires=iwd.service`, so a failed iwd cannot fail NM as well.
- The rootfs stage no longer deletes `regulatory.db`/`regulatory.db.p7s`; the systemd stage installs the database into both firmware roots and the ISO stage asserts it.
- The system accounts the packaged tmpfiles rules expect (systemd-network, systemd-journal, etc.) are now in the overlay's passwd/group/shadow, and the runtime directories are created at build time.
- `tests/iwd-gate.sh` is the standalone iwd gate: rootless source checks by default, optional `--root DIR` tree checks, and it runs from `tests/branch-gate.sh` and the build workflow.

Next actions

1. Fix/verify runtime iwd, NetworkManager, tmpfiles, and regulatory database failures using the missing journal details; add image-build assertions for required installed files/units.
2. Boot a rebuilt ISO in VMware/QEMU and inspect `systemctl --failed`, iwd/NM logs, tmpfiles logs, `rfkill`, Wi-Fi device detection, and audio playback.
3. Keep CI run #322 as a pass for its listed QEMU and gate coverage only; do not claim the screenshot's runtime failures are resolved.
4. Continue to use PowerShell for all Git commits/pushes and stage only named intended files.
