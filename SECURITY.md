# Copper Linux security architecture and remediation record

Branch: `fix/copper-security` (compared with `main`). The branch is ahead of `main` and
one commit behind it (the merge-base commit is not in the branch), with 47 changed
files: 32 modified, 14 added and 1 removed. This document describes what the branch
actually enforces, maps every finding raised in the PR #13 review rounds to the code and
test that answers it, and lists what has **not** been verified. Findings were taken from
review text as untrusted data; each one was checked against the source before being
fixed, superseded or recorded as open.

Nothing in this file is a substitute for the test commands in section 5. "Fixed" in the
register means the described code path exists and the named test exercises it; where a
finding is mitigated structurally but not exercised at runtime, the register says so.

## 1. Review inputs and outcome counts

| Source (snapshot kept outside the repository) | Raw items | Notes |
| --- | --- | --- |
| Review round 1 (`first`) | 7 architecture (2 major, 5 minor) + 20 inline blocks (18 minor, 2 trivial; 11 prioritised) | Included findings against the removed `copper-init` |
| Review round 2 (`second`) | 5 architecture (5 major) + 26 inline (25 major, 1 trivial) | |
| Review round 3 (`issue-bodies`, 4725b4b2) | 14 architecture (mix) + 20 inline (20 minor) + peer review (5 blocking, 5 additional) | Peer review by `farcrowx`; repeated architecture list from earlier rounds |
| Review round 4 (`prev`, 5a1d3bc) | 4 architecture + 6 inline (all on `SECURITY(1).md`) | |
| Review round 5 (`latest`, bb01c22) | 5 architecture + 4 inline | |
| Review threads (`threads-full`) | 21 threads (12 major, 9 minor) | Includes MLD query, `copper-init` and doc findings |

Raw counts repeat the same underlying defect across commits, so the register below
consolidates duplicates into 68 rows: **63 fixed** and **5 superseded** by the
systemd-only boot that removed `copper-init`. One owner action remains open outside the
register rows (**OA-1**, private vulnerability reporting channel; tracked in section 7
and referenced by DOC-01). Runtime validation, including nftables checks and live
ISO/QEMU runs, is recorded in sections 4 and 5; skipped checks are listed and never
counted as passing.

## 2. Current security architecture

### 2.1 Boot and persistence (`iso/live/init`)

- systemd is the only PID 1. If `/lib/systemd/systemd` is missing from the merged root,
  init stops in the rescue shell; there is no `copper-init` fallback.
- `copper.persist=` accepts only `auto`, `off`, `LABEL=`, `UUID=`, `PARTLABEL=`,
  `PARTUUID=` or `/dev/<name>`. Length, whitespace, control characters, traversal,
  repeated slashes and shell metacharacters are rejected.
- An explicit selector is resolved, not guessed. `PARTUUID=`/`PARTLABEL=` are resolved by
  reading the on-disk GPT/MBR entry for each sysfs partition and verifying the start LBA
  against sysfs; exactly one match is required. An unresolved explicit selector never
  falls back to scanning other disks. Automatic discovery happens only for `auto`/empty.
- The upper device is never the live medium or the whole live USB device; a separate
  partition on the boot stick may be used. `/dev/disk/by-label/COPPER` and `/dev/...`
  symlinks are resolved before the boot-medium check.
- `_upper_mount()` accepts only `ext4 ext3 ext2 vfat msdos exfat btrfs xfs f2fs`, mounts
  with `rw,nosuid,nodev`, and refuses a device that reports **no** filesystem type or any
  other type. `upper/` and `work/` that are symlinks reject the disk.
- `/var/run -> /run` is re-created in the merged root on every boot. `/tmp` is a separate
  tmpfs with `nosuid,nodev,noexec,size=50%` when the mount succeeds; on failure the boot
  logs `could not mount /tmp ...; continuing on the overlay` (documented limit).
- Init writes `/var/lib/copper/live-boot` (0644, via temp name + rename, never through a
  symlinked directory) with exactly five keys: `media=`, `upper=`, `persist=`,
  `persist_state=` (`mounted` or `ram`) and `persist_reason=`. Firstboot validates this
  record (see 2.2) so a RAM session created because a disk was refused never reopens
  another disk for privileged writes.

### 2.2 First boot and accounts (`iso/firstboot/copper-firstboot.c`)

- `read_boot_marker()` opens the live marker with `O_NOFOLLOW`, requires a root-owned
  regular file with no group/other write and a complete, consistent five-key schema, and
  returns `-1` for a malformed record. Any blocked state (`off`, `invalid`, or a
  non-`none` reason such as `unresolved`, `mount-failed`, `rejected`, or malformed)
  makes `offer_persistence()` stop before scanning, listing, formatting or carrying
  answers to a disk.
- Input validation: login names, hostname, timezone, display name and passwords are
  validated in C. The hostname is applied with `sethostname()` and `write_file()`; the
  account/login name and other fields that still pass through `run_quiet()`/`run_capture()`
  (`system()`/`popen()`) are strictly validated first. The default administrator answer
  is **yes** (Enter alone grants `wheel`; the prompt and this document say so).
- A login that already exists (`getpwnam`) or collides with an existing group name
  (`getgrnam`) is refused. New accounts get a free UID/GID and a dedicated private
  primary group (`<name>` or `<name>-privN`), so the account never inherits a privileged
  group such as `wheel`.
- Direct account files are updated under an all-or-nothing read of the whole
  `/etc/passwd`, `/etc/shadow`, `/etc/group`, `/etc/gshadow`; a short read aborts instead
  of replacing a file with a partial copy. A home directory that is a symlink or a
  non-directory is refused before records are published. `/etc/skel` files are copied to
  a temporary name in the new home and renamed only after the copy completes.
- Passwords go to BusyBox `chpasswd` through stdin, never argv or environment; the wizard
  sets `SIGPIPE` to ignore and handles an early `chpasswd` exit. The setup is marked
  complete (`/etc/copper-firstboot.done`, login line 1, display name line 2) only when
  every required password/setup step succeeded.
