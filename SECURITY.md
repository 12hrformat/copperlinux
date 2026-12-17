# Copper Linux security model

This document describes the security architecture, threat model, controls and
limitations of Copper Linux (`12hrformat/copperlinux`). It reflects the state of
branch `fix/copper-security` and the code shipped in this repository, not
aspirational features.

## 1. Scope and architecture

Copper Linux is a live x86_64 desktop image with **systemd as its only PID 1**.
There is no second init and no busybox init fallback; the boot entry list always
renders "systemd is the only init and always owns PID 1".

The boot path is:

1. `/init` in the initramfs (`iso/live/init`) finds the Copper ISO, builds a
   writable overlay (RAM tmpfs or a COPPER-labelled persistence disk), prepares
   `/run`, `/tmp` and `/var/run`, writes `media=` and `upper=` to
   `/var/lib/copper/live-boot`, then runs
   `exec /bin/busybox switch_root /mnt/merged /lib/systemd/systemd`. If systemd
   is missing from the merged root, the init stops in a rescue shell instead of
   silently booting another init.
2. Copper's services are plain systemd units under `/etc/systemd/system`
   (sources in `iso/systemd/`) wired into `copper.target`. They include
   `copper-firewall.service`, `copper-firstboot.service`,
   `copper-network.service`, `copper-console.service` and `copper-seatd.service`.
3. The first-boot wizard (`iso/firstboot/copper-firstboot.c`) creates the user
   account, sets hostname/timezone/passwords, asks the administrator question
   and optionally formats and installs persistence. It is a oneshot unit gated
   by `ConditionPathExists=!/etc/copper-firstboot.done`.
4. `sudo` and Polkit grant administration to the `wheel` group. Polkit's rule
   is `/etc/polkit-1/rules.d/10-copper-wheel.rules`; sudoers is installed from
   `iso/sudo/sudoers` and compared byte-for-byte after staging.
5. **Ingot** (`iso/rootfs-overlay/usr/bin/ingot`) is the package manager. It
   reads signed JSON metadata from the companion repository
   `12hrformat/copper-ingot-repo` and installs tar payloads into the Copper
   root.
6. **copperinstaller** (`iso/copperinstaller/copperinstaller`) is the optional
   scripted user/package setup utility.

Trust boundaries:

| Boundary | Trusted side | Untrusted side |
| --- | --- | --- |
| Kernel command line | Kernel/bootloader-supplied flags | Values passed to `copper.persist=` |
| Network | HTTPS origin, signed metadata | Repository transport, mirrors, redirects, archive contents |
| Removable/persistence media | Kernel block device | Filesystem contents, symlinks, labels, filesystem type |
| Local users | `root`, `wheel` members, setuid allowlist | Unprivileged local accounts, world-writable `/tmp` |
| Build inputs | Repo sources and pinned dependencies | Downloaded debs/tarballs, metadata, CI cache entries |
| CI | Pinned actions and read-only token | PR code, cache poisoning, artifact tampering |

## 2. Threat model

The hardening targets these realistic adversaries:

- An **unprivileged local user** trying to gain root through misconfigured
  setuid/setgid files, file capabilities, world-writable system paths, loose
  account databases, `/tmp` race/symlink attacks, or a group name that collides
  with a new login.
- A **malicious or compromised package repository/transport**: forged or
  stripped metadata, unsigned pages, HTTP downgrade, oversized responses,
  redirect abuse, path traversal or symlink tricks inside tar archives,
  ownership/mode abuse, dependency-depth exhaustion, and interrupted upgrades.
- A **malicious persistence disk or command line**: crafted `copper.persist=`
  values, unexpected or untyped filesystems, pre-planted symlinks in `upper/`
  or `work/`, or mounting the live medium itself as its own writable layer.
- A **malicious first-boot input**: shell metacharacters in usernames,
  hostnames, timezones or passwords reaching command execution, account file
  corruption, or silently joining the admin group.
- **Credential exposure** through installer state files, command lines or
  unsafe temporary files.
