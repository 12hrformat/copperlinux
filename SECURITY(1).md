# Copper Linux security changes

## 1. Overview and changed files

This document covers the security work in `fix/copper-security`. Compared with `main`, the branch is 13 commits ahead and 1 commit behind. The comparison reports 43 changed files: 31 modified, 11 added and 1 removed. The notes below describe the implementation in this branch and separate tested controls from known gaps.

**Changed files** (`M` = modified, `A` = added, `D` = removed):

```text
M  .github/workflows/build-iso.yml
M  .github/workflows/copper-to-docker.yml
M  .github/workflows/publish-latest-iso.yml
D  AGENT_HANDOFF.md
A  SECURITY.md
M  iso/build.sh
M  iso/copperinstaller/copperinstaller
M  iso/firstboot/copper-firstboot.c
M  iso/live/init
M  iso/network/copper-wifi
A  iso/rootfs-overlay/etc/copper/firewall.nft
A  iso/rootfs-overlay/etc/sysctl.d/99-copper-security.conf
M  iso/rootfs-overlay/usr/bin/ingot
M  iso/sudo/sudoers
M  iso/systemd/copper-console.service
A  iso/systemd/copper-firewall
A  iso/systemd/copper-firewall.service
M  iso/systemd/copper-firstboot.service
M  iso/systemd/copper-network.service
M  iso/systemd/copper-plymouth-quit.service
M  iso/systemd/copper-plymouth.service
M  iso/systemd/copper-seatd.service
M  iso/systemd/copper-tty-clear.service
M  iso/systemd/copper-vmtools.service
M  iso/systemd/copper-zram.service
M  tests/account.sh
M  tests/branch-gate.sh
M  tests/config-gate.sh
M  tests/copperinstaller-gate.sh
A  tests/firstboot-account.sh
M  tests/firstboot-drive.py
M  tests/firstboot-validators.sh
M  tests/ingot-gate.sh
A  tests/ingot-hardening-gate.sh
M  tests/ingot-security-gate.sh
M  tests/iwd-gate.sh
A  tests/live-init-gate.sh
M  tests/persist-sabotage.sh
M  tests/persist.sh
A  tests/rootfs-privilege-gate.sh
M  tests/systemd-gate.sh
A  tests/unit-hardening-gate.sh
A  tests/workflow-gate.sh
```

## 2. Change summary and impact

- **Boot:** systemd is the only PID 1. The initramfs validates persistence devices and falls back to a RAM session when a candidate is unsafe or unusable.
- **Accounts:** first-boot input is validated, existing user and group names are rejected, and passwords are sent to `chpasswd` through stdin.
- **Privileges:** the image build checks setuid/setgid files, file capabilities, account-file permissions and writable system paths before producing the ISO.
- **Ingot:** repository metadata must have a valid detached signature. Package downloads are size-limited, archives are checked before extraction, and installs use rollback data if a transaction fails.
- **Installer:** saved settings no longer contain passwords or Wi-Fi passphrases. Secrets are requested when changes are applied.
- **Host network:** nftables drops unsolicited inbound and general forwarded traffic. Forwarding is limited to wireless hotspot clients; outbound traffic remains allowed.
- **Services and kernel:** systemd units receive sandbox restrictions, while the build checks selected kernel hardening options and the image loads a security-focused sysctl file.
- **CI:** workflow permissions, action pins, checkout credentials, cache keys and artifact handling are checked by a dedicated gate.
- **Tests:** new gates cover persistence validation, rootfs privileges, Ingot archive and transaction handling, service hardening and workflow structure.

## 3. Technical details

### Boot and persistence

`iso/live/init` is the initramfs entry point. It locates the ISO, prepares the writable overlay and hands PID 1 to `/lib/systemd/systemd`. If systemd is missing from the merged root, it stops in a rescue shell. The image does not stage a `copper-init` fallback.

The initramfs raises loopback, makes sure `/dev/null` and `/dev/fuse` have usable modes, mounts devpts and a fresh `/run`, and normalizes `/var/run`. It mounts `/tmp` as a separate tmpfs with `nosuid,nodev,noexec,size=50%`. If that mount fails, the boot log records the failure and the session continues on the overlay without those `/tmp` restrictions.

The `copper.persist=` value is limited to `auto`, `off`, a non-empty `LABEL=`, `UUID=`, `PARTLABEL=`, `PARTUUID=` value, or a `/dev/...` path. Values longer than 256 bytes, whitespace, control characters, traversal, repeated slashes and shell metacharacters are rejected. An invalid value results in a RAM session. An explicit device or identifier is not replaced by a scan of other disks; automatic discovery is used only for `auto` or when no value is supplied.

Persistence is accepted only for the filesystem types `ext4`, `ext3`, `ext2`, `vfat`, `msdos`, `exfat`, `btrfs`, `xfs` and `f2fs`. A device with no reported filesystem type is refused. The writable layer is mounted with `rw,nosuid,nodev`. Symlinked `upper/` or `work/` directories cause the disk to be rejected. The live medium and whole live USB device cannot be used as their own writable layer; a separate child partition may be used.

### First boot and account handling

