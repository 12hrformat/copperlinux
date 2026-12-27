# Copper Linux — build internals

Everything under `iso/` contributes to a fully from-source Linux distro:

```
iso/build.sh                the whole pipeline, stage by stage
iso/live/init               live initramfs: find medium, overlay, hand off
iso/boot/entries            shared boot entries (id | title | kernel args)
iso/bootloaders/            pluggable bootloader providers (grub is default)
iso/firstboot/copper-firstboot.c   first-boot personalization wizard
iso/systemd/               systemd PID 1 units and boot services
iso/rootfs-overlay/         default /etc for the rootfs
iso/rootfs-overlay/usr/share/udhcpc/default.script   the DHCP lease script
```

## How the pieces fit

A Copper ISO is a `grub-mkrescue` image. It boots like this:

1. GRUB loads `vmlinuz` + `initrd.img` (the unpacked live system).
2. `/init` (a busybox ash script) mounts proc/sys/dev, scans the bus for an
   `iso9660` medium carrying `/boot/copper-media` (that's us; the marker is
   written by the build whatever bootloader packaged the disc), mounts it
   read-only, then stacks a **writable overlay** on top and `switch_root`s
   into the merged tree. The writable layer is a tmpfs unless a disk carrying
   the label `COPPER` is attached — that disk is claimed instead, and that is
   what makes a session survive a reboot.
3. `/lib/systemd/systemd` becomes PID 1. Its units run the first-boot
   account wizard on tty1, then start the network managers and agetty login.
   The user can switch to tty2 through tty6 for text consoles. On the first
   tty1 login, the account's Bash profile starts XFCE.

The overlay is why the session is writable even though the ISO is
read-only. With no `COPPER` disk attached the upper layer is tmpfs
(session-only); the first-boot wizard can format a spare whole disk
(SATA/IDE/SCSI/USB, virtio, Xen, NVMe, SD/eMMC, NVDIMM, DASD) with the
`COPPER` label, or an unused partition beside the live image on the boot USB.
Existing partitions require selecting the partition and typing `ERASE`; the
live boot partition and whole boot device are never offered. `/init` claims a
labeled `COPPER` filesystem as the writable layer on every later boot.

## Getting online

The wired DHCP unit and NetworkManager/iwd services start after the first-boot
account wizard. NetworkManager uses iwd for Wi-Fi; the Copper Wi-Fi launcher
provides a scan/connect/hotspot menu, and `iwctl` is available in a terminal.
The wired DHCP helper:

- finds the first interface in `/sys/class/net` that isn't `lo`, waiting a
  couple of seconds for a cold one to turn up
- raises it with `SIOCSIFFLAGS` directly, so init needs no helper binary
- execs `/sbin/udhcpc -s /usr/share/udhcpc/default.script -b`, explicitly
  selecting Copper's lease script instead of relying on BusyBox's compiled-in
  default path; the client keeps asking in the background and never holds up
  the boot

`udhcpc` calls `usr/share/udhcpc/default.script` on every lease change; that
script assigns the address, installs the default route, and writes
`/etc/resolv.conf` with public resolvers (`1.1.1.1` and `9.9.9.9`) before any
nameservers the DHCP server offered. This keeps a gateway that answers with a
false "name not found" from preventing public package lookup. It turns the
netmask DHCP hands over into a prefix length, guessing /24 when a server
leaves it out — installing a /32 instead would push every packet through the
gateway. If a lease turns up without any nameservers, the fallback resolver
we ship in `rootfs-overlay/etc/resolv.conf` is left in place rather than
replaced with nothing.

`wget` speaks `https://` through busybox's built-in TLS, which encrypts the
connection but does **not** verify certificates — fine for pulling down a
kernel tarball, not something to trust with a password.

Worth checking once you're in:

```sh
ip a                      # did DHCP hand us an address?
ping 1.1.1.1              # raw IP
wget https://example.com  # DNS and TLS together
```

## What ships in the ISO (all compiled from source in `build.sh`)