- **CI supply-chain attacks**: mutable action tags, over-privileged tokens,
  credential persistence in checkouts, cross-ref cache poisoning, caching failed
  builds, or missing artifacts passing silently.

Not assumed: a kernel/firmware exploit, physical access, malicious BIOS/UEFI,
hardware implants, or a compromised CPU. Secure Boot, verified boot and disk
encryption are **not** implemented (see §6).

## 3. Security controls

### 3.1 Init and boot hand-off

- `iso/live/init` is the only initramfs init. It always hands PID 1 to
  `/lib/systemd/systemd`; a missing systemd drops to a rescue shell with an
  explicit message.
- Loopback is raised, `/dev/null` and `/dev/fuse` modes are forced, devpts and
  a fresh `/run` tmpfs are mounted, and `/var/run` is normalized to `/run`
  before switch_root.
- `/tmp` on the merged root is mounted as a separate
  `nosuid,nodev,noexec,size=50%` tmpfs and given mode 1777. If that mount fails,
  the init prints `could not mount /tmp with nosuid,nodev,noexec; continuing on
  the overlay` and continues without the hardened `/tmp` for that session; the
  session is not silently treated as hardened.

### 3.2 First boot and account handling

- All account-creation inputs are validated before reaching command execution;
  values are passed as arguments or written directly in C instead of being
  interpolated into a shell.
- Leading dashes are rejected for hostname/timezone/username so they cannot be
  parsed as options by underlying tools.
- An existing login name is refused (`getpwnam`), and a name that collides with
  any existing group is also refused (`getgrnam`). This closes the case where a
  new user named `wheel` would inherit the wheel group's gid and gain sudo even
  after answering "no" to administrator rights. The direct account-file path
  always allocates a fresh free gid.
- Passwords are required. Passwords are passed to `busybox chpasswd` over stdin,
  never through argv or the environment.
- Account files are kept parseable (trailing-newline handling); home directory
  setgid bits are cleared on both direct and `adduser` paths.
- Administrator rights default to **yes** on Enter/blank. The prompt is
  `Give this account administrator rights? [Y/n]: ` and the answer is validated;
  the direct account path and the `adduser` path both grant `wheel` only when
  the answer is yes.
- The done marker `/etc/copper-firstboot.done` stores two lines: login name and
  display name.
- Verified by `tests/firstboot-account.sh`, `tests/account.sh`,
  `tests/firstboot-validators.sh`, `tests/firstboot-eof-gate.sh` and the
  sabotage gate `tests/account-gate.sh`.

### 3.3 Rootfs privilege gate and fingerprint

`iso/build.sh` runs `verify_rootfs_privileges()` on the staged tree before the
ISO is stamped. It fails closed on:

- Missing mandatory setuid entry points: `usr/bin/sudo` and `usr/bin/su` must be
  regular files owned 0:0 mode 4755.
- Any setuid/setgid file not on the explicit path+mode allowlist. The allowlist
  requires:
  - mode 4755: `bin/fusermount`, `bin/fusermount3`, `usr/bin/sudo`,
    `usr/bin/su`, `usr/lib/polkit-1/polkit-agent-helper-1`,
    `usr/lib/policykit-1/polkit-agent-helper-1`, `usr/bin/passwd`,
    `usr/bin/chsh`, `usr/bin/chfn`, `usr/bin/newgrp`, `usr/bin/gpasswd`,
    `usr/bin/mount`, `usr/bin/umount`, `usr/bin/fusermount`,
    `usr/bin/fusermount3`, `usr/bin/pkexec`, `usr/lib/openssh/ssh-keysign`,
    `usr/lib/xorg/Xorg.wrap`;
  - mode 4754: `usr/lib/dbus-1.0/dbus-daemon-launch-helper`;
  - mode 2755: `usr/bin/chage`, `usr/bin/expiry`, `usr/bin/wall`,
    `usr/bin/write`, `usr/sbin/unix_chkpwd`,
    `usr/sbin/pam_extrausers_chkpwd`,
    `usr/lib/x86_64-linux-gnu/utempter/utempter`,
    `usr/lib/utempter/utempter`.