`iso/firstboot/copper-firstboot.c` validates account, hostname and timezone input before using it. Values are passed as arguments or written directly by the C code rather than interpolated into a shell command. Leading dashes are rejected for values that could otherwise be parsed as command options.

The wizard refuses an existing login (`getpwnam`) and a username that matches an existing group (`getgrnam`). The group check prevents a new account named `wheel` from inheriting the administrator group's GID. The direct account-file path allocates a free GID. Passwords are sent to BusyBox `chpasswd` through stdin, not argv or the environment.

Administrator access is controlled by the `wheel` group. The current prompt defaults to **yes** when Enter is pressed or the answer is blank; the answer is validated, and the account is added to `wheel` only when the resulting answer is yes. The first-boot completion marker, `/etc/copper-firstboot.done`, stores the login name and display name.

The account tests cover account-file integrity, duplicate names, group collisions, administrator selection, input validation and EOF handling. The relevant checks include `tests/firstboot-account.sh`, `tests/account.sh`, `tests/account-gate.sh`, `tests/firstboot-validators.sh` and `tests/firstboot-eof-gate.sh`.

### Root filesystem and privilege checks

Before the ISO is stamped, `iso/build.sh` runs `verify_rootfs_privileges()` against the staged root filesystem. The check requires `usr/bin/sudo` and `usr/bin/su` to be regular root-owned files with mode `4755`. Other setuid/setgid files must match the explicit path-and-mode allowlist. Unexpected privileged files, owners or modes fail the build.

The gate also checks file capabilities. `getcap` must be available and its recursive scan must complete without diagnostics. The only accepted capability is `/usr/bin/ping cap_net_raw=*`. `/etc/shadow` must be a real `0600 root:root` file. `/etc/gshadow` must have the expected root/shadow ownership and mode. `/tmp`, `/root` and `/home` must be real directories with the required ownership and permissions, and world-writable regular files under `/usr`, `/bin`, `/sbin`, `/lib` and `/etc` are rejected.

`security_fingerprint()` hashes each staged path's file type, mode, UID, GID and symlink target. That hash is included in the build stamp, so a permissions or ownership change invalidates a cached image even when file contents have not changed. The privilege gate is exercised by `tests/rootfs-privilege-gate.sh`.

### Ingot package manager

Ingot embeds an RSA-3072 public release key. It verifies detached RSA-SHA256 signatures for `index.json` and every package metadata page before trusting them. Slot 2 is reserved for key rotation and is currently empty. `INGOT_TEST_PUBKEY` is accepted only for a scratch root, never for the live `/` root.

HTTPS is required when Ingot writes to the real root. Loopback HTTP is permitted for scratch-root tests; other HTTP requires `INGOT_ALLOW_INSECURE_HTTP=1` and is still refused for `/`. URL validation rejects userinfo, whitespace and control characters, unsupported schemes, malformed hosts and invalid ports. Redirects are capped at five when the installed `wget` supports that option.

The current limits are 1 MiB for metadata, 8 KiB for signatures, 4 GiB for package payloads and 16 levels of dependency depth. Payload integrity is checked against the SHA-256 value in the signed package metadata; the archive itself is not separately signed.

Archives are unpacked into a private staging directory. Ingot checks for absolute paths, `..` traversal, unsafe link targets, device nodes and disallowed modes. It also checks destination paths and their ancestors for unexpected symlinks before writing. Ownership and modes are normalized before files are installed.

Package changes run as transactions under a manifest lock. Ingot records files before copying, keeps backups, and rolls back partial copies or failed manifest commits. If rollback cannot restore every path, it reports `rollback incomplete`, preserves the recovery workspace and releases the lock. If the manifest commit has already completed, a later signal does not undo the committed installation. The main regression coverage is in `tests/ingot-gate.sh`, `tests/ingot-security-gate.sh` and `tests/ingot-hardening-gate.sh`.

### Installer settings and credentials

`iso/copperinstaller/copperinstaller` stores settings in a mode-`0600` file and replaces the file atomically. Version 2 records use `user-v2` and `network-v2` entries with placeholders such as `prompt` or `none`; passwords and passphrases are not written to the settings file. Legacy unversioned secret fields are scrubbed when loaded and rewritten in the versioned format on the next save. Unsupported or malformed versions and non-regular settings paths are refused.

Credentials are requested when the user selects Start and passed to helper processes through stdin, not argv or environment variables. The Wi-Fi path uses `iwctl`; hotspot setup can use an iwd AP profile or an `nmcli` fallback. The iwd AP profile is created with mode `0600`, and unsafe profile names are rejected. A failed Ingot package install returns a non-zero status and does not print `Start complete.`

### Firewall, sysctl and systemd units

`iso/rootfs-overlay/etc/copper/firewall.nft` creates an `inet filter` table. Input and forward chains use a default-drop policy; output is accepted. Input allows loopback, established/related traffic, selected ICMP and ICMPv6 diagnostics, neighbour discovery, DHCP replies and link-local MLD listener queries. Forwarding is limited to traffic entering through a wireless interface for hotspot clients. This is a workstation ruleset, not a general router policy.