| piece              | version  | source                                        |
|--------------------|----------|-----------------------------------------------|
| Linux kernel       | latest stable | kernel.org (`iso/kernel.lock`, auto-bumped) |
| musl               | 1.2.5    | musl.libc.org                                 |
| busybox            | 1.36.1   | busybox.net                                   |
| Bash               | distro package | interactive login shell                    |
| coreutils          | 9.5      | ftp.gnu.org                                   |
| grep               | 3.11     | ftp.gnu.org                                   |
| sed                | 4.9      | ftp.gnu.org                                   |
| findutils          | 4.9.0    | ftp.gnu.org                                   |
| diffutils          | 3.10     | ftp.gnu.org                                   |
| tar                | 1.35     | ftp.gnu.org                                   |
| gzip               | 1.13     | ftp.gnu.org                                   |
| xz                 | 5.4.6    | tukaani-project/xz (GitHub releases)          |
| systemd            | distro package | PID 1 and service manager                |
| copper-firstboot   | —        | `iso/firstboot/` (OOBE wizard)                |

Userland is static musl binaries. Kernel config is a curated subset of the
x86_64 defconfig with `MODULES` disabled — the drivers we need are built in.

## Building

Needs a Linux box (or CI) with the source-build toolchain:

```sh
sudo bash iso/build.sh            # everything
sudo bash iso/build.sh kernel     # just one stage (reuses iso/work/)
```

Stages: `kernel | base | tools | copper | rootfs | gui | niri | plymouth |
sudo | systemd | unified | initramfs | iso`.
Each stage skips work that's already done under `iso/work/`, which is how
CI re-runs stay cheap.

No kernel version is hardcoded in the build scripts. `iso/kernel-release.sh`
selects the newest non-EOL stable release from kernel.org's `releases.json`
and checks its tarball SHA-256 against kernel.org's PGP-signed `sha256sums.asc`
using the pinned autosigner key in `iso/kernel-autosigner.gpg`. This follows
the stable channel rather than mainline or longterm-only releases. The current
lock targets Linux 7.3.11. The result is stored in `iso/kernel.lock`; a scheduled
"kernel-bump" workflow refreshes and commits it when upstream cuts a new stable
release, then starts the ISO publish workflow (a token push does not start
other workflows by itself). Run `bash iso/kernel-release.sh --update-lock` to
refresh the lock manually, or `COPPER_KERNEL_AUTO=1 sudo bash iso/build.sh kernel`
to refresh while building. `KREL=X.Y.Z` overrides to one specific upstream
release (also authenticated against the signed manifest).

Two things in the build exist purely to catch trouble early:

- `lint_scripts` runs `sh -n` over `live/init` and the udhcpc lease script.
  Both are read by busybox ash on a machine nobody can log into yet, where a
  typo costs a boot.
- `require_kernel_config` / `require_bb_config` read the `.config` files back
  after kconfig has had its say and fail the build, listing what went
  missing, if an option Copper leans on didn't survive. A kernel with no
  `VGA_CONSOLE` or no `E1000` is a black screen and a dead NIC — much easier
  to catch as a build error.

## Running in VMware

1. Download the `copper-iso` artifact from the build, save as `copper.iso`.
2. VMware Workstation / Player → **New Virtual Machine** → *Custom*.
3. Guest OS: **Linux → Other Linux 6.x kernel 64-bit** (a generic x86_64 baseline).
4. Memory 2 GB, disk 20 GB. The wizard can prepare a separate persistence
   disk; the live init scans supported SATA, IDE, SCSI, USB, virtio, NVMe and
   MMC block devices for its `COPPER` label. A boot USB can also use a separate
   unused partition; choose it and confirm `ERASE`.
5. VM Settings → Network Adapter: leave it on **NAT** (that has a DHCP server
   behind it). Bridged works too if your network hands out leases.
6. VM Settings → CD/DVD → *Use ISO image* → `copper.iso`. Set to boot
   from CD (first boot device).
7. Power on. Pick "Copper Linux" in GRUB. The wizard asks your name /
   username / hostname / passwords / timezone. After setup, log in on tty1 to
   start XFCE; Wi-Fi controls are in the desktop applications menu.

Tip: the screen blanking timer can make the console look unresponsive —
press Enter when prompted, it's waiting for input.

## Current status

- systemd is the only init; the initramfs fails into its rescue shell if the
  systemd payload is missing.
- The DHCP lease script is tested on its own: every valid netmask, the
  malformed ones, and a full run of each lease state against a stub `ip`.
  `HANDOFF.md` lists what that caught.
- `tests/boot-gate.sh` boots the actual ISO in QEMU. Its USB mode checks xHCI
  mass-storage discovery, persistence, and the systemd handover; its CD-ROM
  and SCSI modes remain separate checks.
- Wi-Fi hardware support depends on the adapter's in-tree driver and firmware.
  The image includes a broad set, but not every vendor adapter is supported.