- Privileged files not owned by uid 0, or with a different mode.
- A failing privilege inventory or sort (including an incomplete record): the
  gate refuses to guess.
- Missing `getcap`, a failing `getcap -r`, or any diagnostics on its stderr.
- File capabilities other than `/usr/bin/ping cap_net_raw=*`.
- Loose `/etc/shadow` (must be 0600 root:root) or `/etc/gshadow` (0640
  root:shadow, or 0600 root:root when no `shadow` group exists); either must be
  a real file, not a symlink.
- `/tmp` not a real directory 1777 root:root; `/root` or `/home` not a real
  root-owned directory or group/other writable.
- Any world-writable regular file under `/usr`, `/bin`, `/sbin`, `/lib` or
  `/etc`.

`security_fingerprint()` hashes type, mode, uid/gid, path and symlink target of
the staged tree and is folded into the ISO build stamp, so metadata-only changes
cannot be skipped by the cache. Verified by `tests/rootfs-privilege-gate.sh`
(real extracted functions against synthetic trees). `copper.target` is loaded
from these units; no fallback init is staged, and `build.sh` asserts
`/sbin/init` points at systemd and that the image `/etc/copper-init` selection
file and any `copper-init` binary are absent.

### 3.4 Installer settings and secrets

- `copperinstaller` stores only placeholders and targets, never passwords or
  passphrases. The settings file is created mode 0600 and replaced atomically.
- Saved settings are versioned: the first record is `version|2`, and secret-
  bearing records use keys older readers ignore (`user-v2|...`,
  `network-v2|...`). If a settings file written by this build is read by an
  older installer after a rollback, the old reader ignores the v2 records
  instead of interpreting placeholder text as a literal password.
- The loader accepts `version|2` and legacy unversioned files. Legacy `user|`
  and `network|` secret fields are scrubbed to `prompt`/`none` on load, and the
  file is rewritten in the versioned form on the next save. Unsupported or
  malformed version records are refused, as is a non-regular settings path.
- Secrets are requested at Start and handed to helpers over stdin, never argv or
  the environment. `iwctl` connect uses argv only for the network name and
  sends the passphrase on stdin, then verifies the station reports
  `State: connected`.
- `iwctl` hotspot writes a protected AP profile at
  `/var/lib/iwd/ap/<ssid>.ap` mode 0600 and activates it by profile name; unsafe
  profile names are rejected. The `nmcli` fallback creates a `Copper-Hotspot`
  profile with WPA-PSK and runs `nmcli --ask connection up Copper-Hotspot` with
  the password on stdin.
- `Start` distinguishes saved settings from installed Ingot packages; a failed
  Ingot install returns nonzero and does not print `Start complete.`.
- Verified by `tests/copperinstaller-gate.sh` under `sh`.

### 3.5 Ingot package manager

Trust anchor and transport:

- `trusted_pubkey_pem()` embeds the production RSA-3072 release key (slot 1),
  with slot 2 reserved for rotation (`iso/rootfs-overlay/usr/bin/ingot`).
- `index.json` and **every** package page are fetched together with a detached
  RSA-SHA256 `.sig`; verification uses `openssl dgst -sha256 -verify` against a
  trusted slot. Missing, malformed, oversized or wrong-key signatures fail
  closed.
- HTTPS is required for real roots (`ROOT=/`). A scratch `INGOT_ROOT` may use
  loopback HTTP for tests; any other plain HTTP requires
  `INGOT_ALLOW_INSECURE_HTTP=1` and only works outside `/`.
- `INGOT_TEST_PUBKEY` is honoured only for a scratch root (`ROOT != /`).
- URL validation rejects userinfo, whitespace/control characters, odd schemes
  and malformed hosts; redirects are capped (`--max-redirect=5`).
- Size limits: metadata 1 MiB, signature 8 KiB, payload 4 GiB, dependency depth
  16.

Archive and transaction handling:

- Archives are unpacked into a private staging directory; entries are validated
  for absolute paths, `..` traversal, link targets, device nodes and modes.
