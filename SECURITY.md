# Copper Linux security model

This document describes the security architecture, threat model, controls and
limitations of Copper Linux (`12hrformat/copperlinux`). It reflects the state of
branch `fix/copper-security` and the code shipped in this repository, not
aspirational features.

## 1. Scope and architecture

Copper Linux is a live x86_64 desktop image with two init paths:

- **systemd** (default): PID 1 is `/lib/systemd/systemd`; Copper's services are
  plain systemd units under `/etc/systemd/system`.
- **copper-init** (fallback): a small static C PID 1 (`iso/src-init/copper-init.c`)
  that runs the first-boot wizard, network setup and a console login shell.

Both share the same read-only squashfs/ISO lower layer and the same rootfs:

1. `/init` in the initramfs (`iso/live/init`) finds the boot medium, mounts a
   writable overlay (RAM tmpfs or a COPPER-labelled persistence disk), mounts
   `/tmp` hardened, records `media=` and `upper=` in
   `/var/lib/copper/live-boot`, then `switch_root`s to the selected init.
2. The first-boot wizard (`iso/firstboot/copper-firstboot.c`) creates the user
   account, sets the hostname/timezone/password, offers an admin-group answer,
   and optionally formats and installs persistence. It runs once; a done marker
   prevents re-running.
3. `sudo` and Polkit grant administration to the `wheel` group. Polkit's rule
   is `/etc/polkit-1/rules.d/10-copper-wheel.rules`; sudoers is installed from
   `iso/sudo/sudoers` and compared byte-for-byte after staging.
4. **Ingot** (`iso/rootfs-overlay/usr/bin/ingot`) is the package manager. It
   reads signed JSON metadata from the companion repository
   `12hrformat/copper-ingot-repo` and installs tar payloads into the Copper
   root.
5. **copperinstaller** (`iso/rootfs-overlay/usr/bin/copperinstaller`) is the
   optional scripted installer.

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
  account databases, `/tmp` race/symlink attacks, or a broken session privilege
  drop.
- A **malicious or compromised package repository/transport**: forged or
  stripped metadata, unsigned pages, HTTP downgrade, oversized responses,
  redirect abuse, path traversal or symlink tricks inside tar archives,
  ownership/mode abuse, dependency-depth exhaustion, and interrupted upgrades.
- A **malicious persistence disk or command line**: crafted `copper.persist=`
  values, unexpected filesystem types, pre-planted symlinks in `upper/` or
  `work/`, or mounting the live medium itself as its own writable layer.
- A **malicious first-boot input**: shell metacharacters in usernames,
  hostnames, timezones or passwords reaching command execution, account file
  corruption, or silently joining the admin group.
- **Credential exposure** through installer state files or unsafe temporary
  files.
- **CI supply-chain attacks**: mutable action tags, over-privileged tokens,
  credential persistence in checkouts, cross-ref cache poisoning, caching failed
  builds, or missing artifacts passing silently.

Not assumed: a kernel/firmware exploit, physical access, malicious BIOS/UEFI,
hardware implants, or a compromised CPU. Secure Boot, verified boot and disk
encryption are **not** implemented (see §6).

## 3. Security controls

### 3.1 Init and privilege drop

- `copper-init` drops the console shell to the wizard user and **fails closed**
  when `setuid`/`setgid`/`setgroups` or account lookup fails: it does not
  continue as root. (`iso/src-init/copper-init.c`, verified by
  `tests/init-session.sh`.)
- Account records are validated before use; the session drop checks the target
  uid/gid and refuses malformed passwd entries.
- On the busybox fallback, PID 1 applies sysctl hardening and loads the
  nftables ruleset before bringing up networking, using the same filesystem
  files as systemd (§3.6).

### 3.2 First boot and account handling

- All account-creation inputs are validated before reaching command execution;
  values are passed as arguments or written directly in C instead of being
  interpolated into a shell.
- Leading dashes are rejected for hostname/timezone/username so they cannot be
  parsed as options by underlying tools.
- Account files are kept parseable (trailing-newline handling); home directory
  setgid bits are cleared on both direct and `adduser` paths.
