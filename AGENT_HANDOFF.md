# Copper Linux handoff

Updated: 2026-12-14 (Asia/Calcutta)

## Branch and Git rules

- Current branch: `fix/wifi`, tracking `origin/fix/wifi`.
- PR: [fix/wifi](https://github.com/12hrformat/copperlinux/pull/12), open against `main`.
- Commit `Remove copper-init and make systemd PID 1 [skip ci]` was pushed from PowerShell. The skip marker is on this commit only.
- All Git operations must run in PowerShell. Stage named files only; this checkout contains unrelated untracked scripts and build artifacts.
- The user's explicit direction is to remove `copper-init` completely and make systemd the only PID 1.

## User goals

1. USB live-media boot and persistence work across hardware.
2. Broad in-tree Wi-Fi support with a visible scan/connect/hotspot UI and `iwctl` available.
3. After the first account is created, start network services and a visible login; launch XFCE for that user after login and keep text VTs available.
4. PulseAudio reported that its service would not start; the launchers already contain audio setup, but physical audio has not been verified.

## Current implementation

- `iso/live/init` builds the overlay and directly `switch_root`s to `/lib/systemd/systemd`; no alternate init selector or boot argument remains.
- The old `iso/src-init/copper-init.c` and `/etc/copper-init` source/default are deleted. `build_rootfs` removes any stale cached binary/config, and the systemd stage asserts the binary is absent.
- The ISO build chain stages systemd for every bootable image and links `/sbin/init` to systemd. Console and power paths use agetty and systemctl.
- The tty1 wizard runs before wired DHCP, iwd, NetworkManager, and the login service. NetworkManager is configured to use iwd, and iwd is configured not to compete with NetworkManager for IP/DNS setup. Copper's Wi-Fi helper starts inactive managers through `systemctl`, waits for readiness, and reports scan/service failures. The tty1 login starts XFCE from the new user's Bash profile; tty2 through tty6 remain text logins. A desktop launcher opens Copper's Wi-Fi menu; `iwctl` is available there too.
- `copper-tty-clear.service` now loads the shipped console font before the wizard/login prompt.
- The kernel gate already asserts USB/xHCI/mass-storage/UAS, storage families, and broad WLAN/audio config as built-ins after configuration validation. USB QEMU scenario expects persistence discovery and the systemd PID 1 handover.
- Previous CI runs built an ISO and passed the USB QEMU case, but both failed the SAS1068 SCSI persistence case. A built `mptsas.o` did not prove runtime disk discovery. Do not claim SCSI fixed without a passing SCSI gate.

## Verification so far on this local change

- `tests/kernel-gate.sh`: passed (201 checks), including USB/Wi-Fi/audio built-in assertions and removal testing for each asserted symbol.
- `tests/network-gate.sh`, `tests/bootloader-gate.sh`, `tests/config-gate.sh`, `tests/console-gate.sh`, `tests/font-gate.sh`, `tests/plymouth-gate.sh`, `tests/polkit-gate.sh`, and `tests/shutdown-gate.sh`: passed.
- `tests/systemd-gate.sh`: passed (145 structural checks), including a systemd transaction/cycle check and generated iwd/NetworkManager drop-in checks.
- `tests/systemd-gate-sabotage.sh`: passed after fixing its stale fixture and expected-message mismatches.
- The full `tests/branch-gate.sh` run was stopped during its slow Windows-mounted sabotage copies. Its completed launcher, bootloader, persistence, shutdown, and structural systemd gates passed; the full suite was not completed.
- `git diff --check` and shell syntax checks passed.
- The commit has `[skip ci]`; no fresh ISO build, rebuilt-kernel `olddefconfig` readback, QEMU USB/SCSI/default boot, or physical hardware validation was done in this run.

## Next steps

1. Build a fresh image and verify the actual kernel configuration and ISO contents. Run default, USB, and SCSI QEMU modes; a CD-ROM-only pass is not proof of USB support.
2. Since this commit skips CI, monitor the PR without claiming a new CI image or physical support. If the user wants CI to run, add a later commit without a skip marker.
3. Report hardware limits accurately: no physical USB, Wi-Fi, or audio adapter was tested in this environment, and universal chipset coverage cannot be guaranteed.