- Paths and ancestors are checked against symlinks in the destination; writes
  through unexpected existing symlinks are refused.
- Modes/ownership are normalised; only expected roots are touched.
- Installs are transactional: the manifest lock serialises snapshot, copy,
  manifest commit and prune. Overwritten or new files are recorded before copy
  and backed up; a partial copy, commit failure or signal during copy rolls the
  tree back and releases the lock. A forced-install snapshot of the old record
  is taken under the lock.
- If rollback itself cannot restore every path, Ingot reports `rollback
  incomplete`, keeps the recovery workspace (and backups) on disk for manual
  recovery, still releases the lock, and leaves no partial installed record.
- If a signal arrives after the manifest rename has committed the new record,
  Ingot keeps the committed installed tree and reports that the record was
  committed; it does not roll back a completed install.
- Verified by `tests/ingot-gate.sh`, `tests/ingot-security-gate.sh` and
  `tests/ingot-hardening-gate.sh`.

### 3.6 Live persistence

`iso/live/init` validates persistence before use:

- `_valid_persist_arg()` accepts only `auto`, `off`, a non-empty
  `LABEL=`/`UUID=`/`PARTLABEL=`/`PARTUUID=` value, or a `/dev/...` path. Length
  is capped at 256 bytes; whitespace, control bytes, traversal (`..`), double
  slashes and shell metacharacters are rejected. An invalid value logs a notice
  and forces a RAM session rather than probing.
- An explicit device/tag never falls back to scanning other COPPER-labelled
  disks. Only `auto` (or no argument) scans.
- The persistence filesystem type is allowlisted to
  `ext4|ext3|ext2|vfat|msdos|exfat|btrfs|xfs|f2fs`; other types are refused with
  a notice. A block device for which `blkid` reports **no filesystem type** is
  also refused with the notice `"$dev reported no filesystem type; refusing it
  as persistence"`; it is never mounted based on a guessed type.
- The upper is mounted `rw,nosuid,nodev`.
- A pre-planted symlink at `upper/` or `work/` causes the disk to be unmounted
  and the session to continue in RAM.
- The live medium and whole-disk live USB device remain excluded from
  persistence; only a child partition may be used.
- Verified by `tests/live-init-gate.sh`, while `tests/config-gate.sh`,
  `tests/hardening-gate.sh` and `tests/persist.sh` preserve the existing
  extraction/line contracts.

### 3.7 Kernel, sysctl, packet filter, systemd units

Kernel (`build_kernel` and `require_kernel_config` in `iso/build.sh`): enables
and asserts `STRICT_KERNEL_RWX`, `RANDOMIZE_BASE`, `HARDENED_USERCOPY`,
`FORTIFY_SOURCE`, `STACKPROTECTOR`, `STACKPROTECTOR_STRONG`, `STRICT_DEVMEM`,
`IO_STRICT_DEVMEM`, `SLAB_FREELIST_RANDOM`, `SLAB_FREELIST_HARDENED`,
`SHUFFLE_PAGE_ALLOCATOR`, `INIT_ON_ALLOC_DEFAULT_ON`, `RANDOM_KMALLOC_CACHES`,
`SECCOMP`, `SECCOMP_FILTER`, `SECURITY_YAMA`, `IPV6`, `NETFILTER`, `NF_TABLES`,
`NF_TABLES_INET`, `NF_TABLES_IPV4`, `NF_TABLES_IPV6`, `NF_CONNTRACK`, `NFT_CT`.
`tests/kernel-gate.sh` runs the real assertion function against synthetic
configs.

Sysctl (`/etc/sysctl.d/99-copper-security.conf`, loaded by `systemd-sysctl`):
restricts kernel pointers and dmesg, disables unprivileged BPF and kexec,
restricts perf and ptrace, enables ASLR and protected hardlinks/symlinks/FIFOs/
regular files, sets `fs.suid_dumpable=0`, and hardens the network stack (no
redirects, no source routing, rp_filter, SYN cookies, RFC1337, martian logging,
no broadcast ICMP echo, no IPv6 redirects/source routes).