- Admin-group membership (`wheel`) requires an explicit answer; it is never
  granted implicitly by skipping the question.
- Verified by `tests/firstboot-account.sh`, `tests/account.sh`,
  `tests/firstboot-validators.sh`, `tests/firstboot-eof-gate.sh` and the
  sabotage gate `tests/account-gate.sh`.

### 3.3 Rootfs privilege gate and fingerprint

`iso/build.sh` runs `verify_rootfs_privileges()` on the staged tree before the
ISO is stamped. It fails closed on:

- Any setuid/setgid file not on the explicit path+mode allowlist. Allowed
  entries cover standard Ubuntu/Debian privileged helpers (`sudo`, `su`,
  Polkit helpers in both `usr/lib/polkit-1` and `usr/lib/policykit-1`,
  `passwd`, `chsh`, `chfn`, `newgrp`, `gpasswd`, `mount`, `umount`,
  `fusermount`, `fusermount3`, `pkexec`, `ssh-keysign`, `Xorg.wrap`,
  `dbus-daemon-launch-helper`, `chage`, `expiry`, `wall`, `write`,
  `unix_chkpwd`, `pam_extrausers_chkpwd`, `utempter`).
- Privileged files not owned by uid 0, or with a mode other than the
  allowlisted one.
- Missing mandatory `sudo`/`su` setuid binaries.
- Loose `/etc/shadow` (must be 0600 root:root) or `/etc/gshadow` (0640
  root:shadow, or 0600 root:root when no `shadow` group exists).
- `/tmp` not 1777 root:root; `/root` or `/home` group/other writable or not
  owned by root; any world-writable system file.
- File capabilities other than `/usr/bin/ping cap_net_raw=*`; a missing or
  failing `getcap` fails closed.

`security_fingerprint()` hashes path, type, mode, uid/gid and symlink target of
the staged tree and is folded into the ISO build stamp, so metadata-only changes
cannot be skipped by the cache. Verified by `tests/rootfs-privilege-gate.sh`
(real extracted functions against synthetic trees).

### 3.4 Installer secrets

`copperinstaller` no longer stores or forwards passwords/secrets in state files
or command lines; credentials are prompted at Start and staged in safe private
temporary files with restrictive permissions. Verified by
`tests/copperinstaller-gate.sh` under `sh` and `busybox sh`.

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
  into unexpected existing symlinks are refused.
- Modes/ownership are normalised; only expected roots are touched.
- Installs are transactional: a lock serialises concurrent runs; overwritten or
  new files are backed up and restored on copy/commit failure; staging,
  transaction state and the lock are cleaned up.
- Verified by `tests/ingot-gate.sh`, `tests/ingot-security-gate.sh` and
  `tests/ingot-hardening-gate.sh` (95 checks).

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
  a notice. The upper is mounted `rw,nosuid,nodev`.
- A pre-planted symlink at `upper/` or `work/` causes the disk to be unmounted
  and the session to continue in RAM.
- The live medium and whole-disk live USB device remain excluded from
  persistence; only a child partition may be used.
- `/tmp` on the merged root is a separate
  `nosuid,nodev,noexec,size=50%` tmpfs with mode 1777; the overlay upper stays
  executable for installed binaries.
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
configs (225 checks).

Sysctl (`/etc/sysctl.d/99-copper-security.conf`): restricts kernel pointers and
dmesg, disables unprivileged BPF and kexec, restricts perf and ptrace, enables
ASLR and protected hardlinks/symlinks/FIFOs/regular files, sets
`fs.suid_dumpable=0`, hardens the network stack (no redirects, no source
routing, rp_filter, SYN cookies, RFC1337, martian logging, no broadcast ICMP
echo, no IPv6 redirects/source routes). Loaded by `systemd-sysctl` and by
`apply_sysctl()` in `copper-init`, which reads sorted `/etc/sysctl.d/*.conf`,
converts dots to slashes, rejects traversal and writes only under `/proc/sys`.

