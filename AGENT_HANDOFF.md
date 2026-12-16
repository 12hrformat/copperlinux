# Copper Linux agent handoff

Updated: 2026-12-17 (Asia/Calcutta)

## Current branch and guardrails

- Branch: `fix/wifi`, tracking `origin/fix/wifi`.
- PR: [#12 — fix/wifi](https://github.com/12hrformat/copperlinux/pull/12), open against `main`.
- Latest pushed commit: `4294437` — `Check firmware payload instead of stripped documentation`.
- Use PowerShell for every Git commit and push. Stage named files only.
- Do not cherry-pick Farcrowx's `main` commits; the current SCSI QEMU fix independently adds a WWN to the emulated SAS disk.
- The tree contains unrelated untracked scratch/build outputs. Do not stage them.
- **Uncommitted local diff to inspect before any build/commit:** `git diff -- iso/build.sh` currently adds `usr/share/doc/linux-firmware` and `usr/share/doc/wireless-regdb` back to the required ISO payload list. `4294437` intentionally removed those documentation requirements because the rootfs strips package docs. Do not commit the local diff as-is; check its origin and preserve it only if intentionally wanted.

## User priorities and requirements

1. Make live USB boot and persistence reliable without allowing the boot device to be erased accidentally.
2. Make persistence work on SCSI, SATA, IDE, and USB storage, including the user's same-boot-USB use case.
3. Make broad Wi-Fi support usable with a scan/connect/hotspot menu and `iwctl`; chipsets still depend on kernel drivers and firmware.
4. Investigate the earlier PulseAudio startup report after storage and Wi-Fi.
5. Keep systemd as PID 1, start services after first-user setup, provide visible TTYs, and start the GUI after login.

## Implemented on `fix/wifi`

- Copper-init was removed. The live init switches root directly to systemd; build and readback checks enforce systemd as PID 1.
- The firstboot user is added to `netdev`, and the image defines `netdev`, for iwd's D-Bus policy.
- NetworkManager uses iwd. The Wi-Fi launcher scans/connects and offers hotspot and `iwctl` controls. The build retains broad `linux-firmware` payloads and the regulatory database; it no longer strips vendor firmware directories.
- Live persistence lookup is label-based (`COPPER`), probes `/sys/class/block`, refreshes mdev and retries for up to 30 seconds. It is intended to be bus-independent when the kernel exposes the disk.
- Firstboot enumerates common disk naming families (`sd`, `hd`, `vd`, `xvd`, `nvme`, `mmcblk`, `pmem`, `ubd`, `dasd`) for blank whole-disk persistence. Existing/partitioned storage requires an explicit pick and `ERASE`.
- Firstboot can offer an unused sibling partition on the boot USB. It excludes the ISO partition and entire boot device; formatting that sibling requires an explicit `ERASE`.
- The systemd test fixture now includes `netdev`; the sabotage suite checks that removing it is detected.
- The ISO gate no longer requires `wpa_supplicant`, which the build intentionally removes while configuring the iwd backend. It still requires iwd, firmware directories, and regulatory database files.

## Verification and current CI

- Local `tests/persist.sh` passed under WSL root, including same-USB sibling partition safety and upper discovery.
- Local `tests/iwd-gate.sh`, `tests/systemd-gate.sh`, and `tests/systemd-gate-sabotage.sh` passed.
- `tests/kernel-gate.sh` passed with 219 checks (157 asserted kernel symbols); shell syntax and `git diff --check` passed.
- CI run [49875117415](https://github.com/12hrformat/copperlinux/actions/runs/49875117415) failed because the ISO check required removed `wpa_supplicant`; its checks job was canceled after the systemd fixture lacked `netdev`. Fixed by `e260abc`.
- CI run [49879120902](https://github.com/12hrformat/copperlinux/actions/runs/49879120902) failed because the ISO check required package documentation stripped by the image; fixed by `4294437`.
- CI run [49881360498](https://github.com/12hrformat/copperlinux/actions/runs/49881360498): the build job completed successfully, including ISO creation/upload, default boot, USB mass-storage boot, SCSI persistence, wizard boot, and systemd PID 1 boot. The checks job failed on two stale tests: `persist-sabotage.sh` had exact-text edits for the old blank-disk condition, and `config-gate.sh` expected the old USB persistence wording. Local fixes are in the uncommitted tree: sabotage matches now include `is_partition_device()`, and config gate checks the current "on the boot USB" message. `config-gate.sh` passed locally; rerun `persist-sabotage.sh` and push both fixes before expecting green CI.
- CI's current `--usb` test uses a second USB mass-storage disk as the `COPPER` persistence disk. User preference is persistence on the same boot USB stick; sibling-partition behavior currently has structural persistence tests, not a full QEMU reboot/persistence test.
- There is currently no dedicated QEMU persistence scenario for SATA or IDE. The latest SCSI QEMU scenario passed, but broader bus coverage is still required before claiming all four requested transports are verified.
- No physical USB or Wi-Fi hardware test has been performed. The user confirmed Wi-Fi troubleshooting is in a VM; the VM does not expose the host's radio by default, so a missing WLAN interface there is expected unless a USB/PCI Wi-Fi adapter is passed through. VM virtual Ethernet can still provide internet.
- User reports `iwctl station list` in the VM still shows no device. This does not establish a Copper driver failure: current QEMU/VM configurations provide an emulated Ethernet adapter, not a WLAN radio, so iwd has no station device to list. To test station mode, pass through a USB Wi-Fi adapter or supported PCI WLAN device; otherwise test wired internet over the VM's virtual Ethernet. Do not claim Wi-Fi station mode works in the VM based only on iwd starting.
- A local full ISO build was attempted in WSL but stopped while it was rebuilding the toolchain from scratch. CI is the current actual ISO build/readback evidence.

## Next actions

1. Run `tests/persist-sabotage.sh` after its fixture fix; then commit/push the two stale-gate fixes and inspect the next CI run.
2. Add QEMU `boot-gate.sh` persistence scenarios for SATA and IDE. Add a same-boot-USB sibling-partition persistence/reboot scenario; retain the existing second-USB-disk test, SCSI persistence test, and CD-ROM boot tests.
3. Prove persistence through the normal systemd handover and across reboot for each requested bus; do not infer runtime persistence from disk enumeration alone.
4. Keep the `COPPER` label, boot-device protection, and explicit `ERASE` safeguards. Never auto-format the boot device or an existing partition.
5. Inspect the unstaged `iso/build.sh` diff before modifying or committing; do not stage unrelated artifacts.
6. Use PowerShell for Git operations and push only intended files to `fix/wifi`.