Packet filter (`/etc/copper/firewall.nft`, helper `/usr/bin/copper-firewall`,
unit `copper-firewall.service`): an `inet filter` table with default-drop input
and forward chains and an open output chain, using `flush ruleset`:

- input accepts loopback, established/related connections, drops invalid state,
  accepts ICMPv4 echo-request and error types, accepts ICMPv6
  destination-unreachable, packet-too-big, time-exceeded, parameter-problem,
  echo-request/reply and neighbour discovery (router/neighbour solicit/advert),
  accepts link-local MLD listener queries (`fe80::/10` to `ff02::/16`,
  `mld-listener-query`), and DHCPv4/DHCPv6 client replies.
- forward accepts established/related traffic, drops invalid state, and allows
  only hotspot client traffic entering on a wireless interface
  (`iifname "wl*"` to non-wireless or wireless outputs). Everything else in
  forward stays dropped; this is a workstation, not a general router.
- `copper-network.service` has `Requires=copper-firewall.service` and
  `After=... copper-firewall.service`, so a failed firewall load prevents the
  wired DHCP unit from starting. The firewall unit is ordered before
  `copper-network.service`, `copper-firstboot.service` and
  `copper-console.service` and is wired into `copper.target.wants`.
- NetworkManager's Copper drop-in orders after `dbus.service`, `iwd.service`,
  `copper-firstboot.service` and `copper-firewall.service` while keeping
  `Wants=` (not `Requires=`) for iwd.

Systemd units: every non-console Copper service carries
`NoNewPrivileges=yes`, `PrivateTmp=yes`, `ProtectHome=yes` (except firstboot,
which writes `/home`), `ProtectSystem=` at the narrowest value that still lets
the unit work (`strict` for firewall and tty-clear, `full` for plymouth and
zram, `yes` for firstboot/network/seatd/vmtools), `ProtectKernelTunables=yes`
(except zram, which writes `/sys`/`/proc/sys`), `ProtectKernelModules=yes`,
`ProtectControlGroups=yes`, `RestrictRealtime=yes` and `LimitCORE=0`.
`copper-console.service` only bounds core dumps because the session needs sudo,
home and writable paths. Verified by `tests/unit-hardening-gate.sh` and the
systemd gates.

### 3.8 CI/CD supply chain

Workflow files (`.github/workflows/*.yml`) are hardened as follows:

- Least-privilege tokens: build workflows grant only `contents: read`; the
  release-publishing workflow declares `permissions: {}` at top level and gives
  its single job only `actions: read` plus `contents: write`.
- Every action is pinned to a full 40-character commit SHA with a version
  comment (no mutable `@v4` tags). Pins are recorded in `tests/workflow-gate.sh`.
- `actions/checkout` sets `persist-credentials: false`.
- Cache keys and restore keys are scoped to `github.ref_name`; cache save runs
  only when the build succeeded and the cache was not already a hit; no
  `if: always()` cleanup step can mask a failure.
- `upload-artifact` uses `if-no-files-found: error`; publish downloads the
  artifact by `run-id` from the selected successful `main` run.
- Every job has `timeout-minutes`; runners are pinned to `ubuntu-24.04`.
- Build dependency installs include `libcap2-bin` so the rootfs capability gate
  runs with real `getcap`.
- The gate suite runs as root via `sudo ./tests/branch-gate.sh`, comparing the
  required test inventory and shell syntax first.
- `tests/workflow-gate.sh` enforces the structural rules above.

## 4. Trusted keys and the companion repository

### 4.1 Ingot release key

- Algorithm: RSA-3072, signatures are detached RSA-SHA256 over the exact
  metadata bytes.
- Public key: embedded in `trusted_pubkey_pem()` slot 1 of
  `iso/rootfs-overlay/usr/bin/ingot`. SHA-256 of the SubjectPublicKeyInfo DER:
  `61c94789f56896d5fa0d96710f44440e78d9bc1c7805382de624303b29d671c5`.