Packet filter (`/etc/copper/firewall.nft`, helper
`/usr/bin/copper-firewall`, unit `copper-firewall.service`): an `inet filter`
table with default-drop input/forward and open output, accepting loopback,
established/related traffic, invalid drop, ICMP/ICMPv6 diagnostics and
neighbour discovery, and DHCPv4/DHCPv6 client replies, with `flush ruleset`.
`copper-firewall.service` is ordered before `copper-network.service`,
`copper-firstboot.service` and `copper-console.service`, and is wired into
`copper.target.wants`; `copper-init`'s `apply_firewall()` runs before
`bring_up_network()`.

Systemd units: every non-console Copper service carries
`NoNewPrivileges=yes`, `PrivateTmp=yes`, `ProtectHome=yes` (except firstboot,
which writes `/home`), `ProtectSystem=` at the narrowest value that still lets
the unit work, `ProtectKernelTunables=yes` (except zram, which writes
`/sys`/`/proc/sys`), `ProtectKernelModules=yes`, `ProtectControlGroups=yes`,
`RestrictRealtime=yes` and `LimitCORE=0`. `copper-console.service` only bounds
core dumps because the session needs sudo, home and writable paths. Verified
by `tests/unit-hardening-gate.sh` and the systemd gates.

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
- `tests/workflow-gate.sh` enforces all of the above.

**Important:** the workflow edits could not be pushed or executed by the agent
because the current GitHub token lacks the `workflow` scope. They have been
validated only structurally and with PyYAML parsing; a real Actions run is still
required.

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
  initramfs-shell entries. The shell entry runs before overlay setup so `/mnt`
  and `/proc/cmdline` can be inspected.
- **Persistence problems:** boot with `copper.persist=off` to force a RAM
  session. If a persistence disk is rejected (wrong filesystem type, symlinked
  `upper/`/`work/`), the init logs the reason and continues in RAM; remove or
  repair the `upper/` and `work/` directories on the COPPER filesystem before
  retrying.
- **systemd problem:** boot the `copper-init` entry (passes
  `copper.init=busybox`) or edit `/etc/copper-init` to select the fallback.
- **Stuck first boot:** remove the wizard done marker and reboot, or use the
  initramfs shell to mount the persistence upper read-write and inspect
  `/var/lib/copper`.
- **Ingot metadata rejection after a key change:** re-sign `index.json` and
  every package page with the trusted key; do not bypass verification. To
  recover a machine that has an older Ingot, install an updated Ingot image or
  patch `trusted_pubkey_pem()` from a trusted source.
- **Rootfs gate failure during build:** the error names the offending path,
  mode, owner or missing binary; fix the package/staging change rather than
  weakening the allowlist. If a new legitimate distribution helper requires
  setuid, add it explicitly with the expected mode to
  `verify_rootfs_privileges()` and extend `tests/rootfs-privilege-gate.sh`.
- **CI cache issue:** cache keys are ref-scoped; delete a poisoned or stale
  entry in the GitHub Actions cache UI and re-run.

## 6. Experimental and unverified features

These are absent, experimental, or not verified in this environment:

- **No Secure Boot, measured/verified boot, signed kernel or disk encryption.**
  The ISO trusts the bootloader and kernel; physical/evil-maid protection is not
  provided.
- **Real ISO build and QEMU boot were not run** in this session (no Linux root
  build environment/QEMU run was performed). Kernel config, systemd units and
  staging are verified structurally and with stubs only.
- **Workflow edits are unexecuted and unpushed** (token lacks `workflow` scope).
- **nftables syntax was not tested with a real `nft` binary** in this
  environment; firewall rules were checked structurally and the helper was
  parsed with busybox/dash. Verify with `nft -c -f
  iso/rootfs-overlay/etc/copper/firewall.nft` on a real host.
- **The rootfs setuid allowlist is based on expected Ubuntu/Debian modes**, not
  on a freshly built image inventory. A real build may reveal additional
  legitimate privileged helpers that must be explicitly added.
- **BusyBox `FEATURE_SUID` behavior** in the built image has not been audited;
  the allowlist gate runs on the final tree and will reject unexpected
  setuid/setgid applets.
- **The systemd unit sandbox matrix is structural**; actual boot-time behavior
  of each unit under these directives has not been exercised on a running
  image.