`copper-firewall.service` loads the rules before the network and first-boot services. `copper-network.service` has a requirement on the firewall unit, so a firewall startup failure prevents that network service from starting. The network manager drop-in is also ordered after the firewall and relevant networking services.

`99-copper-security.conf` restricts kernel pointer and dmesg exposure, disables unprivileged BPF and kexec, tightens perf and ptrace access, enables ASLR and protected link/file settings, and disables several IPv4/IPv6 redirect and source-route behaviors. The build checks kernel options including `STRICT_KERNEL_RWX`, `RANDOMIZE_BASE`, `HARDENED_USERCOPY`, `FORTIFY_SOURCE`, stack protectors, strict devmem, seccomp, Yama and nftables support.

The non-console Copper systemd services use restrictions such as `NoNewPrivileges=yes`, `PrivateTmp=yes`, `ProtectHome=yes` where compatible, `ProtectSystem=`, `ProtectKernelTunables=yes` where compatible, `ProtectKernelModules=yes`, `ProtectControlGroups=yes`, `RestrictRealtime=yes` and `LimitCORE=0`. Some services have exceptions because they need to write to `/home`, `/sys` or `/proc/sys`, or need access to sudo and user session paths. `tests/unit-hardening-gate.sh` and the systemd gates check the configured directives and unit relationships.

### CI and build pipeline

The build workflows grant only the permissions they need. Build jobs use `contents: read`; the release-publishing workflow starts with `permissions: {}` and grants its publishing job `actions: read` and `contents: write`. Actions are pinned to full 40-character commit SHAs, and checkout disables credential persistence.

Build caches are scoped to the Git ref. Cache writes run only after successful builds and only when the cache was not already restored. Artifact upload fails if the ISO is missing. The publish workflow downloads the artifact by run ID from the selected successful `main` build. Jobs use `ubuntu-24.04` runners and explicit timeouts. `tests/workflow-gate.sh` checks these workflow rules.

### Test coverage

Run the registered suite from the repository root with:

```sh
sudo bash tests/branch-gate.sh
```

The relevant individual gates include:

| Area | Tests |
| --- | --- |
| Boot and persistence | `config-gate.sh`, `live-init-gate.sh`, `persist.sh`, `persist-sabotage.sh` |
| Accounts and first boot | `firstboot-account.sh`, `account.sh`, `account-gate.sh`, `firstboot-validators.sh`, `firstboot-eof-gate.sh` |
| Rootfs and system services | `rootfs-privilege-gate.sh`, `hardening-gate.sh`, `systemd-gate.sh`, `unit-hardening-gate.sh` |
| Kernel | `kernel-gate.sh`, `kernel-gate-sabotage.sh` |
| Ingot and installer | `ingot-gate.sh`, `ingot-security-gate.sh`, `ingot-hardening-gate.sh`, `copperinstaller-gate.sh`, `iwd-gate.sh` |
| CI workflows | `workflow-gate.sh` |

Some checks require root, a C compiler, `systemd-analyze`, `nft` or QEMU. Skipped checks are reported as skipped and are not counted as passes. CI runs the build and boot gates on its configured Ubuntu runner; a local run without the required host tools cannot establish the same coverage.

### Known limits

- Secure Boot, measured or verified boot, a signed kernel and disk encryption are not implemented. The bootloader and kernel are trusted.
- The Ingot signing key is held outside the repository, but it has no TPM-backed storage. Slot 2 is reserved for rotation; the current image trusts the key in slot 1.
- Package payloads are verified by SHA-256 values in signed metadata. The payload archives do not have separate detached signatures.
- The firewall allows all outbound traffic. It does not provide per-application egress filtering.
- If the hardened `/tmp` mount fails during boot, the system continues without those `/tmp` mount restrictions for that session.
- The systemd sandbox checks are structural; every service has not been exercised under all directives on a running image.
- The nftables ruleset has structural test coverage, but a real `nft -c -f` check is still needed on a host with nftables installed when the ruleset changes.
- The setuid/setgid allowlist is based on expected package modes. A real image build may reveal additional legitimate helpers that need to be reviewed and added explicitly.
- BusyBox `FEATURE_SUID` behavior in the built image has not been fully audited.
- Persistence volumes are not encrypted and remain accessible to anyone with physical access to the disk.

### Recovery and vulnerability reports

For a RAM-only boot, use `copper.persist=off`. If persistence is rejected, check the initramfs log for the filesystem or symlink reason and repair `upper/` or `work/` on the persistence volume before trying again. Use the verbose, debug or initramfs-shell boot entries to inspect boot failures. Systemd is the only init, so there is no `copper-init` fallback to select.

If first boot is stuck because the completion marker is wrong, `/etc/copper-firstboot.done` contains the login name on line 1 and display name on line 2. An existing login cannot be recreated by simply deleting the marker; repair the marker or choose a different login.

Report suspected vulnerabilities privately through GitHub's private vulnerability reporting for `12hrformat/copperlinux` or a private security advisory. Include the affected file or commit, reproduction steps or proof of concept, and the impact. Do not publish exploitable details in a public issue before a fix is available.