- Private key: generated outside the repository (held by the project operator;
  it must **never** be committed, uploaded as an artifact, or placed in CI).
  Store it offline or in a password-protected key store with a minimal set of
  holders.
- Slot 2 in `trusted_pubkey_pem()` is reserved for the next rotation key;
  `verify_signature()` accepts a signature made by either populated slot.

### 4.2 Companion repository signing contract

The companion repository `12hrformat/copper-ingot-repo` publishes flat JSON and
must publish a detached signature next to every metadata file:

- `iso/copper/pkg/index.json` plus `iso/copper/pkg/index.json.sig`
- `iso/copper/pkg/<category>/<package>` plus the matching `.sig`

A missing `.sig`, a signature that does not verify, or a signature made with an
untrusted key makes Ingot refuse the metadata. Signing a file:

```sh
openssl dgst -sha256 -sign /secure/path/copper-ingot-repo-signing-key.pem \
  -out iso/copper/pkg/index.json.sig iso/copper/pkg/index.json
```

Verify the way Ingot does:

```sh
openssl dgst -sha256 -verify /secure/path/copper-ingot-repo-pubkey.pem \
  -signature iso/copper/pkg/index.json.sig iso/copper/pkg/index.json
```

The signing script in the companion repository must sign `index.json` and each
package page after every metadata change, and CI there should fail if any
metadata file lacks a valid `.sig`.

### 4.3 Rotation and revocation

Rotation (planned, no emergency):

1. Generate a new RSA-3072 keypair offline.
2. Add the new public key to slot 2 in `trusted_pubkey_pem()` and release an
   Ingot update (signatures still verify under slot 1).
3. Once that Ingot is deployed, switch companion-repo signing to the new key and
   re-sign `index.json` and all package pages.
4. After the migration window, remove the old key from slot 1 (or move the new
   key to slot 1 and empty slot 2) in a subsequent release.

Compromise of the private key:

1. Stop publishing to the companion repository under the old key immediately.
2. Generate a replacement keypair offline.
3. Replace the compromised key in `ingot` (do not trust both slots during a
   known compromise: remove the bad slot or ship a new slot 1 and leave slot 2
   empty), sign the new Ingot release and publish it out-of-band if possible.
4. Re-sign all metadata pages with the new key and announce the new public key
   fingerprint.
5. Old images without the updated Ingot will fail closed on the new metadata
   (signature mismatch), which is the intended behavior.

`INGOT_TEST_PUBKEY` exists only for scratch-root tests and is ignored when
`ROOT=/`; it must never be set in a production image.

## 5. Recovery

- **Boot failure / inspection:** the boot menu includes verbose, debug and
  initramfs-shell entries. The shell entry runs `/bin/busybox sh` as init before
  overlay setup, so `/mnt`, `/proc/cmdline` and block devices can be inspected;
  mount the live medium and, for a persistent boot, the COPPER partition (`/dev/...`
  mounted under `/mnt/upper`) and inspect `upper/var/lib/copper` and
  `upper/etc`.
- **Persistence problems:** boot with `copper.persist=off` to force a RAM
  session. If a persistence disk is rejected (wrong or missing filesystem type,
  symlinked `upper/`/`work/`), the init logs the reason and continues in RAM;
  remove or repair the `upper/` and `work/` directories on the COPPER filesystem
  before retrying.
- **Systemd problem:** systemd is the only init. There is no `copper-init`
  fallback and `/etc/copper-init` is not shipped; use the verbose/debug or
  initramfs-shell entries and the journal/console log to diagnose.
- **Stuck first boot:** the done marker `/etc/copper-firstboot.done` contains
  two lines: the login name and the display name. The wizard refuses an existing
  login name and names that collide with existing groups, so **removing the
  marker and re-running the wizard will not recreate an existing account under
  the same login**. Repair the boot by writing the marker with the existing
  login on line 1 and display name on line 2, or remove the marker and choose a
  new login name. Use the initramfs-shell entry to mount the persistence upper
  and edit `upper/etc/copper-firstboot.done` (or remove it) when the machine
  cannot reach the console wizard. If `/tmp` hardening failed on a boot, the
  init prints that it is continuing on the overlay; fix the tmpfs failure (for
  example low memory) before relying on `/tmp` restrictions.