- Interrupted setups resume: `/etc/copper-firstboot.pending` (root-owned 0600 regular
  file, `O_NOFOLLOW`, exact keys `user`, `uid`, `gid`, `home`) records the in-progress
  account, and a rerun can finish that same account instead of refusing the login.
- Disk blank detection is fail-closed: `disk_has_fs()` reads one sector with `dd` and then
  runs a standalone (non-BusyBox) `blkid`. Only exit 0 with empty output means blank; a
  missing/errored `blkid` (including exit 2), non-empty output, BusyBox wrapper or `dd`
  failure routes to the explicit `ERASE` confirmation or leaves the disk alone.
  `disk_is_copper()` only recognises an existing COPPER label for convenience. Whole-disk
  class names (`sda`, `vda`, `xvda`, `nvme0n1`, `mmcblk0`, `rbd0`, `mmcblk0boot0`, ...)
  are accepted by `is_disk_name()`; hardware partitions such as `mmcblk0rpmb` and `mmcblk0boot0` are not offered.

### 2.3 Firewall, hotspot and units

- `iso/rootfs-overlay/etc/copper/firewall.nft` owns exactly one table,
  `table inet copper`. It runs `add table inet copper; delete table inet copper;` and
  then declares the table, so a restart atomically replaces Copper's table and leaves
  every other table in the namespace untouched. There is no `flush ruleset`.
- Input is default-deny: loopback, established/related, ICMP echo and errors, ICMPv6
  errors/ND/exceptions for extension headers (`meta l4proto icmpv6 icmpv6 type ...`), MLD
  listener queries from `fe80::/10` to `ff02::/16`, DHCP client replies (v4/v6).
  Hotspot DHCP server requests and DNS (UDP/TCP 53) are allowed only on interfaces in
  `@hotspot_ifaces`. The empty `hotspot_ifaces` set (size 8) is not populated by name
  patterns. Forwarding is default-deny plus `iifname @hotspot_ifaces accept`. Output is
  accepted (workstation policy, no egress filtering).
- `iso/systemd/copper-hotspot-auth` (installed `/usr/bin/copper-hotspot-auth`, 0755) is
  root-only, uses fixed `/usr/sbin/nft` and `/usr/bin/nft` paths, validates the interface
  name (`[A-Za-z0-9_.:-]{1,15}`, not `lo`/`all`), and supports `allow`, `deny`, `clear`.
  `allow` adds the interface to the set and fails closed if the Copper table is missing.
  `deny`/`clear` best-effort remove it. `copper-wifi` and `copperinstaller` call it after
  a hotspot is active and on teardown.
- Ordering and dependency: `copper-firewall.service` runs before the network,
  firstboot and console units. `copper-network.service` has `Requires=copper-firewall.service`
  and the NetworkManager drop-in generated by `iso/build.sh` has both
  `Requires=copper-firewall.service` and `After=... copper-firewall.service`, so Wi-Fi
  cannot start if the firewall unit fails. The build's final assertions check both lines.
- `99-copper-security.conf` and the kernel config checks cover pointer/dmesg restriction,
  unprivileged BPF/kexec, perf/ptrace, ASLR, protected links/files, redirects and source
  routing, plus `STRICT_KERNEL_RWX`, `RANDOMIZE_BASE`, `HARDENED_USERCOPY`,
  `FORTIFY_SOURCE`, stack protector, strict devmem, seccomp, Yama and nftables.
- Non-console Copper units carry `NoNewPrivileges=yes`, `PrivateTmp=yes`,
  `ProtectSystem=`, `ProtectKernelModules=yes`, `ProtectControlGroups=yes`,
  `RestrictRealtime=yes`, `LimitCORE=0` and related directives, with documented exceptions
  for units that need `/home`, `/sys`, `/proc/sys`, sudo or session paths.

### 2.4 Installer and secrets (`iso/copperinstaller/copperinstaller`, `iso/network/copper-wifi`)

- Settings live in `/etc/copperinstaller-v2.conf` (mode 0600, atomic temp+rename in the
  same directory). Format: `version|2`, `keyboard|`, `user-v2|name|yes|no|prompt|none`,
  `network-v2|kind|target|prompt|none`, `package|name`. No password or passphrase is ever
  written to the settings file. `COPPERINSTALLER_SETTINGS` overrides the v2 path.
  Symlink or directory destinations are refused.
- The legacy `/etc/copperinstaller.conf` is read-only merged on load; non-empty legacy
  password fields map to `prompt` (the literal value `none` is reserved for v2). Legacy
  plaintext remains on disk until the next successful save, which removes the legacy file.
  The previous installer reads neither the new pathname nor v2 records, so it cannot treat
  placeholders as passwords; keep this installer for a v2 plan.
- `Start` first runs `preflight_secrets()`: every required account password, Wi-Fi
  passphrase and hotspot password is collected (echo off, `stty -g` saved/restored,
  piped input untouched) and stored in the private work directory (0700, 0600 files,
  stdin only) before any live account, keyboard or network change. A failed preflight
  applies nothing. Each completed account password is recorded by changing its state from
  `prompt` to `none` (`mark_user_password_done`), so a retry does not reapply earlier
  users. Applied state is always saved as normalized v2; failed Ingot installs or failed
  steps still save the plan, print a non-zero explanation and never print `Start complete.`.