- **No hardware/TPM-backed key storage** for the Ingot signing key; custody is
  an operational procedure.

## 7. Security testing

Run from the repository root. Root gates exercise mount namespaces, chroots or
ownership; rootless gates use stubs and synthetic fixtures.

| Gate | What it proves | Root |
| --- | --- | --- |
| `tests/branch-gate.sh` | Runs the registered gate suite, reports skips honestly | yes for full suite |
| `tests/init-session.sh` | Console privilege drop fails closed | yes |
| `tests/systemd-gate.sh` | systemd staging, firewall unit wiring, units parse | yes (chroot) |
| `tests/systemd-gate-sabotage.sh` | systemd gate catches planted defects | yes |
| `tests/kernel-gate.sh` | Kernel hardening/storage symbols asserted | no |
| `tests/kernel-gate-sabotage.sh` | Kernel gate catches removed symbols | no |
| `tests/hardening-gate.sh` | Ownership, `/tmp`, launchers, gshadow, home | no |
| `tests/config-gate.sh` | Init/boot/config switch contracts | no |
| `tests/live-init-gate.sh` | `copper.persist=` validation, fs allowlist, mount flags, symlink refusal, no explicit-scan fallback | no |
| `tests/unit-hardening-gate.sh` | Unit directives/exceptions, nftables ruleset, sysctl values, copper-init hook order, kernel enable flags, C compile | no (gcc optional) |
| `tests/rootfs-privilege-gate.sh` | setuid/capability allowlist, databases, modes, fingerprint | yes (or `unshare -r`) |
| `tests/firstboot-account.sh` | Account helper behavior, admin answer | yes |
| `tests/account.sh` | Account file integrity | yes |
| `tests/account-gate.sh` | Account test catches planted bugs | yes |
| `tests/firstboot-validators.sh` | Input validators reject unsafe values | no (C compiler) |
| `tests/firstboot-eof-gate.sh` | Wizard handles EOF without hot-looping | no (C compiler) |
| `tests/ingot-gate.sh` | Signed metadata install flow against fake repo | no |
| `tests/ingot-security-gate.sh` | Traversal/ownership/mode/JSON regressions | no |
| `tests/ingot-hardening-gate.sh` | Trust anchor, HTTPS, size caps, archive validation, rollback | no |
| `tests/copperinstaller-gate.sh` | Installer account handling, secret handling, safe temp files | no |
| `tests/persist.sh` | Disk selection and persistence decisions | yes (mount namespace) |
| `tests/persist-sabotage.sh` | Persistence gate catches planted defects | yes |
| `tests/workflow-gate.sh` | Workflow permissions, SHA pins, cache scoping, artifacts | no |

Typical commands:

```sh
sudo bash tests/branch-gate.sh
bash tests/live-init-gate.sh
bash tests/unit-hardening-gate.sh
bash tests/workflow-gate.sh
bash tests/ingot-hardening-gate.sh
sudo bash tests/rootfs-privilege-gate.sh   # or: unshare -r bash tests/rootfs-privilege-gate.sh
bash tests/kernel-gate.sh
bash iso/build.sh iso                        # real image build (not run here)
nft -c -f iso/rootfs-overlay/etc/copper/firewall.nft   # real ruleset check (host with nft)
```

Skipped tests are reported as skipped and never counted as passing. In
particular, this environment (Windows host) could not run the full ISO build,
a real boot, or workflow executions; `tests/persist.sh` and several root gates
required WSL/Docker and were not all runnable in every environment.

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
- `copper-init` applies sysctl and firewall on a best-effort basis and logs
  failures to the console/serial; a missing `nft` binary or ruleset does not
  halt boot. systemd's `copper-firewall.service` is the enforcing path on the
  default boot.
- The firewall allows all outbound traffic and does not provide per-application
  egress filtering.
- The live overlay upper is mounted `nosuid,nodev` but the overlay mount itself
  is not `nosuid` so installed desktop binaries remain executable; `/tmp`
  compensates with `nosuid,nodev,noexec`.
- Persistence disks are not encrypted and are readable/writable by anyone with
  physical access.
- No real build/boot/QEMU test was performed in this session; see §6.