- **Ingot metadata rejection after a key change:** re-sign `index.json` and
  every package page with the trusted key; do not bypass verification. To
  recover a machine that has an older Ingot, install an updated Ingot image or
  patch `trusted_pubkey_pem()` from a trusted source.
- **Failed Ingot install with kept transaction data:** if Ingot reports
  `rollback incomplete; recovery data kept in <workspace>`, the original files
  are still under that workspace's backups; restore them from a trusted
  environment before retrying. Do not delete the workspace until recovery is
  complete.
- **Rootfs gate failure during build:** the error names the offending path,
  mode, owner or missing binary; fix the package/staging change rather than
  weakening the allowlist. If a new legitimate distribution helper requires
  setuid, add it explicitly with the expected mode to
  `verify_rootfs_privileges()` and extend `tests/rootfs-privilege-gate.sh`.
- **CI cache issue:** cache keys are ref-scoped; delete a poisoned or stale
  entry in the GitHub Actions cache UI and re-run.

## 6. Experimental and unverified features

These are absent, experimental, or not verified in every environment:

- **No Secure Boot, measured/verified boot, signed kernel or disk encryption.**
  The ISO trusts the bootloader and kernel; physical/evil-maid protection is not
  provided.
- **Local session verification limits:** the full ISO build and real QEMU boots
  are executed by CI (`build-iso` runs the build stages, uploads the artifact,
  then runs the default, USB, SCSI, serial and systemd boot gates); a developer
  session without root Linux/QEMU may only run the structural and scratch-root
  gates.
- **nftables syntax** was checked structurally by the unit gate and helper
  parsing; run `nft -c -f iso/rootfs-overlay/etc/copper/firewall.nft` on a host
  with a real `nft` binary before relying on a new ruleset change.
- **The rootfs setuid allowlist is based on expected Ubuntu/Debian modes**, not
  on a freshly built image inventory. A real build may reveal additional
  legitimate privileged helpers that must be explicitly added.
- **BusyBox `FEATURE_SUID` behavior** in the built image has not been audited;
  the allowlist gate runs on the final tree and will reject unexpected
  setuid/setgid applets.
- **The systemd unit sandbox matrix is structural**; actual boot-time behavior
  of each unit under these directives has not been exercised for every unit on
  a running image.
- **No hardware/TPM-backed key storage** for the Ingot signing key; custody is
  an operational procedure.

## 7. Security testing

Run from the repository root. Root gates exercise mount namespaces, chroots or
ownership; rootless gates use stubs and synthetic fixtures.

| Gate | What it proves | Root |
| --- | --- | --- |
| `tests/branch-gate.sh` | Runs the registered gate suite, reports skips honestly | yes for full suite |
| `tests/systemd-gate.sh` | systemd staging, firewall unit wiring, units parse | yes (chroot) |
| `tests/systemd-gate-sabotage.sh` | systemd gate catches planted defects | yes |
| `tests/kernel-gate.sh` | Kernel hardening/storage symbols asserted | no |
| `tests/kernel-gate-sabotage.sh` | Kernel gate catches removed symbols | no |
| `tests/hardening-gate.sh` | Ownership, `/tmp`, launchers, gshadow, home | no |
| `tests/config-gate.sh` | Init/boot/config switch contracts | no |
| `tests/live-init-gate.sh` | `copper.persist=` validation, fs allowlist, mount flags, symlink refusal, untyped refusal, no explicit-scan fallback | no |
| `tests/unit-hardening-gate.sh` | Unit directives/exceptions, nftables ruleset, sysctl values, systemd-only ordering, kernel enable flags, C compile | no (gcc optional) |
| `tests/rootfs-privilege-gate.sh` | setuid/capability allowlist, databases, modes, fingerprint | yes (or `unshare -r`) |
| `tests/firstboot-account.sh` | Account helper behavior, admin answer | yes |
| `tests/account.sh` | Account file integrity | yes |
| `tests/account-gate.sh` | Account test catches planted bugs | yes |
| `tests/firstboot-validators.sh` | Input validators reject unsafe values | no (C compiler) |
| `tests/firstboot-eof-gate.sh` | Wizard handles EOF without hot-looping | no (C compiler) |
| `tests/ingot-gate.sh` | Signed metadata install flow against fake repo | no |
| `tests/ingot-security-gate.sh` | Traversal/ownership/mode/JSON regressions | no |
| `tests/ingot-hardening-gate.sh` | Trust anchor, HTTPS, size caps, archive validation, rollback/preservation/signals | no |
| `tests/copperinstaller-gate.sh` | Installer account handling, versioned settings, stdin-only secrets, hotspot profiles | no |
| `tests/iwd-gate.sh` | iwd stack hand-off to NetworkManager | no |
| `tests/persist.sh` | Disk selection and persistence decisions | yes (mount namespace) |
| `tests/persist-sabotage.sh` | Persistence gate catches planted defects | yes |
| `tests/workflow-gate.sh` | Workflow permissions, SHA pins, cache scoping, artifacts | no |