- `fetch_index()` asks Ingot itself to verify the repository index (`INGOT_REPO=<url>
  ingot index`, URL read from the target's `/etc/ingot.conf`); an unverified/unsigned
  index lists no packages. `IWCTL_BIN`, `NMCLI_BIN`, `HOTSPOT_AUTH_BIN` and `INGOT_BIN`
  are overridable for tests.
- Hotspot and Wi-Fi:
  - iwd AP creation writes a protected profile (0600) with ELL-escaped SSID/passphrase
    (`iwctl_escape`) and starts the profile; a failed activation restores the backed-up
    profile. SSIDs may contain spaces (1..32 bytes, printable, no control chars, no
    path separators/unsafe names) and are validated before the radio mode changes;
    passwords require 8..63 characters.
  - NetworkManager hotspot creation uses a unique candidate profile, activates it by
    UUID with `nmcli --ask connection up uuid <uuid>` (password on stdin, never argv),
    confirms the active UUID, then renames the old profile to a unique backup, renames
    the candidate to `Copper-Hotspot`, deletes the backup and authorizes the hotspot
    interface. Any failure restores the saved profile and removes the candidate.
  - `iwctl` joins wait for `iwctl station <dev> show` to report `connected`, accepting both
    the `State: connected` and the real iwd table columns (`State  connected`).
- Nothing in this tool is a transaction across accounts, keyboard, network and packages;
  see section 4 for the interruption caveat.

### 2.5 Ingot (`iso/rootfs-overlay/usr/bin/ingot`)

- Repository `index.json` and package metadata must carry valid detached RSA-SHA256
  signatures verified against the embedded key (slot 1; slot 2 reserved, empty).
  `INGOT_TEST_PUBKEY` is honoured only in a scratch root (`INGOT_ROOT`).
- HTTPS is mandatory for the real root; loopback HTTP is allowed for tests, other HTTP
  only with `INGOT_ALLOW_INSECURE_HTTP=1` and never for `/`. URL validation rejects
  userinfo, malformed hosts/ports, whitespace/control characters and unsupported schemes.
- **Downloads are bounded while writing**: `download_once()` runs `wget` as a direct
  child with `ulimit -f` (512-byte blocks derived from the payload cap, 4 GiB), polls the
  file size and total wall clock, kills the child and deletes the partial file on
  violation. There is no resume/`--continue`, each attempt starts at zero, and redirects
  are capped at 5 where supported. Declared sizes pass `valid_size()` (digits only, no
  leading zero, at most 10 digits, 1..`MAX_PAYLOAD_BYTES`) and are compared as canonical
  strings after validation. Metadata limits: 1 MiB metadata, 8 KiB signatures, 4 GiB
  payload, depth 16.
- Archives are staged in a private directory after `tar` listing checks: absolute paths,
  `..`, control characters, disallowed types (only regular files, directories and
  relative symlinks), link targets and destination/ancestor symlinks are rejected before
  any live path is touched.
- Installs, updates, rollbacks and removals hold the manifest lock. The lock records its
  owner (PID and start time); `cmd_remove` takes the same lock. The transaction workspace
  is created on the manifest filesystem, and the journal entry is appended **before**
  each displacement (backup move, new file/dir, etc.). Rollback restores regular files
  and symlinks (checking entry existence with `-e`/`-L`, never following the backup) and
  treats a missing backup as failure. The installed record is published by an atomic
  rename of a pending manifest on the same filesystem, and cleanup/rollback decisions
  follow that commit state. A stale lock is recovered only after checking the recorded
  owner is dead; a workspace with incomplete restoration is preserved and reported
  (`rollback incomplete`), never deleted.

### 2.6 Build, rootfs privilege checks and CI

- `iso/build.sh` pins a SHA-256 for every one of the 12 fetched archives
  (`fetch_sha256()`); only HTTPS official GNU/Linux/musl/BusyBox/sudo/coreutils/syslinux
  mirrors are used (no GitHub fallback). Each download goes to `$f.part.$$` under
  `timeout --kill-after=10 "$FETCH_TIMEOUT"` (900 s default) with `wget -t 1 -T 60`,
  verified against the pinned hash before the cache is published, and discarded on
  mismatch. Up to 3 attempts per URL; empty/partial/hash-mismatch diagnostics name the
  URL and reason. A cache hit re-verifies its hash.
- `verify_rootfs_privileges()` runs before the tree hash/stamp: mandatory root-owned 4755
  `/usr/bin/sudo` and `/usr/bin/su`; setuid/setgid inventory collected through `find`,
  sorted with checked producer status and rejected if incomplete; only an explicit
  path+mode allowlist is accepted; `getcap -r` is required and fails on non-zero exit or
  any stderr diagnostic; the only allowed capability is `/usr/bin/ping:cap_net_raw=ep`
  (glob or extra clauses rejected). `/root` and `/home` must be real directories before
  `chown`/`chmod`; `/tmp` is 1777; `/etc/shadow` is 0600 root; `/etc/gshadow` is 0640
  `root:shadow` (0600 root fallback); system directories must be root-owned without
  group/other write; world-writable regular files under system paths are rejected.
  `security_fingerprint()` (type, mode, uid, gid, symlink target) is part of the image
  stamp, so a metadata-only change invalidates a cached tree.
- `assert_shell_scripts_parse()` checks tracked `*.sh` with `bash -n` and the POSIX tool
  list (including `copper-hotspot-auth`) with `dash -n`/`ash`/`busybox`. The `iso` stage
  checks the built image (systemd-only, sysctl, setuid/ownership, nftables rules present,
  niri skeleton) and the cache fingerprint excludes the repo's own files.
- The complete image build is `sudo bash iso/build.sh` in a clean tree (or the CI stage
  order: `kernel`, `base`, `tools`, `copper`, `rootfs`, `gui`, `niri`, `plymouth`, `sudo`,
  `systemd`, `unified`, `initramfs`, `iso`). It must run as root on a filesystem that
  preserves owners/modes (ext4), not on a 9p/drvfs mount.
- Workflows: least-privilege `permissions`, full-length pinned action SHAs,
  `persist-credentials: false`, explicit timeouts, `REF_NAME` passed through `env` and
  used in cache/restore keys, cache save only when the key was not restored, artifact
  upload with `if-no-files-found: error`; publishing grants `actions: read` and
  `contents: write` only in the publishing job and downloads by run ID from a successful
  `main` build.

## 3. Remediation register

Column key: **Sev** = severity in the source; **Source** = `R1` review 1, `R2` review 2,
`R3` issue bodies (4725b4b2), `R4` prev, `R5` latest, `TH` thread, `PR` peer review.
Every "Test" entry names a file that exists in `tests/`.

### Boot and persistence

| ID | Sev | Source | Location | Finding / root cause | Final implementation | Test | Outcome |
| --- | --- | --- | --- | --- | --- | --- | --- |
| BOOT-01 | Minor | R1 | `iso/live/init:_upper_mount` | Empty/untyped filesystem bypassed the type allowlist | Refuse when `blkid` reports no TYPE; only listed fs types mounted `rw,nosuid,nodev` | `live-init-gate.sh`, `persist.sh` | Fixed |
| BOOT-02 | Major | R2 | `iso/live/init:_resolve_part_selector` | `PARTUUID=`/`PARTLABEL=` fell back to scanning unrelated disks | Sysfs + verified GPT/MBR lookup, exactly one match; explicit selector never scans on failure | `live-init-gate.sh` | Fixed |
| BOOT-03 | Minor | R3 | `tests/live-init-gate.sh` | Symlink rejection test only grepped text | Test executes the branch with stub mounts; asserts unmount, `UPPER_DEV` clear, tmpfs selection, rescue on unmount failure | `live-init-gate.sh` | Fixed |
| BOOT-04 | Major | R2, R3 | `init` marker + `copper-firstboot.c:read_boot_marker/offer_persistence` | Firstboot could reopen a disk the initramfs declined | Five-key `/var/lib/copper/live-boot` marker, strict schema/ownership; blocked/off/invalid/malformed stops all disk scan/format/carry | `persist.sh`, `live-init-gate.sh` | Fixed |
| BOOT-05 | Minor | R1 | `SECURITY.md` (doc) | `/tmp` tmpfs fallback not documented | Documented limit (section 2.1); init logs the fallback | doc only | Fixed |
| BOOT-06 | Minor | R3, R4 | `SECURITY.md` (doc) | Missing initramfs-shell setup steps in recovery | Recovery section 6 lists BusyBox `/proc` + applet setup before inspection | doc only | Fixed |

### First boot and accounts

| ID | Sev | Source | Location | Finding / root cause | Final implementation | Test | Outcome |
| --- | --- | --- | --- | --- | --- | --- | --- |
| ACCT-01 | Minor | R1, R3 | `copper-firstboot.c:pending/resume` | Interrupted setup account was refused on rerun | `copper-firstboot.pending` (root 0600, exact keys) + resume path; cleared on completion | `firstboot-account.sh`, `persist.sh` | Fixed |
| ACCT-02 | Minor | R1 | `copper-firstboot.c` account creation | Login matching an existing group inherited that group as primary (sudo bypass) | `getgrnam` collision refused, free GID, dedicated private primary group | `firstboot-account.sh`, `account.sh` | Fixed |
| ACCT-03 | Major | R2 | `create_user`/fallback | Fallback failed after wizard already created the primary group | Private group name search (`-privN`) + `ensure_group` in fallback | `firstboot-account.sh`, `persist.sh` | Fixed |
| ACCT-04 | Major | R2, PR | `copper-firstboot.c:disk_has_fs` | Inconclusive `blkid` treated as blank disk, auto-format risk | `dd` read + standalone `blkid`; only rc 0 + empty = blank; every other outcome prompts `ERASE` | `persist.sh`, `persist-sabotage.sh` (15 cases) | Fixed |
| ACCT-05 | Major | R2, TH | `copper-firstboot.c` home/records | Account records published before home check; fallback used host `/home` | Home symlink/non-dir refused before record writes; fallback binds disposable `/home`; tests bind `/etc` and `/home` | `firstboot-account.sh` | Fixed |
| ACCT-06 | Major | R2 | `copper-firstboot.c` group reader | `/etc/group` could be replaced with a partial read | Whole-file reads with growable buffer; failure aborts before rewrite; large-group fixture | `firstboot-account.sh` | Fixed |
| ACCT-07 | Major | R2 | firstboot completion | Setup could be marked complete with a password not set | Password state recorded only after successful write; `chpasswd` failure fails the step and no done marker | `firstboot-account.sh`, `persist.sh` | Fixed |
| ACCT-08 | Major | R2 | firstboot `chpasswd` pipe | Early `chpasswd` exit killed wizard via SIGPIPE | SIGPIPE ignored, fork/exec + wait status, error path reports failure | `firstboot-account.sh` | Fixed |
| ACCT-09 | Minor | R3 | `copy_skel_into_home` | Failed copy left empty/truncated dotfile | Copy to temp name in home, rename on success, unlink on failure | `firstboot-account.sh` | Fixed |
| ACCT-10 | Minor | R1 | firstboot hostname | Hostname change went through a shell command | `sethostname()` + `write_file("/etc/hostname")`; validated first | `firstboot-account.sh` (validators) | Fixed |
| ACCT-11 | Minor | R1 | firstboot admin prompt | Admin answer not exercised in plain (non-TTY) mode | Plain read path and validation tested via driver `FIRSTBOOT_PLAIN`; blank/Enter documented as yes | `firstboot-account.sh`, `firstboot-drive.py` | Fixed |
| ACCT-12 | Major | R2 | `tests/account.sh` | Test ran in host UTS namespace | Private `unshare --mount --uts --propagation private` | `account.sh` | Fixed |
| ACCT-13 | Minor | R3 | `tests/firstboot-account.sh` | BusyBox stub failure silently fell back to host commands | Stub bind failure exits with fixture error; skipped only when BusyBox absent | `firstboot-account.sh` | Fixed |
| ACCT-14 | Trivial | R2 | `tests/persist.sh` | No regression for bare disk-class names | Compiled predicate exercised against storage/partition names | `persist.sh` | Fixed |

### Firewall, hotspot and services

| ID | Sev | Source | Location | Finding / root cause | Final implementation | Test | Outcome |
| --- | --- | --- | --- | --- | --- | --- | --- |
| NET-01 | Major | R3, R4 | `firewall.nft` | `flush ruleset` / interface-name rule replaced or loosened other policy | Own `table inet copper` only; `add`/`delete`/declare sequence, no global flush; forwarding only via authorized set | `hotspot-gate.sh` (structural + live `nft -c`) | Fixed; `nft -c` and private-netns `nft -f` verified, real-interface flow unverified |
| NET-02 | Minor | R1, R3, R5 | `firewall.nft`, `copper-hotspot-auth`, `copper-wifi` | Hotspot workflow broken; forwarding/DHCP/DNS not scoped to an active hotspot | `hotspot_ifaces` set (size 8) + scoped DHCP/DNS input + scoped forward; root helper allow/deny/clear; callers authorize after activation and clear on stop | `hotspot-gate.sh`, `iwd-gate.sh`, `copperinstaller-gate.sh` | Fixed; ruleset loads in private netns, real-interface flow unverified |
| NET-03 | Major | R1, R2, R3, R5 | `iso/build.sh` NM drop-in, `copper-network.service` | Firewall was only ordered before/needed by wired path; failed firewall did not stop NetworkManager | `Requires=copper-firewall.service` + `After=` in NM drop-in; `Requires=` in `copper-network.service`; build final assertions check both | `unit-hardening-gate.sh`, `iwd-gate.sh`, `build.sh` | Fixed |
| NET-04 | Minor | R1, TH | `firewall.nft` ICMPv6 rule | `ip6 nexthdr` missed ICMPv6 after extension headers; MLD query absent | Rule uses `meta l4proto icmpv6 icmpv6 type {...}`; separate link-local MLD listener query rule | `hotspot-gate.sh` | Fixed; `nft -c` and private-netns `nft -f` verified |

### Installer, hotspot setup and secrets

| ID | Sev | Source | Location | Finding / root cause | Final implementation | Test | Outcome |
| --- | --- | --- | --- | --- | --- | --- | --- |
| INST-01 | Major | R1, R4, R5 | `copperinstaller:load_settings/persist_settings` | Same-path v2 save could be misread by old installer as literal passwords | New pathname `/etc/copperinstaller-v2.conf` with `version|2`; legacy file merged read-only and removed on save; v2 records use `prompt|none` | `copperinstaller-gate.sh` | Fixed |
| INST-02 | Minor | R4 | installer legacy migration | Doc implied secrets never remain on disk | Doc and code state legacy plaintext persists until next successful save removes the file | doc + `copperinstaller-gate.sh` | Fixed |
| INST-03 | Minor | R3 | `create_user` caller | v2 `none` for a new account demanded a password instead of locking it | Empty password passed for `none`; new account stays locked; `prompt` still asks | `copperinstaller-gate.sh` | Fixed |
| INST-04 | Minor | R3 | `normalize_settings` | Legacy literal password `none` mapped to v2 `none` | Every non-empty legacy password maps to `prompt`; `none` reserved for v2 | `copperinstaller-gate.sh` | Fixed |
| INST-05 | Minor | R1 | `persist_settings` | Directory/symlink destination accepted | Refuse symlink/directory, temp in same directory, chmod 0600, atomic `mv -f` | `copperinstaller-gate.sh` | Fixed |
| INST-06 | Major | R2 | `apply_settings`, `preflight_secrets` | Start could print complete with password unapplied or Ingot failed; prompts left stale | Preflight collects all secrets before changes; per-step status; prompt state only cleared after success; normalized v2 always saved; non-zero exit and explicit message, never `Start complete.` on failure | `copperinstaller-gate.sh` | Fixed |
| INST-07 | Minor | R3, R5 | Start-time prompts | Interrupt at a later account prompt left earlier changes with no progress record | Preflight before any change; completed user marked `prompt -> none`; retry applies only remaining work (interruption still leaves earlier applied changes; re-running Start reconciles) | `copperinstaller-gate.sh` | Fixed (reconciled on retry) |
| INST-08 | Minor | R1 | `fetch_index`, Start/Ingot | Installer listed packages from an unverified index and ignored Ingot failure | Index fetched through `INGOT_REPO=<url> ingot index`; repo URL read from target `/etc/ingot.conf`; Ingot failure marks Start failed after saving settings | `copperinstaller-gate.sh` | Fixed |
| INST-09 | Major | TH, R3 | `iwctl_ap_start` | `iwctl ap start` cannot take passphrase on stdin; AP creation failed | Protected 0600 iwd profile with ELL-escaped SSID/passphrase, start profile, backup/restore on failure | `iwd-gate.sh`, `copperinstaller-gate.sh` | Fixed |
| INST-10 | Major | TH, R3 | `nmcli_hotspot_start` | `nmcli device wifi hotspot --ask` discarded the selected password | Unique candidate profile; `nmcli --ask connection up uuid` with password on stdin; active UUID confirmed; old profile backed up, candidate renamed, rollback on failure | `copperinstaller-gate.sh` | Fixed |
| INST-11 | Major | TH | `iwctl_connect`, `iwctl_station_connected` | Piped iwctl returned success before join completed | Wait for station `show` to report connected; accepts `State: connected` and table-column output | `iwd-gate.sh`, `copperinstaller-gate.sh` | Fixed |
| INST-12 | Minor | R3 | `tests/copperinstaller-gate.sh` | `iwctl` fixture used a colon format real iwd never prints | Fixture uses real iwd 2.14/2.15 table rows for connected/disconnected | `copperinstaller-gate.sh` | Fixed |
| INST-13 | Minor | R2, R3 | iwd profile writer | Unescaped values broke profile parsing | `iwctl_escape` encodes ELL values before writing passphrase/SSID | `iwd-gate.sh` | Fixed |
| INST-14 | Minor | R2, R3 | Wi-Fi/hotspot replacement | Old NM profile removed before replacement worked; failed activation lost AP | Candidate profile kept until active; rename to unique backup then to `Copper-Hotspot`; restore on failure | `copperinstaller-gate.sh` | Fixed |
| INST-15 | Minor | R3 | hotspot SSID filter | Valid SSID with spaces rejected and mode switched before validation | Printable 1..32-byte SSID incl. spaces accepted; unsafe names rejected before mode switch; password 8..63 | `iwd-gate.sh`, `copperinstaller-gate.sh` | Fixed |
| INST-16 | Minor | R3 | hotspot prompts in `copper-wifi` | Interrupt left terminal echo off | `stty -g` saved when stdin is a TTY, restored by EXIT/HUP/INT/TERM traps; piped input untouched | `iwd-gate.sh` | Fixed |
| INST-17 | Minor | R3 | `tests/copperinstaller-gate.sh` | Failed-Ingot test could pass without Start saving settings | Fixture starts legacy, asserts v2 file exists after failed Start | `copperinstaller-gate.sh` | Fixed |
| INST-18 | Minor | R2 | AP password replacement | Failed activation replaced saved AP password | Candidate/backup rollback restores the saved profile/password | `copperinstaller-gate.sh` | Fixed |

### Ingot

| ID | Sev | Source | Location | Finding / root cause | Final implementation | Test | Outcome |
| --- | --- | --- | --- | --- | --- | --- | --- |
| ING-01 | Major | R1, R2, R3, R5 | `ingot:txn_apply`, `rollback_txn`, `preserve_or_remove_txn` | Originals displaced before journal entry / failed restore ignored and workspace deleted | Journal appended before every displacement; rollback checks entry existence (`-e`/`-L`) without following; failed restore reports `rollback incomplete` and preserves workspace | `ingot-gate.sh`, `ingot-hardening-gate.sh` | Fixed |
| ING-02 | Minor | R3, R4 | `ingot:rollback_txn` | Symlink backups skipped by `-f` test, live path left absent | Existence test accepts dangling/relative symlink backups; restores by rename | `ingot-hardening-gate.sh` (`symlinkrestore`) | Fixed |
| ING-03 | Major | R3, R4, R5 | `ingot` manifest lock | No live-owner info; dead owner left permanent lock | Lock records PID + start time; dead-owner check; stale lock recovered; active owner blocks | `ingot-hardening-gate.sh`, `ingot-gate.sh` | Fixed |
| ING-04 | Major | R2, R3 | `ingot` manifest publish | Pending manifest/temp on different fs; cleanup undid payload after record publish | Manifest workspace on manifest filesystem; atomic rename; cleanup follows commit marker | `ingot-hardening-gate.sh` (`commitpkg`, `dbpath`) | Fixed |
| ING-05 | Major | R2, R3 | `ingot:cmd_remove` | Removal ran outside manifest lock while update/rollback held it | `cmd_remove` takes the manifest lock; no concurrent remove/update | `ingot-hardening-gate.sh` (`removelock`) | Fixed |
| ING-06 | Major | R2 | `ingot:download_once` | `wget` wrote unlimited bytes before size check (disk DoS) | Direct-child `wget` with `ulimit -f` cap, size/wall-clock poll, kill + delete partial; no resume; redirect cap | `ingot-hardening-gate.sh` (`overcap`, `slowpkg`) | Fixed |
| ING-07 | Minor | R3 | `ingot:valid_size` | Huge declared size overflowed shell comparison | Length-bounded canonical decimal (`<=10` digits, 1..4 GiB); string equality after validation | `ingot-hardening-gate.sh` (`sizehuge`, `leadzero`, `sizebad`) | Fixed |
| ING-08 | Minor | R2, R3 | `ingot` workspace/lock | Reused recovery workspace name; lock stayed held after cancellation | Unique `mktemp` workspace; traps release lock; owner-checked recovery | `ingot-hardening-gate.sh` | Fixed |
| ING-09 | Minor | R3 | `ingot` manifest read | Old manifest read before lock | Manifest read after lock acquisition | `ingot-gate.sh`, `ingot-hardening-gate.sh` | Fixed |
| ING-10 | Minor | R3 | `ingot:txn_apply` | Rollback missed a new file whose copy failed partway | Journal `new` entry recorded before copy; partial removed on rollback | `ingot-hardening-gate.sh` (`partialpkg`) | Fixed |
| ING-11 | Minor | R3 | `tests/ingot-hardening-gate.sh` | Rejected archive test did not prove target stayed clean | Rejection loop asserts no payload files in target and no `.txn.*` under `var/lib/ingot` | `ingot-hardening-gate.sh` | Fixed |
| ING-12 | Minor | R3 | `tests/ingot-hardening-gate.sh` | Inherited `INGOT_ALLOW_INSECURE_HTTP` made default-policy check vacuous | `unset INGOT_ALLOW_INSECURE_HTTP` at start; override set only in opt-in case | `ingot-hardening-gate.sh` | Fixed |

### Build, rootfs checks and CI

| ID | Sev | Source | Location | Finding / root cause | Final implementation | Test | Outcome |
| --- | --- | --- | --- | --- | --- | --- | --- |
| BUILD-01 | Major | R3, R5 | `iso/build.sh:fetch` | Extra mirrors/GitHub fallbacks supplied unauthenticated build inputs | Pinned SHA-256 for all 12 archives (`fetch_sha256`); HTTPS official mirrors only, no GitHub fallback; hash verified before cache publish, mismatch discarded; cache hit re-verified | `fetch-gate.sh` | Fixed |
| BUILD-02 | Minor | R5 | `iso/build.sh:fetch` | `-T 60` bounded each read, not the whole transfer | `timeout --kill-after=10 "$FETCH_TIMEOUT"` (900 s default) around each `wget -t 1 -T 60` attempt; up to 3 retries per URL | `fetch-gate.sh` | Fixed |
| BUILD-03 | Minor | R1 | `iso/build.sh:verify_rootfs_privileges` | Incomplete setuid/setgid inventory could pass | `find` + sort producer status checked; incomplete inventory refused; mandatory entries re-asserted | `rootfs-privilege-gate.sh` | Fixed |
| BUILD-04 | Minor | R1, R3, R5 | `iso/build.sh:verify_rootfs_privileges` | Failed `getcap` read treated as no capability; prefix glob accepted extra ping clauses | `getcap -r` required, non-zero exit or stderr diagnostic fails; only exact `usr/bin/ping:cap_net_raw=ep` accepted | `rootfs-privilege-gate.sh` | Fixed |
| BUILD-05 | Minor | R1 | `iso/build.sh:build_iso` | `chown`/`chmod` on staged `/root` or `/home` followed a symlink before verification | Both must be real directories (not symlinks) before any metadata change | `rootfs-privilege-gate.sh`, `build.sh` | Fixed |
| CI-01 | Minor | R1, R2 | `.github/workflows/*.yml` | Ref name interpolated into cache keys; restore step cache key not reused; permissions/pins/credentials | `REF_NAME` env; cache/restore keys use `${{ env.REF_NAME }}`; least privilege permissions, pinned SHAs, `persist-credentials: false`, timeouts, upload error on missing artifact | `workflow-gate.sh` | Fixed |

### Documentation, tests and superseded findings

| ID | Sev | Source | Location | Finding / root cause | Final implementation | Test | Outcome |
| --- | --- | --- | --- | --- | --- | --- | --- |
| DOC-01 | Minor | R3, R4, TH | `SECURITY.md` | File named `SECURITY(1).md`; doc overstated replay/size/account/default claims; missing recovery steps | Renamed to `SECURITY.md` (git rename); rewritten to match code, including admin default yes, legacy secret persistence, bounded transfer vs 4 GiB acceptance, account-name validation before `system()/popen()`, existing-login recovery, five-key marker | doc; `branch-gate.sh` records skipped `systemd-gate.sh` as SKIPPED | Fixed (private channel open, see OA-1) |
| DOC-02 | Minor | R3 | `tests/firstboot-drive.py`, `persist-sabotage.sh` | Wizard timeout could count as caught sabotage; non-finite timeout accepted; PTY timeout could pass | Driver rejects non-numeric/non-finite/non-positive timeout, kills child and exits 4; sabotage requires the expected message (a timeout never matches) | `persist.sh`, `persist-sabotage.sh` | Fixed |
| DOC-03 | Trivial | R1, R2, TH | test harness | Session/env fixtures, mktemp check, disposable `/etc`/`/home` in wizard tests, `rootfs-privilege-gate.sh` mktemp | `firstboot-account.sh` binds `/etc` and `/home`; `rootfs-privilege-gate.sh` checks `mktemp || exit 1`; session env retained in harness | suite | Fixed |
| SUP-01 | Minor | R1 | `iso/src-init/copper-init.c` | tty3 getty retry after fork failure | `copper-init` removed; systemd is the only PID 1 (systemd/agetty handles tty3) | `config-gate.sh`, `systemd-gate.sh` | Superseded (removed) |
| SUP-02 | Minor | R1 | `iso/src-init/copper-init.c` | Refreshed session `HOME`/cwd mismatch | Same: no custom session launcher remains | `config-gate.sh` | Superseded (removed) |
| SUP-03 | Minor | R1 | `iso/src-init/copper-init.c` | Failed sysctl write reporting in custom init | Custom init removed; sysctl applied by systemd-sysctl from `99-copper-security.conf` | `unit-hardening-gate.sh` | Superseded (removed) |
| SUP-04 | Major | TH | `iso/src-init/copper-init.c:1979` | Security misconfiguration in custom init | Custom init removed | `systemd-gate.sh` | Superseded (removed) |
| SUP-05 | Minor | R1 (arch) | BusyBox boot path | `copper-init` logged firewall failure and still started networking | Boot path removed; both systemd network paths require the firewall | `unit-hardening-gate.sh` | Superseded (removed) |

## 4. Unperformed or environment-limited validation

- **nftables runtime**: `nft -c -f iso/rootfs-overlay/etc/copper/firewall.nft` passes
  on the test host (nftables 1.0.9-1ubuntu0.2), and `unshare -n nft -f ...` loads
  `table inet copper` into a private network namespace with the host tables unchanged
  before and after. `tests/hotspot-gate.sh` reports 37 passed, 0 skipped, including the
  live `nft -c` check. A separately exercised `systemctl start copper-firewall.service`
  and hotspot allow/deny/clear over real interfaces were not run. The default
  `tests/boot-gate.sh` boot brings up `copper-network.service`, which `Requires=`
  `copper-firewall.service`, but the boot transcript does not print the firewall unit's
  own status.
- **Full ISO build and QEMU boot**: clean-cache build and all five QEMU modes passed;
  see section 5 for the exact commands and results.
- **Runtime systemd sandboxes**: `unit-hardening-gate.sh`, `systemd-gate.sh` and
  `systemd-gate-sabotage.sh` check unit text and run chrooted `systemd-analyze` where
  available; no service was exercised under its full sandbox on a booted image.
- **Real block-device paths**: persistence and firstboot tests use stubbed `dd`/`blkid`/
  `mount` and fixture sysfs trees; they do not partition real disks.
- **Runtime hotspot/Wi-Fi**: iwd/NetworkManager flows are exercised through stubbed
  `iwctl`/`nmcli`; no real AP or station join was performed here.

## 5. Verification results

Recorded from the last complete run of each check on the branch, on 2026-12-19 (UTC),
on Ubuntu 24.04 (WSL2, 12 vCPU, gcc 13, bash 5.2.21, nftables 1.0.9-1ubuntu0.2) and
on GitHub Actions `ubuntu-24.04`. Root-required scripts ran as root.

| Check | Result |
| --- | --- |
| `bash -n` (62 shell files), `dash -n` (40 POSIX files), `gcc -std=c11 -Wall -Wextra -Werror` firstboot, `python3 -m py_compile` | PASS: no syntax or compile errors |
| `tests/live-init-gate.sh` | PASS: 89 checks |
| `tests/persist.sh` (root) | PASS: 118 checks |
| `tests/persist-sabotage.sh` (root, 15 cases) | PASS: 15/15 planted defects caught (parallel batches; ~6.6 min at 8 jobs, default 4 in CI) |
| `tests/firstboot-account.sh` (root) | PASS: 45 checks |
| `tests/account.sh` / `tests/account-gate.sh` (root) | PASS: 15 checks / 3 sabotages proved |
| `tests/copperinstaller-gate.sh` | PASS: 123 checks |
| `tests/iwd-gate.sh` | PASS: 56 checks |
| `tests/fetch-gate.sh` | PASS: 25 checks, 0 skipped |
| `tests/hotspot-gate.sh` | PASS: 37 checks, 0 skipped (live `nft -c` included) |
| `tests/unit-hardening-gate.sh` | PASS: 201 checks |
| `tests/workflow-gate.sh` | PASS: 26 checks |
| `tests/rootfs-privilege-gate.sh` | PASS: 22 checks |
| `tests/config-gate.sh` | PASS: 185 checks |
| `nft -c -f iso/rootfs-overlay/etc/copper/firewall.nft`; `unshare -n nft -f ...` + `nft list table inet copper` | PASS: syntax accepted; table, `hotspot_ifaces` set and policy-drop chain loaded in a private netns; host tables unchanged |
| `tests/branch-gate.sh` (full, root) | PASS: 35 gates passed, 1 skipped (`plymouth-gate.sh`: 21 checks ran, 2 skipped because no `plymouthd`/`strings` on the host), 0 failed; 18m05s |
| Clean-cache full build + ISO (`iso/build.sh`) | PASS (rc=0): `copper.iso` 2,236,370,944 bytes; SHA-256 `95561db7a95a30307938adaad2d930bdf90fdd9142b618095b1f8c26a95da980` |
| QEMU boot / network / persistence (`tests/boot-gate.sh`, KVM) | PASS (rc=0 each): default `grub` (systemd PID 1, iwd, DHCP), `--usb`, `--scsi`, `--serial`, `--systemd`; 1m48s total |
| GitHub Actions `build` job (push and PR runs, final head) | PASS: full build, ISO artifact upload and all five QEMU boot checks (run logs linked from PR #13 checks) |
| GitHub Actions `checks` job (push and PR runs, final head) | PASS: executable-file check and full `tests/branch-gate.sh` (run logs linked from PR #13 checks) |

The ISO build and boot ran on the same image-affecting files as the final head; the
later test and documentation changes do not alter the image.

## 6. Recovery procedures

- **Persistence rejected / RAM session**: read `/var/lib/copper/live-boot`; that record
  shows `persist=<kind>`, `persist_state=ram` and `persist_reason=<reason>`. Boot with
  `copper.persist=off` for a forced RAM session. If the reason is `rejected`, repair
  `upper/`/`work/` (remove symlinks) or the filesystem type on the persistence disk and
  retry. Firstboot will not offer or touch another disk after a blocked/malformed marker.
  The verbose and debug boot entries keep the log visible; the initramfs shell entry does
  not run `/init`, so mount proc and install BusyBox applet links first:
  `busybox mount -t proc proc /proc` and `busybox --install -s /bin` (or invoke applets as
  `busybox <applet>`), then inspect `/mnt` or the logs.
- **First boot marker**: `/etc/copper-firstboot.done` line 1 is the login, line 2 the
  display name. The wizard refuses an existing login; repair or remove the marker to
  re-run for a different login. If a previous run was interrupted after creating the
  account, `/etc/copper-firstboot.pending` records `user`, `uid`, `gid`, `home` and a
  rerun of the wizard with the same login resumes that account. Unknown keys, wrong
  owner/mode or a symlinked marker/pending file are rejected as malformed.
- **Interrupted Ingot transaction**: check the manifest lock and transaction workspace
  under the manifest directory (`/var/lib/ingot` for `/`; `INGOT_ROOT` for scratch
  roots). Confirm the recorded owner process is gone before clearing a stale lock.
  Preserve any workspace that `ingot` reported as `rollback incomplete`; reconcile the
  live files with the installed record manually before removing it. Retrying does not
  throw the workspace away.
- **Installer/hotspot**: keep the new installer for a version 2 plan; the previous
  installer does not read `/etc/copperinstaller-v2.conf`. After a failed NetworkManager
  hotspot replacement, inspect profiles with `nmcli connection show`; the saved profile
  was restored by rename. `copper-hotspot-auth clear` (or `deny <iface>`) removes
  hotspot authorization from the Copper table; `allow` fails closed if the table is not
  loaded.
- **Firewall coexistence**: Copper only manages `inet copper`; independent tables set by
  an administrator or another package remain in place across Copper firewall restarts.
  Copper does not filter outbound traffic or add egress rules.

## 7. Limitations and owner actions

Limitations:

- No Secure Boot, signed kernel, measured boot or disk encryption. Bootloader/kernel are
  trusted, and persistence volumes are readable by anyone with physical access.
- Ingot payloads are authenticated by SHA-256 from signed metadata; the archives
  themselves have no detached signature. Signing key lives outside the repository with
  no TPM-backed storage; slot 2 is reserved and empty.
- Outbound traffic is accepted; no per-application egress filter.
- `/tmp` hardening is best effort: if the tmpfs mount fails the session continues on the
  overlay, and that failure is logged.
- The setuid/setgid allowlist reflects expected package modes; a real image build may
  reveal new legitimate helpers that must be added explicitly. BusyBox `FEATURE_SUID` was
  not audited.
- Installer application is not a single transaction across accounts, keyboard, network
  and packages. An abort after preflight can leave earlier applied changes; the v2 plan
  records completed password changes (`prompt -> none`) so a retry does not repeat them,
  but the operator should inspect state after an aborted Start.
- Ingot's stale-lock recovery is a liveness check, not a full reconciliation: a dead
  owner can be confirmed, but files must still be matched against the installed record
  when a workspace was preserved.
- Persistence/firstboot/Wi-Fi tests use fixtures and stubs; real hardware and
  real-interface hotspot flow were not exercised. `nft -c` and a private-netns
  `nft -f` load pass, and the default boot mode brings up `copper-network.service`
  (which `Requires=copper-firewall.service`), but the firewall unit's own status was
  not separately asserted during that boot.
- The old installer cannot resume a v2 plan; only keeping the new installer prevents
  silent skipping of v2 account/network records.

Owner actions:

- **OA-1 (open):** enable GitHub private vulnerability reporting for
  `12hrformat/copperlinux` (Settings -> Security -> Private vulnerability reporting) or
  provide a private contact address. The review API reported it disabled; until then
  this policy has no working private channel. Do not use a public issue for exploitation
  details; report through GitHub's private vulnerability reporting once enabled.
- Publish detached signatures for repository metadata (already required by Ingot) and
  consider signing payload archives in addition to hash pinning.
- On a real image/hardware, run `systemctl start copper-firewall.service` and exercise
  the hotspot allow/deny/clear path on real interfaces (host `nft -c` and private-netns
  `nft -f` already pass).