Typical commands (clean build stages in CI order, run as root from the repo
root):

```sh
sudo bash iso/build.sh kernel
sudo bash iso/build.sh base
sudo bash iso/build.sh tools
sudo bash iso/build.sh copper
sudo bash iso/build.sh rootfs
sudo bash iso/build.sh gui
sudo bash iso/build.sh niri
sudo bash iso/build.sh plymouth
sudo bash iso/build.sh sudo
sudo bash iso/build.sh initramfs
sudo bash iso/build.sh unified
sudo bash iso/build.sh iso
```

The gate suite and individual checks:

```sh
sudo bash tests/branch-gate.sh
bash tests/live-init-gate.sh
bash tests/unit-hardening-gate.sh
bash tests/workflow-gate.sh
bash tests/ingot-hardening-gate.sh
sudo bash tests/rootfs-privilege-gate.sh   # or: unshare -r bash tests/rootfs-privilege-gate.sh
bash tests/kernel-gate.sh
nft -c -f iso/rootfs-overlay/etc/copper/firewall.nft   # real ruleset check (host with nft)
```

Skipped tests are reported as skipped and never counted as passing. Gates that
need root, a real C compiler, `systemd-analyze`, `nft` or QEMU depend on the
host; CI runs the full suite as root on `ubuntu-24.04`.

## 8. Reporting a vulnerability

Report suspected vulnerabilities privately through GitHub's private
vulnerability reporting for `12hrformat/copperlinux` (Security → Report a
vulnerability) or a private GitHub security advisory. Please do not open public
issues for exploitable defects before a fix is available. Include the affected
file/commit, reproduction steps or proof of concept, and impact.

## 9. Known limitations

- The trust anchor is a single embedded key (slot 1) with slot 2 empty until a
  rotation begins; compromise response depends on shipping a new Ingot.
- Ingot verifies metadata signatures; payload archives are checked by SHA-256
  against signed metadata, not individually signed. Package installs still rely
  on the signed SHA-256 and archive validation.
- The firewall allows all outbound traffic and does not provide per-application
  egress filtering. Forwarding is intentionally narrow (wireless hotspot
  clients only) and is not a general router/firewall policy.
- If the initramfs cannot mount the hardened `/tmp` tmpfs, it logs the failure
  and continues on the overlay without `nosuid,nodev,noexec` for that session.
- The live overlay upper is mounted `nosuid,nodev` but the overlay mount itself
  is not `nosuid` so installed desktop binaries remain executable; `/tmp`
  compensates with `nosuid,nodev,noexec` when its tmpfs mounts.
- Persistence disks are not encrypted and are readable/writable by anyone with
  physical access.
- First-boot recovery from a missing marker cannot reuse an existing login name;
  repair the marker or choose a new login (see §5).
- Local verification of the full ISO build, QEMU boots and GitHub Actions
  execution depends on the CI environment; see §6.
