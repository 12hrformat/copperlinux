# Copper Veil

Copper Veil is Copper Linux's staged privacy architecture: per-domain
workspaces isolated by transient systemd units, explicit network policy,
time-bounded Privacy Leases enforced by a root-owned gate file and a Landlock
exec helper, a bounded handoff path between domains, and an append-only
Privacy Ledger.

This document describes the implementation on branch `fix/copper-veil`: the
root-only CLI and helpers, the unprivileged GTK 3 configuration GUI, and the
native Niri and Hyprland launchers. There is no daemon and no setuid helper;
the only unprivileged component is the GUI front end, which asks polkit for
administrative authentication through `pkexec` before the root CLI runs.

## 1. Design principles

- **Root-only control plane.** `/usr/bin/copper-veil`, the three helpers, the
  policy files, lease records, gates, and ledger are all root-owned. The
  unprivileged user never gets a privileged helper; a session runs only when
  root starts it.
- **Reuse upstream mechanisms.** Isolation comes from systemd transient units
  (`systemd-run --system --wait`), cgroup/BPF address filtering,
  namespaces, resource limits, and Landlock. Copper Veil adds policy,
  lifecycle, and accounting around them rather than reimplementing them.
- **Fail closed.** Malformed policies, leases, gates, or ledger files; missing
  helpers; unavailable Landlock/openat2/renameat2; unreadable mount tables;
  and overlapping unsafe paths are hard failures, not fallbacks.
- **No arbitrary shell execution.** The CLI never evaluates command text.
  Command arguments are passed as positional argv through `--` to the exec
  helper. `systemd-run` argument expansion is explicitly disabled
  (`--expand-environment=no`) so `$HOME`, `${VAR}`, `%n`, and similar strings
  are delivered verbatim.
- **Honest scoping.** The guarantees and non-guarantees are listed in
  section 5 so callers do not mistake a lease or vanish for something stronger
  than it is.

## 2. Repository and research findings

These findings shaped the implementation:

1. **`systemd-run` expands environment references inside command
   arguments** unless disabled. On the image's systemd 255,
   `--expand-environment=no` preserves `$HOME`, `${HOME}`, `%n`, `$$HOME`,
   spaces, and shell-looking text verbatim; the CLI always passes it.
2. **`systemd-run --pty --wait` has a race on systemd 255.** A fast-exiting
   unit can finish before `systemd-run` attaches its PTY forwarder, losing
   output and leaving `systemd-run` blocked forever. The dedicated
   `copper-veil-pty` helper owns the PTY, tells `systemd-run --wait` to attach
   the unit's standard streams via `TTYPath` to the helper's slave device, and
   forwards bytes itself with bounded buffers and final draining. Non-TTY
   sessions use `--pipe`. The CLI chooses the PTY proxy only when both stdin
   and stdout are terminals.
3. **Busybox compatibility.** `rm --one-file-system` is GNU-only, but Copper
   uses busybox. `remove_tree` replaces it: it validates an absolute non-root
   path, refuses when `/proc/self/mountinfo` reports a mount at or beneath the
   path (and fails closed if mountinfo is unreadable), then runs
   `rm -rf -- "$path"`. Destroy and vanish also preflight the workspace mount
   check before any mutation, so a refused workspace leaves the domain root,
   policy, and ledger intact.
4. **Kernel requirements.** Sessions need namespaces (`NAMESPACES`, `UTS_NS`,
   `IPC_NS`, `USER_NS` availability for systemd hardening, `PID_NS`, `NET_NS`),
   cgroups/BPF (`CGROUPS`, `CGROUP_BPF`, `BPF`, `BPF_SYSCALL`), `SECURITY`,
   `SECURITY_LANDLOCK`, and `landlock` leading the active `CONFIG_LSM` list.
   Landlock compiled in is not enough; the exec helper refuses to run below
   ABI 6 or if scopes are unavailable. With cgroup/BPF device enforcement
   compiled in, packaged units that set `DevicePolicy=closed` are now actually
   confined; iwd is one. The QEMU boot probe's test-only iwd drop-in therefore
   allows `/dev/ttyS0` explicitly so its marker shell can report the start
   result.
5. **Existing Copper pieces are preserved.** Build wiring only adds the Veil
   artefacts, the GUI runtime packages (`python3`, `python3-gi`,
   `gir1.2-gtk-3.0`), and their build-time/CI assertions; tmpfiles adds the
   Veil state directories; existing networking, firstboot, Ingot, and desktop
   components are untouched.
6. **The GUI is an unprivileged client of the root CLI.** It cannot read
   `/var/lib/copper/veil` or `/run/copper/veil` (0700 root) itself and does not
   run privileged code in-process. Every action goes through the fixed argv
   `/usr/bin/pkexec /usr/bin/copper-veil ...` with a sanitized environment,
   bounded runtime and output, and strict parsers. A GUI table therefore
   displays only values that the root CLI has already validated.
7. **A validated snapshot is needed for honest GUI state.** Reading domains,
   leases, and the ledger with separate commands can observe different moments
   or mix stale and fresh data. `copper-veil snapshot [N]` validates all Veil
   state under one state lock, stages output in a root-only temporary file, and
   emits it all-or-nothing. When Landlock is unavailable the snapshot is still
   emitted as a complete document but the command exits 1, and the GUI shows a
   DEGRADED banner rather than an active-enforcement claim.
8. **Native desktop binds can be added without editing user configs.**
   - The vendored Niri skeleton (`niri-skel/.config/niri/config.kdl`) carries
     `Mod+Alt+V { spawn "/usr/bin/copper-veil-ui"; }` directly in its binds
     block; `tests/startniri-gate.sh` checks it exists once and spawns the GUI.
   - Upstream Hyprland honours `HYPRLAND_CONFIG` as an override of the default
     config path, and Lua configs use Hyprland's config-directory `require`
     path to load sibling modules. `iso/starthyprland.sh` therefore writes
     `$user_conf/.copper-veil-session.lua` on each launch and exports
     `HYPRLAND_CONFIG` to it; the generated file does
     `require("hyprland")` and binds
     `hl.bind("SUPER + ALT + V", hl.dsp.exec_cmd("/usr/bin/copper-veil-ui"))`.
     The user's `hyprland.lua` is never edited; an existing `HYPRLAND_CONFIG`
     is respected untouched; symlinked/non-regular wrapper paths and squatted
     temp names are refused; any failure warns and starts the session without
     the hotkey.

## 3. Architecture

### 3.1 Components and installed paths

| Component | Source | Installed path | Role |
|---|---|---|---|
| CLI | `iso/veil/copper-veil` | `/usr/bin/copper-veil` (0755) | Root-only policy, domain, lease, handoff, and ledger commands |
| Exec helper | `iso/veil/copper-veil-exec.c` | `/usr/lib/copper/veil/copper-veil-exec` (0755) | Re-checks the gate, sanitizes environment, applies Landlock, execs the command |
| Handoff helper | `iso/veil/copper-veil-handoff.c` | `/usr/lib/copper/veil/copper-veil-handoff` (0755) | Bounded, symlink-safe copy from source `outbox` to destination `inbox` |
| PTY helper | `iso/veil/copper-veil-pty.c` | `/usr/lib/copper/veil/copper-veil-pty` (0755) | Owns the PTY and forwards I/O for interactive sessions |
| GUI launcher | `iso/veil/copper-veil-ui` | `/usr/bin/copper-veil-ui` (0755) | Unprivileged POSIX sh launcher for the desktop GUI |
| GUI modules | `iso/veil/ui/{main,backend,view}.py` | `/usr/lib/copper/veil/ui/` (0755 dir, 0644 files) | Entry/diagnostics, pure-stdlib backend, GTK 3 view |
| Desktop entry | `iso/rootfs-overlay/usr/share/applications/copper-veil.desktop` | `/usr/share/applications/copper-veil.desktop` | Application-menu launcher calling `/usr/bin/copper-veil-ui` |

All helpers are ordinary root-owned executables invoked by the root CLI or by
the transient unit; none is setuid/setgid. The CLI requires helpers to be
non-symlink regular executables owned by `root:root` and not group/other
writable. The GUI launcher, Python modules, and desktop entry are unprivileged
and root-owned on the image so the logged-in desktop user can read and run
them; none is setuid/setgid, and the GUI never writes Veil state directly.

### 3.2 State layout and path overrides

Defaults:

| Path | Mode | Purpose |
|---|---|---|
| `/var/lib/copper/veil` (`$STATE`) | 0700 root | Persistent state |
| `$STATE/domains` | 0700 root | One directory per persistent domain |
| `$STATE/ledger` | 0700 root | Append-only ledger and rotations |
| `$STATE/ledger/pending` | 0700 root | Pending journal entries (one 0600 file per in-flight handoff, destroy, or vanish) |
| `/run/copper/veil` (`$RUN`) | 0700 root | Runtime state (tmpfs on a booted system) |
| `$RUN/leases` | 0700 root | Lease records and gate files |
| `$RUN/domains` | 0700 root | Ephemeral domain tmpfs mounts |
| `/run/copper-veil` (`$WSROOT`) | 0711 root | Root-owned workspace mount root; `$WSROOT/<name>` is 0711 root |
| `/usr/lib/copper/veil` (`$LIB`) | root-owned | Helper directory |

A domain root (`$STATE/domains/<name>` for persistent, `$RUN/domains/<name>`
for ephemeral) is 0711 `root:root`. Inside are `home`, `inbox`, `outbox`, and
`tmp` directories owned by the domain user (`uid:gid`) mode 0700, plus a
root-owned 0644 `.copper-lease` placeholder, the strict 0600 `policy` file, and
an immutable identity file `.copper-id` (regular, non-symlink, `root:root`,
mode 0600, exactly 37 bytes: a canonical lowercase UUID followed by LF).
`domain_id_read` validates `.copper-id`; every `policy_load` requires it and
exposes it as `POLICY_ID`. `home` is pre-populated with XDG
directories (`.config`, `.cache`, `.local/share`, `.local/state`). Ephemeral
domains are mounted as `tmpfs` with
`mode=0711,size=256m,nr_inodes=16384,nosuid,nodev` and verified in
`/proc/self/mountinfo`.

Environment overrides intended for tests and operators:
`COPPER_VEIL_STATE_DIR`, `COPPER_VEIL_RUN_DIR`, `COPPER_VEIL_WORKSPACE`,
`COPPER_VEIL_LIB`. Each must be a clean absolute non-root path (no `..`, `.`,
duplicate slashes, or trailing slash), not one of a small set of system roots,
and pairwise disjoint (neither equal to nor nested under another).

### 3.3 Policy schema v1

`policy` is a strict 5-line root-owned 0600 file with no extras:

```
version=1
owner=<local user>
network=none|local|internet
persistence=persistent|ephemeral
scope=strict
```

- Domain names match `[a-z][a-z0-9-]{0,31}`.
- `owner` matches `[A-Za-z0-9_.-]+` and is resolved with an exact single
  7-field `/etc/passwd` lookup; UID must be 1000..65534 and GID 1..65534.
  Non-root/system accounts are ineligible.
- The policy file must be regular, `root:root`, mode 0600, non-symlink, NUL-free,
  and match the schema on every load.
- Every `policy_load` also requires the domain's valid `.copper-id` identity
  file; a missing, symlinked, non-root, wrongly-moded, uppercase, or
  wrong-length UUID makes the domain fail closed (for example `domain <name>:
  domain identity file is missing or invalid`). Creating a domain allocates a
  fresh random UUID for `.copper-id`; the identity is stable for the lifetime
  of the domain root and is never rewritten by policy changes. `create`, `list`,
  and snapshot domain rows append `id=<uuid>` after the existing fields; `show`
  appends `id=<uuid>` as its last line. `set-network`, `destroy`, `vanish`, and
  `lease grant` accept optional `--id UUID`; `handoff` accepts optional
  `--from-id UUID` and `--to-id UUID`. The flags are validated under the state
  lock after domain lookup and before any effect or ledger row: an invalid UUID
  is a usage error (rc 2), and a mismatch is a business failure (rc 1) with no
  mutation, pending entry, helper call, or ledger row.

### 3.4 Privacy Lease schema and gate

`lease grant DOMAIN --purpose TEXT --duration DUR [--reusable] [--id UUID]`:

- `--purpose` is 1..256 printable ASCII characters. It is stored in the lease
  file (0600 root) and is **never** written to the ledger.
- `--duration` accepts `N`, `Ns`, `Nm`, or `Nh`; 1..86400 seconds.
- Optional `--id UUID` must match the domain's `.copper-id` after lookup and
  before any lease, gate, or ledger mutation (rc 2 invalid UUID, rc 1 mismatch).
- A random UUID names `$RUN/leases/<uuid>` (0600 root, 15 lines) and
  `$RUN/leases/<uuid>.gate` (0644 root).

Lease record (15 lines):

```
id=<uuid>
domain=<name>
purpose=<text>
network=<none|local|internet>
persistence=<persistent|ephemeral>
owner=<user>
uid=<n>
gid=<n>
state=<issued|active|used|revoked|expired|revoking>
issued_at=<epoch>
expires_at=<epoch>
reusable=<yes|no>
claimed_at=<epoch or ->
unit=<copper-veil-uuid or ->
gate=<absolute gate path>
```

`lease_load` validates ownership/mode/size/NUL/trailing newline, exact field
order, domain/purpose/network/persistence values, UID/GID ranges, state
machine consistency, duration <= 24h, expiry > issued, gate path, and claim
fields.

Gate content is a single line: `active <uuid> <expires_epoch>`, `closed`, or
`revoked`. The gate is written **in place** (truncate/write the same inode,
never renamed), because a running unit bind-mounts it read-only at
`<workspace>/.copper-lease`. Every gate read validates: regular, non-symlink,
root-owned, not group/other writable, 1..256 bytes, no NUL.

Lease lifecycle:

- **grant**: verifies domain and policy, allocates UUID, writes active gate
  and `state=issued` lease, appends `lease.grant`.
- **run** (`lease run UUID -- COMMAND [ARGS...]`): requires state `issued`
  and policy still matching the lease's owner/uid/gid/network/persistence
  (a changed policy invalidates the lease). Claims the lease (`active`,
  `claimed_at`, `unit=copper-veil-<uuid>`, active gate), releases the state
  lock, runs the session, then re-locks. On success the lease settles to
  `used` (or `issued` if `--reusable`), or `expired` if the expiry passed. If
  the gate closes, the exit status is recorded; nonzero results log `failed`
  (or `timeout` when the session hit its runtime limit at/after expiry) with
  `rc=<n>`.
- **revoke**: `revoked` is idempotent (prints `revoked id=<uuid> domain=<name>
  state=revoked`). For `issued`/`used`/`expired` leases it writes the gate
  `revoked`, marks `state=revoked`, and logs `lease.revoke` with
  `was=<state>`. For `active`/`revoking` leases it fails closed until systemd
  confirms the unit is no longer active:
  1. Under the lock it writes the gate `revoked` (a failure warns and still
     proceeds to stop), persists `state=revoking` while keeping `claimed_at`
     and `unit`, and releases the lock for the stop/wait phase (no state lock
     is held across `systemctl stop`, `kill`, or polling).
  2. `unit_state_query` runs `systemctl show --property=LoadState
     --property=ActiveState copper-veil-<uuid>` and accepts only rc 0 with
     exactly two valid lines: `loaded` plus an active-ish state maps to
     `active`; `loaded` plus `inactive`/`failed` maps to `inactive`;
     `not-found` plus `inactive` maps to `missing`. Any error or malformed,
     missing, duplicate, or unexpected line is `query-failed`.
  3. If the unit is `active`, it runs `systemctl stop`; a nonzero stop is
     `stop-failed`. It then polls `wait_unit_stopped` (10 tries, 0.2 s) for
     `inactive`/`missing`; a query error is `query-failed`, and a still-active
     unit gets one `systemctl kill --kill-who=all --signal=SIGKILL` (nonzero is
     `kill-failed`) followed by another 10-try poll (`still-active` if it
     remains active). An already `inactive`/`missing` unit skips stop/kill.
  4. It re-acquires the lock, reloads the lease (success if another caller
     already settled it to `revoked`; unexpected states fail), re-checks and
     re-writes the gate in place (`gate-write-failed`), and re-queries the unit
     (`inactive`/`missing` required, else `still-active` or `query-failed`).
  5. On any failure detail (`stop-failed`, `kill-failed`, `query-failed`,
     `still-active`, `gate-write-failed`) it keeps `state=revoking`, appends a
     `failed` `lease.revoke` row with `was=<original state> <detail>`, prints
     `lease <uuid> revocation is not confirmed: <detail>`, and exits 1. A
     later `lease revoke` retries a `revoking` lease through the same checks.
  6. Only after a successful gate re-check and confirmed unit termination does
     it write `state=revoked` with `claimed_at=-` and `unit=-`, log `ok`
     `lease.revoke` with `was=<original state>`, and print the revoked line.
  If a revoked run exits 0, the CLI forces exit 1 so the ledger row
  (`revoked`, `rc=...`) and CLI exit status agree.
- **expiry sweep**: invoked by mutating commands and lease listing/showing;
  transitions due `issued` leases to `expired`, closes their gate, and logs
  `lease.expire`.
- **cleanup**: settled leases remain under `/run/copper/veil/leases` until
  `/run` is cleared by reboot; there is no automatic garbage collection or CLI
  delete command in this stage. Live `issued`, `active`, and `revoking`
  leases (via `domain_live_leases_unlocked`) block `destroy`, `vanish`, and
  `set-network` for their domain.

### 3.5 Session unit recipe

For a claimed lease the CLI invokes `systemd-run --system --wait
--quiet --expand-environment=no --unit=copper-veil-<uuid>` with:

- **Streams**: `--pipe` for non-interactive runs; for TTY runs, the CLI runs
  `copper-veil-pty -- systemd-run ... --property=StandardInput=tty ...` with a
  fresh PTY and `TTYPath=<slave>`. `copper-veil-pty` rejects `--pty`/`--pipe`
  in its own argument list before the standalone `--`, but stops scanning at
  `--`, so command arguments after it (including literal `--pty`/`--pipe`) are
  forwarded unchanged.
- **Identity and working directory**: `Type=exec`, numeric `User=`/`Group=`,
  `WorkingDirectory=<ws>/home`, `RuntimeMaxSec=<remaining lease seconds>s`,
  `TimeoutStopSec=5s`, `SendSIGKILL=yes`, `KillMode=control-group`.
- **Mount view**: `BindPaths=<domain root>:<ws>`,
  `BindReadOnlyPaths=<gate>:<ws>/.copper-lease`,
  `ReadWritePaths=<ws>`, `InaccessiblePaths=-/home -/root -/run/dbus
  -/run/user -/run/media -/mnt -/media -/srv -/dev/shm -/dev/mqueue -/etc/copper
  -$STATE -$RUN`, `PrivateTmp=yes`, `PrivateDevices=yes`, `PrivateIPC=yes`.
- **Hardening**: `ProtectSystem=strict`, `ProtectHome=yes`,
  `ProtectKernelTunables=yes`, `ProtectKernelModules=yes`,
  `ProtectKernelLogs=yes`, `ProtectControlGroups=yes`, `ProtectClock=yes`,
  `ProtectHostname=yes`, `ProtectProc=invisible`, `RestrictNamespaces=yes`,
  `RestrictRealtime=yes`, `RestrictSUIDSGID=yes`, `LockPersonality=yes`,
  `NoNewPrivileges=yes`, empty `CapabilityBoundingSet` and
  `AmbientCapabilities`, `SystemCallArchitectures=native`, `UMask=0077`,
  `LimitCORE=0`, `LimitNOFILE=1024`, `TasksMax=256`, `MemoryMax=1G`,
  `UnsetEnvironment=LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT LD_DEBUG`.
- **Environment**: `systemd-run --setenv=...` sets a fixed whitelist before
  the exec helper sanitizes again: `HOME`, `PATH`, `TMPDIR`, `USER`, `LOGNAME`,
  `LANG=C.UTF-8`, `TERM` (validated, else `dumb`), `XDG_*` paths,
  `COPPER_VEIL_DOMAIN`, `COPPER_VEIL_INBOX`, `COPPER_VEIL_OUTBOX`.
- **Command**: `env -i PATH=... TERM=... [pty helper --] systemd-run ... --
  $LIB/copper-veil-exec --workspace <ws> --gate <ws>/.copper-lease --lease
  <uuid> -- COMMAND [ARGS...]`. The state lock fd is closed for the child
  (`9>&-`).

### 3.6 Network policy

| Policy | unit properties | Result |
|---|---|---|
| `none` | `PrivateNetwork=yes`, `RestrictAddressFamilies=AF_UNIX`, `IPAddressDeny=any` | No network namespace connectivity; only AF_UNIX |
| `local` | `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`, `IPAddressDeny=any`, `IPAddressAllow=127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 ::1/128 fc00::/7 fe80::/10` | Only loopback, RFC1918, IPv4 link-local, and IPv6 ULA/link-local |
| `internet` | `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6` | Unrestricted IPv4/IPv6/AF_UNIX (UFW/nftables and host network policy still apply) |

Unknown policy values fail closed. `set-network` refuses while any live lease
exists for the domain; otherwise it rewrites the policy atomically and logs
`policy.modify`.

### 3.7 Exec helper contract

`copper-veil-exec --workspace DIR --gate FILE --lease UUID -- COMMAND
[ARGS...]` (and `--check`, which prints the Landlock ABI and scopes):

1. Verifies the gate **before** applying Landlock and again immediately before
   restricting; accepts only a root-owned non-symlink regular file with
   `active <expected uuid> <expiry>`, printable ASCII fields, no trailing
   data, expiry > now, and now >= 1700000000. Any denial exits 126.
2. Sanitizes the environment to the fixed whitelist; required variables must
   be present and non-empty, absolute ones must start with `/`, and no NUL or
   `=` in names/values. Failures exit 125.
3. Requires Landlock ABI >= 6, handles FS rights bits 0..14, and scopes
   abstract UNIX sockets and signals. Rules:
   - `/usr`, `/bin`, `/sbin`, `/lib`, `/lib64`, `/etc`, `/proc`, `/sys`:
     execute, read file, read directory;
   - `/dev`: read/write/truncate/read directory;
   - workspace: every handled FS right except `MAKE_CHAR` and `MAKE_BLOCK`.
   There is no `/tmp` rule; the unit's `PrivateTmp` provides a private tmpfs,
   and `TMPDIR` points at the workspace `tmp/`. Any Landlock setup failure
   exits 125.
4. `execvp`s the command; exec failure exits 127. Usage errors exit 2.

### 3.8 Handoff

`copper-veil handoff --from SRC --to DST --name NAME --yes [--from-id UUID] [--to-id UUID]`

- Prints an explicit warning to stderr: raw bytes are copied, no
  sanitization, no metadata preservation, no archive extraction. `--yes` is
  required. `NAME` matches `[A-Za-z0-9][A-Za-z0-9._-]{0,127}`; source and
  destination domains must differ.
- Under the state lock it verifies both domains, policies, and optional
  identity flags, preflights the ledger (creating it and rotating if already
  at/over 1 MiB), records a `phase=intent` pending journal entry for
  `handoff.copy` (destination root/network/persistence, `name`, `size=-`,
  `sha256=-`, `detail=from=<src>`, destination `.copper-id`, target
  `<dest_root>/inbox/<name>`, destination uid/gid, and current boot id only
  for an ephemeral destination), and then calls the helper with the two root
  paths and name. The intent is written before the helper can create anything.
- Helper contract (`copper-veil-handoff <from_root> <to_root> <name>`):
  validates clean absolute non-symlink roots and distinctness, opens
  `outbox` and `inbox` with `O_NOFOLLOW|O_DIRECTORY`, opens the source via
  `openat2(RESOLVE_BENEATH|RESOLVE_NO_SYMLINKS|RESOLVE_NO_MAGICLINKS)` as a
  regular non-blocking file <= 256 MiB, hashes and copies in 64 KiB chunks
  to a private 0600 temp file in the destination inbox (same filesystem),
  `fchown`s it to the inbox owner, re-checks the source identity/size after
  copying, `fsync`s, re-opens/re-hashes the temp file, atomically installs it
  with `renameat2(RENAME_NOREPLACE)` (never overwrites), `fsync`s the
  directory, and removes the temp on every failure path.
- Exit codes: 2 usage; 3 bad name; 4 bad root/same domain; 5 source rejected
  (missing, symlink, directory, FIFO, oversize, etc.); 6 destination exists;
  7 copy/hash/IO verification failure; 8 kernel feature unavailable
  (`openat2`/`renameat2`/`getrandom`); 9 destination setup/ownership failure.
  Success stdout is exactly `ok name=<name> size=<bytes> sha256=<hex>`.
- CLI on helper failure logs `handoff.deny` with `reason=<rc>`, removes the
  pending intent, propagates the helper's exit code, and treats malformed
  helper success output as exit 7 with `reason=bad-helper-output` (removing the
  pending intent only when the target does not exist, since a target that
  appeared is left for `ledger reconcile`). On valid helper success it rewrites
  the pending entry to `phase=published` with the verified `size`/`sha256`
  before appending `handoff.copy` (domain=<dest>, network/persistence=<dest>,
  name, size, sha256, detail `from=<src>`). A ledger append failure leaves the
  published pending entry for `ledger reconcile`; the pending entry is removed
  only after the ledger row is appended successfully.

### 3.9 Privacy Ledger

`$STATE/ledger/events.log` is a root-owned 0600 append-only TSV file with 11
fields:

```
epoch  event  domain  lease  network  persistence  name  size  sha256  result  detail
```

- Events: `domain.create`, `domain.destroy`, `domain.vanish`,
  `policy.modify`, `lease.grant`, `lease.run`, `lease.revoke`,
  `lease.expire`, `handoff.copy`, `handoff.deny`.
- Results: `ok`, `failed`, `denied`, `timeout`, `revoked`.
- The ledger never records lease purpose, command lines, file contents, or
  credentials. `handoff.copy`/`handoff.deny` names are validated; detail
  fields use non-secret reason/from markers.
- All access holds an exclusive `flock` on `$STATE/.lock`. The lock file is
  validated as root-owned (0600 enforced) non-symlink; commands close fd 9 for
  children.
- Rotation: before an append that would start at >= 1,048,576 bytes, all
  archives `.1`..`.5` and the active log are validated (root:root, 0600,
  regular, non-symlink), `.5` is removed, `.4` to `.5` ... `.1` to `.2` shift,
  the active log becomes `.1`, and a fresh 0600 active log is created. A
  failure
  during preflight/rotation fails closed before the event or action.
- `ledger rotate` on an empty ledger prints `ledger is empty; nothing rotated`
  and creates no archive; otherwise it rotates and prints `ledger rotated`.
- `ledger clear --yes` validates every ledger path, the row schema of the
  active log and all `.1`..`.5` archives, and every pending journal entry
  **before** removing anything; it then removes the active/archived ledger
  files and pending entries, recreates an empty 0600 active log, prints
  `ledger cleared`, and writes no event. A corrupt or symlinked archive or
  pending entry fails closed without removing anything.
- `ledger reconcile` verifies pending journal entries and backfills missing
  audit rows (section 3.10).
- `ledger show [N]` prints the last `N` rows (default 50, range 1..100000).
- A symlinked, non-root, non-0600, or otherwise invalid active/archive ledger
  path makes operations fail closed; `ledger_file_check` is also called
  during layout init and every ledger append/rotation/preflight.

### 3.10 Pending journal and reconciliation

Before an irreversible filesystem effect, the CLI records an intent in the
pending journal; after a verified effect and before the ledger append, it
records publication (handoff) so a crash or ledger write failure cannot lose
the audit row. `$STATE/ledger/pending` is a non-symlink `root:root` 0700
directory. Entries are non-symlink `root:root` 0600 files named by a canonical
lowercase UUID, max 4096 bytes, NUL/CR-free, LF-terminated, with exactly 19
lines in this fixed order:

```
version=1
id=<uuid matching filename>
phase=intent|published
event=handoff.copy|domain.destroy|domain.vanish
domain=<destination or removed domain>
network=none|local|internet
persistence=persistent|ephemeral
name=<handoff name or ->
size=<bytes or ->
sha256=<hex or ->
result=ok
detail=<from=SRC | removed | unmounted-and-removed>
domain_id=<canonical UUID>
root=<clean absolute path>
workspace=<clean absolute path or ->
target=<clean absolute path or ->
uid=<1000..65534 or ->
gid=<1..65534 or ->
boot_id=<canonical UUID for ephemeral ops, - for persistent>
```

Validation is strict: `handoff.copy` accepts `intent` (with `size`/`sha256`
both `-`) or `published` (decimal size <= 12 digits, 64 lowercase hex sha256),
requires a valid handoff name, `workspace=-`, `target=<root>/inbox/<name>`,
uid/gid in range, and `detail=from=<valid domain>`; `domain.destroy` accepts
only `intent` with file/owner/target fields `-` and `detail=removed`;
`domain.vanish` accepts only `intent`, requires `persistence=ephemeral`, the
same `-` fields, and `detail=unmounted-and-removed`. Ephemeral entries require
a valid `boot_id`; persistent entries require `boot_id=-`. `ledger reconcile`,
`ledger clear`, `snapshot`, and pending writes/removals fail closed on any
unexpected entry or invalid pending file.

Operations that create pending entries:

- **handoff**: `phase=intent` before the helper; `phase=published` with the
  verified size/sha256 after helper success but before the ledger append;
  removed after the ledger append succeeds (see 3.8).
- **destroy/vanish**: `phase=intent` after all preflight/guard/tmpfs checks and
  before any unmount or removal, with `root` set to the original domain root,
  `workspace` to its workspace, and `detail=removed` or
  `unmounted-and-removed`; removed only after the ledger append succeeds.

`copper-veil ledger reconcile` takes no arguments. Under the state lock it
first validates every active/rotated ledger file (paths and row schema) and
every pending entry; corrupt input fails closed with rc 1 and no side effects.
It then classifies each pending entry:

- **committed**: the effect is verified. For `handoff.copy` `published`, the
  destination root `.copper-id` must equal the stored `domain_id`, the inbox
  must be a real non-symlink directory owned by the stored uid:gid, and the
  target must be a regular non-symlink file owned by uid:gid with exact size
  and sha256 match. For `domain.destroy`/`domain.vanish`, the original root
  must be absent (with workspace absent) or replaced by a directory with a
  different valid `.copper-id` (also with workspace absent).
- **uncommitted**: the effect is definitively not applied. Handoff `intent`
  with the destination root `.copper-id` matching the stored id and target
  absent; destroy/vanish where the original root still exists with the stored
  `.copper-id`. The pending entry is removed without adding a ledger row.
- **unverifiable**: anything else (ephemeral entry from another boot, missing
  or mismatched destination identity, handoff intent whose target exists,
  published handoff with missing/mismatched inbox or target metadata/hash,
  destroy/vanish with workspace remaining or unrecognized root). The pending
  entry is kept for a later retry.

For each committed entry, `ledger_has_row_unlocked` checks the active log and
`.1`..`.5` archives for a row whose fields 2..11 exactly equal the expected
event/domain/lease `-`/network/persistence/name/size/sha256/`ok`/detail tuple.
An existing row counts as `duplicate`; otherwise the row is appended and
counts as `appended`. The pending entry is removed after the duplicate check
or successful append. Output is exactly:

```
reconcile pending=N committed=N uncommitted=N unverifiable=N appended=N duplicate=N
```

where `committed = appended + duplicate`, `pending = committed + uncommitted +
unverifiable`, and `rc` is 0 on completion or 1 on corrupt input or
append/removal failure.

### 3.11 Snapshot diagnostics

`copper-veil snapshot [N]` is a root-only, read-only view used by the GUI and
available from a root terminal. `N` is 1..100000 (default 50); an invalid count
exits 2 with empty stdout.

Under the state lock it sweeps expired leases, validates every persistent and
ephemeral domain root, policy, and `.copper-id` identity against the other
domain root set, validates every lease record and gate, validates the active
ledger and any existing rotation archives with the same row schema checks as
mutating commands, validates every pending journal entry, then runs the shared
`landlock_probe` for the exec helper in the parent shell (no session is
started). Output is written to a root-owned 0600 staging file
`$STATE/.snapshot.tmp.$$` created with noclobber and verified, and copied to
stdout only after every check and the emit succeed. Any validation or I/O
failure prints nothing on stdout and exits 1. The staging file is removed on
exit and on HUP/INT/TERM.

The document is line-oriented:

```
snapshot=1
@status
state_dir=...
run_dir=...
workspace=...
lib=...
domains=<count>
leases=<count>
ledger_bytes=<bytes>
ledger_events=<count>
ledger_pending=<count>
landlock_abi=<abi>          # when Landlock is available
landlock_scopes=abstract-unix-socket,signal
@domains
name=<n> root=<abs> owner=<u> network=<net> persistence=<p> id=<uuid>
@leases
id=<uuid> domain=<d> state=<s> network=<net> persistence=<p> owner=<u> reusable=<yes|no> expires_at=<epoch>
@ledger
<the last N 11-field TSV ledger rows; absent if there is no active ledger>
```

`landlock_probe` (shared by `status` and `snapshot`) accepts only helper rc 0
with exactly two lines: `landlock_scopes=abstract-unix-socket,signal` followed
by `landlock_abi=<abi>`, where `<abi>` is all digits, has no leading zero, is
at most 12 digits, and is >= 6. Only that exact response is available
(`LANDLOCK_OK=0`; snapshot/status exit 0). Any other result (missing/invalid
helper, nonzero rc, crash, extra/missing/malformed lines, ABI < 6) is degraded
(`LANDLOCK_OK=1`): `@status` carries `landlock=unavailable` and no
`landlock_abi=` line; `landlock_scopes=` echoes the helper's reported scopes
only when it forms a single line matching `[A-Za-z0-9._,-]` of at most 256
characters, otherwise `unavailable`. A complete degraded snapshot prints with
exit 1. Exit status is otherwise `1` with empty stdout when state validation
or output staging fails, and `2` for usage errors. The GUI's backend rejects
any snapshot whose counts, ledger rows, duplicate names/IDs, key order, or
Landlock section disagree with this schema.

### 3.12 Desktop GUI

| Component | Behaviour |
|---|---|
| `/usr/bin/copper-veil-ui` | POSIX sh launcher: fixes `PATH=/usr/bin:/bin`, verifies `/usr/bin/python3` is executable and `/usr/lib/copper/veil/ui/main.py` is a readable file (exit 20 otherwise), then `exec /usr/bin/python3 -I -B <main.py> "$@"` |
| `main.py` | `--check` prints ordered `python`, `backend`, `gtk`, `display`, `pkexec`, `copper_veil`, `result` lines and exits 0 only when all prerequisites are ready, else 1; `--help` exits 0; unknown arguments print usage to stderr and exit 2; with no arguments it opens the GTK view only when ready, otherwise prints the diagnostics to stderr and exits 1 with a pointer to the root CLI in a terminal |
| `backend.py` | Pure standard library, no GTK, no shell. Fixed `/usr/bin/pkexec`, `/usr/bin/copper-veil`, `/etc/passwd`; strict validators mirroring the CLI schemas; fixed-argv privileged runner; sanitized environment; bounded output/time; strict output parsers; operation functions |
| `view.py` | GTK 3 (PyGObject) front end. Displays only validated snapshot values, requires explicit confirmations, never opens a terminal/shell or exposes arbitrary command input |
| `copper-veil.desktop` | Application entry: `Type=Application`, `Exec=/usr/bin/copper-veil-ui`, `TryExec=/usr/bin/copper-veil-ui`, `Terminal=false` |

**Privilege path and bounds.** `main.py --check` treats the GUI as ready only
when `backend` and Gtk 3 import, `DISPLAY` or `WAYLAND_DISPLAY` is set,
`/usr/bin/pkexec` is executable, and `/usr/bin/copper-veil` is executable. The
display check only tests environment presence; a real display connection and a
working polkit authentication agent are still required at run time. Because
`pkexec` is the GUI's fixed privilege bridge, `iso/build.sh` treats
`/usr/bin/pkexec` as a required setuid binary: it pins `root:root` mode 4755
in both the package stage and the final ISO staging, the rootfs-privilege gate
requires it to be present and 4755, and the build extracts it back off the
built ISO to verify mode and ownership rather than trusting the staging tree.

`backend.py` invokes only `/usr/bin/pkexec /usr/bin/copper-veil <validated
args...>`. It copies only session/display variables needed by the polkit agent
(`DISPLAY`, `WAYLAND_DISPLAY`, `XAUTHORITY`, `XDG_RUNTIME_DIR`,
`XDG_SESSION_TYPE`, `XDG_SESSION_ID`, `XDG_SEAT`, `XDG_VTNR`,
`XDG_CURRENT_DESKTOP`, `XDG_SESSION_DESKTOP`, `DESKTOP_SESSION`,
`DBUS_SESSION_BUS_ADDRESS`), sets `PATH=/usr/sbin:/usr/bin:/sbin:/bin` and
`LC_ALL=C`, and drops `COPPER_VEIL_*` and all other caller variables.
Each call runs in its own session (`start_new_session`, stdin `/dev/null`,
binary pipes) with a 120-second timeout and a 32 MiB combined output cap;
timeout or overflow kills the process group. Output must be strict UTF-8 with
no NUL bytes and must match the exact expected schema for that command.
`pkexec` spawn failures, rc 126 (authentication cancelled), rc 127
(authentication/authorization failed), CLI usage rc 2, and other nonzero
results are mapped to typed errors whose user-visible summary is a sanitized
printable last stderr line (max 500 characters). No purpose text, command
line, or file content is logged or printed by the GUI.

**Operations exposed by the backend.**

- Domains: `create_domain` (`create ... --user ... --network ...
  --persistence ...`), `list_domains`, `show_domain`, `set_network`,
  `destroy_domain` (after typed confirmation), `vanish_domain` (ephemeral
  only, after typed confirmation). Domain rows and `show_domain` include the
  `.copper-id` UUID; mutations accept the selected domain's id and pass
  `--id`, `--from-id`, or `--to-id` to the CLI so a stale selection cannot
  target a different domain. The backend owner validator matches the CLI
  account schema `[A-Za-z0-9_.-]{1,32}`.
- Privacy Leases: `grant_lease` (purpose 1..256 printable ASCII, duration
  validated as seconds/`s`/`m`/`h` within 1..86400, optional `--reusable`,
  optional domain id passed as `--id`), `list_leases`, `show_lease`,
  `revoke_lease`. `lease_run_hint(uuid)` returns the root-terminal hint string
  only; the GUI has no `lease run` operation and no command entry.
- Handoff: `handoff` validates domains and name, refuses equal
  source/destination, passes the selected source/destination ids as
  `--from-id`/`--to-id`, and runs `handoff --from ... --to ... --name ...
  --yes` only after the user ticks the explicit raw-copy acknowledgement.
- Ledger: `show_ledger`, `rotate_ledger`, `clear_ledger` (typed `CLEAR`
  confirmation), `reconcile_ledger` (`ledger reconcile`, validating the
  returned counts and `committed == appended + duplicate`, `pending ==
  committed + uncommitted + unverifiable`), and `snapshot` for the
  Overview/tables.

**View behaviour.** The window has six tabs: Overview, Domains, Leases,
Handoff, Ledger, and Diagnostics / Help. All action buttons start disabled
until a `snapshot` succeeds. Backend calls run in worker threads and return
through `GLib.idle_add`; a generation counter and busy flag ignore stale
results and prevent concurrent actions. On refresh success the Overview and
tables show the validated status (including `ledger_pending` as "Pending
journal"), domains (with an `Id` column), leases, and ledger, with an ACTIVE
banner when Landlock is available or a DEGRADED banner naming the unavailable
scopes when it is not. On any refresh error the GUI clears all state/tables,
shows UNAVAILABLE with the error summary, and disables action buttons. After
every successful mutating action the GUI reloads state from a fresh snapshot;
the Show domain / Show lease detail actions do not trigger a refresh and only
update their detail pane. Domain mutations, lease grants, and handoffs pass
the selected row's captured id (captured before starting the worker thread) to
the backend. The Ledger tab has a "Reconcile pending" button that runs
`ledger reconcile` and displays the validated counts; its clear/rotate/
reconcile buttons are enabled only while a validated snapshot is loaded, and
clear still requires the typed `CLEAR` confirmation. The view has exactly
eight `Gtk.Entry` widgets (domain name, owner, typed domain confirmation,
lease purpose, lease duration, handoff file name, typed `CLEAR` confirmation,
and the read-only lease run hint); all other output is non-editable labels or
text views. The lease run hint is populated only when the selected lease state
is `issued`; settled/claimed leases show no hint. The Ledger tab requests
1..100000 rows (default 200). The Diagnostics / Help tab documents the pkexec
model, the Niri and Hyprland shortcuts, root-terminal commands,
`copper-veil-ui --check`, and enforcement limits; it has no command entry and
no shell/terminal launcher.

### 3.13 Native desktop integration

- **Application menu:** `copper-veil.desktop` starts the GUI directly with
  `Terminal=false` and no field codes.
- **Niri:** the shipped skeleton
  `iso/rootfs-overlay/usr/share/copper/niri-skel/.config/niri/config.kdl`
  includes `Mod+Alt+V   { spawn "/usr/bin/copper-veil-ui"; }` in its binds
  block (next to `Mod+V`/`Mod+W`). `tests/startniri-gate.sh` asserts the bind
  is present, spawns `/usr/bin/copper-veil-ui`, and appears exactly once.
- **Hyprland:** `iso/starthyprland.sh` runs before launching Hyprland. Unless
  `HYPRLAND_CONFIG` is already set (in which case it warns that it is leaving
  the user's configuration and the Copper Veil wrapper untouched and adds no
  hotkey), it refuses a symlink/non-directory `$user_conf`, refuses a
  symlinked/non-regular wrapper path, and creates a private temporary file
  beside `$user_conf/hyprland.lua` with `umask 077` plus noclobber (O_EXCL),
  verifying ownership and mode 0600 before writing:

  ```lua
  -- Generated by starthyprland on every launch; do not edit.
  require("hyprland")
  hl.bind("SUPER + ALT + V", hl.dsp.exec_cmd("/usr/bin/copper-veil-ui"))
  ```

  It installs the wrapper as `$user_conf/.copper-veil-session.lua` with
  `mv -f`, exports `HYPRLAND_CONFIG` to it, and announces
  `Copper Veil: SUPER + ALT + V opens the Copper Veil GUI`. On any refusal or
  failure it removes its temporary file, warns, and ensures `HYPRLAND_CONFIG`
  is unset so the Hyprland session still starts without the hotkey. The user's
  `hyprland.lua` is never modified.

### 3.14 Domain removal and atomicity

- `destroy NAME --yes [--id UUID]` works for both persistence modes. It
  refuses while live leases exist; validates the optional identity flag after
  lookup before any effects; validates the workspace with
  `workspace_removal_check` before any mutation; refuses a mounted
  non-ephemeral root; after the guards and tmpfs check it records a
  `domain.destroy` `phase=intent` pending entry before unmounting/removing;
  unmounts and verifies an ephemeral tmpfs root before removing it; removes
  the root and workspace with `remove_tree`; appends `domain.destroy`
  (`unmounted-and-removed` for ephemeral, `removed` for persistent) and
  removes the pending entry only after the ledger append succeeds. A failed
  append leaves the pending intent for reconciliation.
- `vanish NAME --yes [--id UUID]` applies only to ephemeral domains. It
  verifies the optional identity and that the root is a tmpfs mount, refuses
  live leases, preflights the workspace, records a `domain.vanish`
  `phase=intent` pending entry after the checks and before unmounting, unmounts
  and verifies unmount, removes root and workspace, appends `domain.vanish`,
  and removes the pending entry only after the ledger append succeeds.
- `workspace_removal_check` verifies the workspace path is not a symlink, is
  a root-owned directory, and has no mount at/beneath it. `path_mount_refusal`
  fails closed if `/proc/self/mountinfo` is unreadable. Any nested mount under
  a domain root blocks `remove_tree`, so the root is preserved and the
  operation fails without logging. `set-network NAME NETWORK [--id UUID]` also
  verifies the optional identity under the lock before rewriting the policy or
  appending `policy.modify`.

## 4. CLI reference and exit codes

Root-only except `help`, `--help`, and `-h` (which print usage). Invoked as
`copper-veil <command> [args...]`:

```
create NAME --user USER --network none|local|internet --persistence persistent|ephemeral
list
show NAME
policy NAME
set-network NAME none|local|internet [--id UUID]
destroy NAME --yes [--id UUID]
vanish NAME --yes [--id UUID]
lease grant DOMAIN --purpose TEXT --duration DUR [--reusable] [--id UUID]
lease run UUID -- COMMAND [ARGS...]
lease list
lease show UUID
lease revoke UUID
handoff --from DOMAIN --to DOMAIN --name FILE --yes [--from-id UUID] [--to-id UUID]
ledger show [N]
ledger rotate
ledger clear --yes
ledger reconcile
status
snapshot [N]
help | --help | -h
```

Domain IDs are the immutable UUIDs from `.copper-id`. The optional identity
flags are validated under the lock after domain lookup and before any effect:
a malformed/missing value or duplicate flag is a usage error (rc 2), and a
value that does not match the domain's `.copper-id` fails with rc 1 and no
mutation, pending entry, helper call, or ledger row.

Exit codes: `0` success, `1` business/security failure (fail closed), `2`
usage/validation error, helper-specific codes from `handoff` (3..9), and the
session's exit status from `lease run` (with forced `1` for revoked leases
whose session returned 0; contract failures such as helper missing are 1).
`ledger reconcile` exits 0 after processing (printing the exact counts line in
section 3.10) and 1 on corrupt input or append/removal failure.
`status` is a root-only read-only summary: it runs the expiry sweep, prints
the configured paths, domain/lease counts, active ledger bytes/rows, and the
shared `landlock_probe` result (section 3.11); it exits 1 when the probe is
degraded/unavailable so enforcement state is never reported as healthy by
default.
`snapshot [N]` prints the validated snapshot document in section 3.11 and
exits 0 when Landlock is available, 1 for a complete degraded snapshot or
validation/emission failure, and 2 for usage errors.

### 4.1 Desktop GUI launcher

```
copper-veil-ui            open the GUI (requires ready prerequisites)
copper-veil-ui --check    print prerequisite diagnostics key=value lines
copper-veil-ui --help     show usage
```

The launcher exits 0 on a successful GUI session or `--help`, 1 when the GUI
cannot run (missing prerequisites or GTK startup failure), 2 on unknown
arguments, and 20 when `/usr/bin/python3` or the installed `main.py` is
missing/unreadable. `--check` prints, in order, `python`, `backend`, `gtk`,
`display`, `pkexec`, `copper_veil`, `result` and exits 0 only for
`result=ready`, otherwise 1. `--check` is diagnostic only: a missing pkexec or
CLI is reported and the root CLI remains available in a terminal.

## 5. Security model, threat model, and explicit limits

### 5.1 Trust boundary and assets

- **Trusted:** root, the root-owned CLI and helpers, systemd PID 1, the
  kernel, and the root-owned policy/lease/ledger files. For desktop
  authentication, `pkexec`, polkit, the session's authentication agent, the
  D-Bus session bus, and the display server are trusted to present the
  authorization prompt and enforce the polkit decision.
- **Untrusted:** the session command and any process running as the domain
  user inside the session, other unprivileged local users, files placed in
  domain `home`/`inbox`/`outbox`/`tmp`, and all GUI input and environment
  variables. The GUI process and the arguments it sends are untrusted from
  root's perspective: the root CLI validates every field again.
- **Protected assets:** the host filesystem outside the workspace, other
  domains' data, Veil state under `$STATE`/`$RUN`, the ledger, root
  authorization (the GUI must not become a way to run arbitrary root
  commands), and network reach beyond the policy.

### 5.2 Protections in this stage

- Sessions run as the domain's unprivileged UID/GID in a transient systemd
  unit with namespaces, cgroup limits, `NoNewPrivileges`, empty capabilities,
  a read-only system view with only the workspace writable, and
  inaccessible home/state/runtime paths.
- Network policy is enforced at address-family and IP-address level by
  systemd unit properties (BPF/cgroup and namespace mechanisms), with `none`
  removing network connectivity via `PrivateNetwork=yes`.
- Landlock provides a second, process-level filesystem boundary: read-only
  system trees, `/dev` limited to read/write/truncate/list, and only the
  workspace writable (no character/block device creation); scopes restrict
  abstract UNIX socket and signal interactions.
- Lease gates are re-verified by the exec helper at bind time and again just
  before Landlock restriction, so a stale/revoked/expired/wrong lease cannot
  exec the command; expiry is enforced both by lease bookkeeping and by the
  helper's clock check.
- Revoking a running lease closes the gate, stops the unit, escalates to one
  SIGKILL if needed, re-checks the gate and unit state under the lock, and
  records the outcome; the lease stays recoverable `revoking` until systemd
  confirms termination, so an unconfirmed stop cannot be reported as revoked.
- Domain roots carry an immutable root-only `.copper-id`; identity flags on
  mutations and handoffs are checked under the state lock before any effect,
  so a GUI or caller acting on a stale domain rows fails instead of touching a
  different domain with the same name.
- Handoff never follows symlinks, never overwrites, enforces a 256 MiB bound,
  verifies size/hash, and cleans temp files on failure. Handoff and domain
  removal record pending journal intent before the filesystem effect and keep
  enough metadata to verify committed effects and backfill missing ledger rows
  through `ledger reconcile`.
- All state mutations are serialized by the state lock; ledger rotation/clear
  validate every affected path, ledger row schema, and pending entry before
  deleting anything; every append is checked by byte delta/last row and rolled
  back if the write is partial.
- `snapshot` validates all Veil state and probes Landlock under the same lock
  and stages output in a root-only 0600 temporary file, so the GUI never
  displays a partial or torn mixture of domain/lease/ledger data and an I/O or
  validation failure produces no snapshot rather than a partial one.
- The GUI runs as the unprivileged desktop user, has no direct read/write path
  to Veil state, and never spawns a shell or a user-selected program. Root
  operations go only through the fixed argv
  `/usr/bin/pkexec /usr/bin/copper-veil ...`, with a sanitized environment, a
  120-second timeout, a 32 MiB output cap, process-group termination on
  overflow/timeout, strict UTF-8/schema parsing, and typed error summaries.
  Domain mutations, lease grants, and handoffs include the selected domain id
  flags captured when the action is invoked.
- The GUI requires explicit user intent for destructive operations: typed
  domain name for destroy, ephemeral-only vanish with typed name, raw-copy
  checkbox for handoff, typed `CLEAR` for ledger clear, and revoke only for a
  selected lease. Lease run hints are read-only and shown only for `issued`
  leases; the GUI has no command or terminal entry.
- Desktop integration only binds a fixed path to `/usr/bin/copper-veil-ui`.
  The Hyprland wrapper is regenerated from fixed content each launch and
  refuses symlinked/non-regular targets, unsafe temp files, or overwriting an
  existing `HYPRLAND_CONFIG`.

### 5.3 Explicit non-goals and limitations

These are known limits of the current stage; do not describe Copper Veil as
providing more than this:

- **Root is trusted.** A root caller can invoke helpers directly, alter state,
  or bypass the CLI. For example, root calling `copper-veil-exec` directly
  outside the transient unit does not receive the unit's namespace/mount
  restrictions (Landlock still applies to handled filesystem rights, but this
  is not the intended interface). The CLI and helpers must remain root-owned
  and not group/other writable; environment path overrides are only for
  trusted tests/operators.
- **Landlock is filesystem-only here.** `handled_access_net` is 0. FS right
  bit 15 (`IOCTL_DEV`) is deliberately not handled, so device ioctls keep
  their existing kernel behavior. `/etc`, `/proc`, and `/sys` are readable,
  and system binaries/libraries are readable/executable. There is no `/tmp`
  Landlock rule; the private tmpfs from `PrivateTmp` and `TMPDIR` cover it.
  Landlock requires ABI >= 6; older kernels cause explicit skips in the gate
  and fail-closed setup in the helper.
- **Network policy is not anonymity.** Copper Veil does not provide Tor, a
  VPN, a proxy, DNS leak protection, or per-application firewalling beyond
  the unit's address rules and the host's firewall. `internet` permits
  unrestricted IPv4/IPv6/AF_UNIX; `local` permits loopback, RFC1918,
  IPv4 link-local, and IPv6 ULA/link-local; `none` removes connectivity but
  still allows AF_UNIX. Name resolution and host network services are not
  further isolated in this stage.
- **Hostname is not hidden.** `ProtectHostname=yes` prevents hostname
  changes in the unit's UTS namespace, but the host name can still be read
  by the session; it is not an anonymity control.
- **Revocation is not retroactive.** Revoking or expiring a lease stops
  future execution and running units, but cannot undo data a compromised
  session already read, wrote, exfiltrated, or staged before revocation.
  Revocation relies on systemd being able to stop/kill the unit and answer
  state queries; if termination cannot be confirmed, the CLI exits 1, records
  a `failed` row with the failure detail, keeps the gate revoked, and leaves
  the lease in `revoking` so a later retry can finish. A failed stop is never
  reported as `revoked`.
- **Ephemeral is not secure erasure or encryption.** Ephemeral domains use a
  RAM-backed tmpfs `/run` and are removed on `vanish`/`destroy`/reboot, but
  swap, zram, hibernation/suspend images, and residual memory may retain
  data. Persistent domains are ordinary root-owned files with no Veil-level
  encryption. Copper Veil makes no physical erasure, anti-forensic, or disk
  encryption claim.
- **Coarse resource limits.** `MemoryMax=1G`, `TasksMax=256`,
  `LimitNOFILE=1024`, and `LimitCORE=0` are blunt caps, not full CPU/memory
  isolation or side-channel protection. There are no dedicated CPU quotas in
  this stage.
- **Handoff is a byte copy.** It does not sanitize file contents or metadata
  (the new file is owned by the destination user mode 0600; source mtime/ACL
  are not preserved), does not extract archives, and does not scan for
  malware. It refuses overwrite and files over 256 MiB. Name collisions are
  caller-visible via exit code 6.
- **Wall-clock expiry.** Lease expiry uses the host clock; clock manipulation
  by root is trusted. The helper rejects clocks before 1,700,000,000 to catch
  gross misconfiguration.
- **Ledger is local and root-readable only.** Tamper resistance is limited
  to permissions, ownership, symlink checks, and fail-closed validation;
  it is not an append-only external/WORM log. It records events and metadata
  only (no purpose, command arguments, or contents). The pending journal
  covers handoff and domain removal intents/publications so `ledger reconcile`
  can verify effects and backfill missing rows, but it is not a general
  write-ahead log for every command; a committed operation whose pending entry
  was never written (or was removed) cannot be reconstructed. Appends verify
  the byte delta and last row and attempt to truncate back on a partial write,
  with no fsync/external durability guarantee.
- **Domain identity is an integrity marker, not authentication.** `.copper-id`
  detects domain replacement and lets callers fail on stale selections, but it
  is an ordinary root-owned file: root can alter state, and it is not a
  cryptographic secret or signature.
- **Desktop GUI is a convenience front end, not a new enforcement boundary.**
  It runs as the logged-in user with the same trust as any other user
  application. It depends on GTK 3, PyGObject, pkexec, polkit, a working
  authentication agent, and a live display; `--check` only tests file
  executability/readability and display environment presence, not that the
  agent or display actually works. The GUI intentionally does not expose
  `lease run`, arbitrary command execution, policy-file editing, or any
  terminal; those remain root-terminal/CLI operations. The pkexec
  authentication dialog is a user decision point and could be subject to
  social engineering; Copper Veil cannot make authorization prompts
  trustworthy. The GUI displays the CLI's validated snapshot, including a
  DEGRADED state when Landlock is unavailable; it must not be read as proof of
  kernel enforcement when the banner is degraded. A degraded snapshot still
  allows operations the root CLI permits (for example ledger or domain
  management); launches that need the exec helper remain refused by the CLI.
- **Desktop integration is image/session specific.** Only the shipped Niri
  skeleton carries the `Mod+Alt+V` bind; an existing user Niri config is not
  modified. The Hyprland hotkey is added only when launching through
  `starthyprland` and is skipped with a warning when `HYPRLAND_CONFIG` is
  already set or the wrapper path is unsafe. There is no tray, portal,
  session-menu, or installer integration. Live Niri and Hyprland sessions,
  polkit authentication prompts, and the GTK window under a real display
  server have not been exercised in this environment (see Testing).
- **Boot validation is limited to QEMU CI.** The `build` job builds the
  kernel, stages the GUI packages, builds the ISO and passes the five QEMU boot
  gates (default systemd/iwd/network, USB, SCSI, wizard and systemd-only).
  Real hardware, Wi-Fi hardware, and interactive desktop sessions were not
  exercised in this environment (see Testing).

## 6. Testing and evidence

The dedicated gates are `tests/veil-gate.sh` (CLI, helpers, transient units,
Landlock) and `tests/veil-ui-gate.sh` (GUI launcher, backend unit tests, root
integration through a fake elevate wrapper, GTK 3 smoke, desktop wiring).
Both are wired into the CI presence/syntax checks in
`.github/workflows/build-iso.yml`, into `tests/workflow-gate.sh`, and into
`tests/branch-gate.sh`. `branch-gate.sh` records a gate as skipped (never as
passing) when that gate reports any explicit `skip` lines.

On this workspace the gates were run as root under WSL Ubuntu 24.04 (systemd
255, Landlock ABI 7, x86_64, dash, busybox, gcc, mount/tmpfs available;
`python3-gi` and `gir1.2-gtk-3.0` were installed locally to exercise the GTK
smoke section under `broadwayd`):

- `tests/veil-gate.sh`: `692 passed, 1 failed, 0 skipped`. The single failure
  is the pre-existing interactive PTY session test (`lease run` under
  `script`): this WSL systemd reports the transient unit as `status=208/STDIN`
  and the CLI records `failed rc=1` instead of the expected rc 4. The failure
  remains visible and is not counted as passing or skipped; all other 692
  checks pass, including the new identity, pending/reconcile, revocation,
  `landlock_probe`, and PTY helper sections.
- `tests/veil-ui-gate.sh`: `passed 162`, `skipped 0`, `failed 0` (37 static
  checks, 96 Python unit checks, 16 root integration steps, 13 GTK 3 smoke
  checks)
- `tests/rootfs-privilege-gate.sh`: all passed (24 checks; now requires
  `/usr/bin/pkexec` present, root-owned, and mode 4755)
- `tests/polkit-gate.sh`: all passed (16 checks; includes pkexec setuid pins
  and ISO readback)
- `tests/workflow-gate.sh`: all passed (27 checks)
- `tests/config-gate.sh`: all passed (188 `ok` checks)
- `tests/starthyprland-gate.sh`: all passed (68 `ok` checks, including the 27
  Copper Veil wrapper, override, warning and temp-file cases)
- `tests/startniri-gate.sh`: all passed (110 `ok` checks, including case 25b
  asserting the shipped Niri Copper Veil bind)
- `tests/branch-gate.sh` (full workspace run as root): not completed locally on
  this change. The full-suite run previously recorded in this document predates
  these edits; on this workspace the script exceeded 15 minutes inside the
  pre-existing `persist-sabotage.sh` check (before either Veil gate ran), so no
  updated full-suite summary is claimed here. Every gate listed above was
  exercised individually; the only failing check is the pre-existing WSL PTY
  environment failure in `veil-gate.sh`, and CI runs the full suite on Ubuntu
  24.04.

GitHub Actions CI (`.github/workflows/build-iso.yml`) on commit `bbdb25b`
(run `50602110775`) completed the full `build` job: it compiled the kernel with
the required Landlock, namespace and cgroup options, staged
`python3`/`python3-gi`/`gir1.2-gtk-3.0` into the rootfs, created
`iso/out/copper.iso`, and passed all five QEMU boot gates (`boot-gate.sh`
default, `--usb`, `--scsi`, `--serial`, `--systemd`). The iwd boot-gate probe
was first reproduced locally under WSL QEMU/KVM against the failed ISO: with
cgroup device policy enforced, the probe's `ExecStartPost` shell could not
open `/dev/ttyS0`; granting `DeviceAllow=/dev/ttyS0 rw` in the test drop-in
fixed the probe. The CI `checks` job runs the full gate suite on Ubuntu 24.04,
where the 13 GTK smoke checks are explicit skips because the runner lacks
GTK 3 Python bindings and a display.

Coverage of `tests/veil-gate.sh`:

- Static checks: sources/branch wiring, LF/newline hygiene, `dash -n` and
  `busybox sh -n`, all three helpers compiled with
  `-std=c11 -Wall -Wextra -Werror -O2`, no setuid modes, removal-preflight and
  two-pass ledger-clear ordering, lock ordering around session execution, and
  build/workflow/kernel assertions (namespaces, cgroups/BPF, Landlock and
  `CONFIG_LSM` leading with `landlock`).
- Root runtime: layout and modes, path overrides, non-root CLI behavior,
  policy/lease/gate validation and corruption fail-closed cases, lease
  lifecycle/expiry/durations/reuse, ledger schema/rotation/archives/clear and
  preflight failures, ephemeral tmpfs create/vanish/destroy, direct exec
  helper Landlock and environment tests, real transient systemd sessions for
  isolation/network policies/exit codes/timeouts/background and foreground
  revocation, PTY + busybox sh sessions, handoff CLI and direct helper
  contract tests (including symlink/FIFO/oversize/collision/temp cleanup and
  seccomp fault injection for `openat2`, `renameat2`, `getrandom`, `fsync`,
  `fchown`), mount-refusal preflights for destroy/vanish, and snapshot
  validation/corruption/emission tests. New sections cover:
  - **domain identity:** `.copper-id` root:root 0600 37-byte canonical
    lowercase UUID + LF checks; 18 usage-error tests for missing, duplicate,
    and invalid `--id`/`--from-id`/`--to-id` values; matching-ID flows for
    set-network, lease grant/revoke, handoff, destroy, and vanish with ledger
    rows; mismatch tests proving rc 1, empty stdout, exact stderr, unchanged
    state tree, no pending entry, and no helper call; fail-closed list/snapshot
    checks for missing, 0644, symlinked, uppercase, no-LF, and non-root
    `.copper-id` files plus invalid `owner=bad;owner`.
  - **pending journal and reconcile:** a 14-entry fixture mixing committed,
    uncommitted (target absent / original root present), and unverifiable
    (missing target, mismatched identity, workspace remains, another boot)
    entries, exact reconcile counts on first and second runs, duplicate
    detection against the active log and `.1` archive, exact appended rows,
    preservation of archive `.1`, idempotent second reconcile, `ledger clear`
    removing archives/pending, snapshot `ledger_pending=14`, and five corrupt
    input cases (0644 mode, 20th line, symlinked entry, non-UUID filename,
    invalid row in archive `.1`) failing reconcile/clear/snapshot with no side
    effects.
  - **revocation state machine:** a PATH-prefixed root-owned fake `systemctl`
    driving exact call counts and state transitions for query failure, stop
    failure, kill failure, and still-active after 10 active polls, plus three
    `revoking` retry paths (already inactive, stop to inactive, kill to
    inactive); each asserts stdout/stderr, gate, lease state/claim/unit, and
    exact failed/ok ledger rows.
  - **`landlock_probe`:** 12 checks for helper availability, exact two-line
    reply, ABI boundary/canonical digits, malformed/extra/nonzero responses,
    crash, safe/unsafe reported scope sanitization, and snapshot degraded
    `landlock=unavailable` output with exit 1.
  - **PTY helper:** a root-owned fake `systemd-run` logging its argv verifies
    the four fixed `StandardInput/Output/Error=tty` and `TTYPath=/dev/pts/<n>`
    properties, preservation of flags and command arguments after `--`
    (including literal `--pty`/`--pipe`), and rc 2 rejection of `--pty`/`--pipe`
    before `--` with no helper invocation.

Coverage of `tests/veil-ui-gate.sh`:

- **Static (37 checks):** launcher shebang and parsing under `bash`, `dash`
  and `busybox sh`, fixed PATH/no-shell/no-sudo/no-network-tools checks,
  missing-module exit 20, desktop-entry fields and safe `Exec`, Niri bind
  present exactly once and spawning `/usr/bin/copper-veil-ui` plus its
  `startniri-gate.sh` assertion, Hyprland wrapper content/override warning/
  refusal warnings/safe temp-file idiom/dot-file temp candidates and
  `HYPRLAND_CONFIG` export plus `starthyprland-gate.sh` coverage,
  `build_copper` installing the CLI, helpers and GUI modules with the right
  modes, `build_gui` installing `python3`, `python3-gi`,
  `gir1.2-gtk-3.0` and checking the Gtk typelib,
  `assert_shell_scripts_parse` including `iso/veil/copper-veil-ui`,
  workflow/branch-gate wiring, backend/view/main forbidden-construct scans,
  fixed constants, exactly eight `Gtk.Entry()` widgets with only the run hint
  made non-editable, read-only hint only for `issued`, typed confirmations,
  help text documenting the shortcuts/commands/no command entry, and headless
  `main.py --check`/`--help`/bad-usage/refusal-to-open behavior.
- **Python unit checks (96 checks, headless):** validator acceptance and
  rejection for domains/owners/networks/persistence/purpose/duration/UUID/
  handoff names/counts/booleans and `/etc/passwd` eligibility (with a temp
  fixture), owner-regex parity with the CLI policy/account grammar, sanitized
  environment whitelist, bounded runner process-group timeout/output-limit/
  invalid-UTF-8/NUL/spawn-failure handling, fixed pkexec/CLI argv construction
  (including validated domain identity flags on mutations, grants, and
  handoffs), strict parsers for lease rows/show, ledger rows/text, pending
  journal/snapshot parsing (ordering, duplicates, counts, `ledger_pending`,
  `id=` rows, reconcile count consistency, Landlock sections, rc0/rc1
  semantics), all backend operation output/argv validation and error mapping,
  `reconcile_ledger`, `lease_run_hint`, and `main.py` probe/argument handling.
- **Root integration steps (16 steps):** compiles the three C helpers clean,
  creates a temporary state/run/workspace/lib fixture and a non-setuid fake
  `elevate` wrapper that logs its argv and execs the real root CLI with test
  state overrides, then checks: fixture creation, invalid GUI inputs rejected
  before the wrapper is invoked, persistent domain create/show/list layout,
  `set_network` ok/unchanged, snapshot validation with real Landlock
  state, ephemeral tmpfs creation and layout, lease grant/list/show plus
  live-lease lock, handoff raw copy with ownership/hash, handoff refusals
  propagated from the CLI (collision rc 6, missing rc 5), ephemeral lease
  blocking vanish then revoke/settle/vanish, idempotent revoke and destroy of
  the persistent domain, ledger lifecycle rows containing no purpose or file
  contents, rotation archives and empty-ledger handling, clear validation/
  recreation, snapshot fail-closed on a corrupted policy and recovery after
  repair, and an audit that the wrapper only ever received fixed
  `copper-veil` argv (no `sudo`, `lease run`, or shell). When tmpfs mounting is
  unavailable, ephemeral-dependent steps report explicit skips and ledger
  assertions adapt; on this run `TMPFS_OK=1` so none were skipped.
- **GTK 3 smoke checks (13 checks, run headlessly via `broadwayd`):** initial
  six tabs/actions disabled; refresh populates overview, domain, lease and
  ledger tables; available Landlock shows ACTIVE and enables loaded actions;
  degraded Landlock shows DEGRADED and refusal text; refresh error clears
  state/tables and disables actions; typed domain confirmation gates destroy
  and ephemeral-only vanish; issued lease shows the read-only run hint while
  settled lease hides it; handoff requires the explicit raw-copy checkbox;
  typed `CLEAR` gates ledger clear while rotate needs loaded state;
  guarded/unavailable/busy callbacks never invoke the backend; stale refresh
  results are ignored by generation checks; the reconcile action formats the
  validated counts and stays gated by loaded state; and detail actions skip
  the refresh while mutations pass captured selected domain ids. If Gtk 3
  typelib or a usable display is unavailable, every smoke check emits an
  explicit `skip` and none is counted as passing.

Across both gates and the Niri/Hyprland gates, a prerequisite that is
genuinely unavailable produces explicit `skip` lines counted separately;
skips are never passing.

Limitations of the evidence:

- Not run locally in the WSL workspace: full ISO build, kernel build, chroot
  package installation of `python3`/`python3-gi`/`gir1.2-gtk-3.0`, and
  QEMU/ISO boot. Those completed in the GitHub Actions CI `build` job (see
  above). Still unexercised: real hardware and Wi-Fi validation, a live Niri
  or Hyprland session, a real pkexec/polkit authentication prompt, manual
  human interaction with the GUI window, and running the two Veil gates
  inside the built image.
- The GTK smoke tests run against a headless `broadwayd` display and drive
  the view through its real GTK widgets and callbacks, not through a visual or
  manual session.
- The CI `checks` job does not provision GTK 3 Python bindings or a headless
  GTK display backend. On a runner without them the 13 smoke checks are
  explicit skips and `branch-gate.sh` records `veil-ui-gate.sh` as skipped
  (not passing); root integration also reports explicit skips if root, a C
  compiler, or tmpfs is unavailable.
- The target Copper kernel (6.12) is expected to satisfy the Landlock ABI >= 6
  requirement, but only the WSL test kernel was exercised. CI on hosts with
  older kernels or missing prerequisites will report explicit skips.

## 7. Next stages

1. Run both `tests/veil-gate.sh` and `tests/veil-ui-gate.sh` inside the target
   image (or a booted live session) and validate on real hardware. CI already
   builds the kernel with `CONFIG_LSM="landlock,yama"`, namespaces, cgroups/BPF
   and Landlock, installs `python3`, `python3-gi` and `gir1.2-gtk-3.0`, and
   passes the five QEMU boot gates.
2. Exercise the GUI in real Niri and Hyprland sessions: application menu,
   Niri `Mod+Alt+V`, Hyprland `SUPER + ALT + V` (fresh wrapper, pre-existing
   `HYPRLAND_CONFIG`, unsafe wrapper path), the pkexec/polkit
   authentication prompt, and degraded-Landlock display on an older kernel.
3. Optionally provision GTK 3 Python bindings, the Gtk typelib and a headless
   display backend in the CI checks job so the 13 GTK smoke checks run there
   instead of being reported as explicit skips.
4. Potential later hardening (not implemented, requiring design review):
   network-side policy enforcement for DNS/proxy/anonymity goals, explicit
   CPU/IO resource controls, ledger durability/forwarding, lease-holder
   visibility, and cleanup policy for settled leases. `lease run` and policy
   editing remain root-terminal operations by design.
5. Keep `COPPER-VEIL.md`, the kernel/build assertions, and both gates in sync
   whenever schemas, unit properties, GUI operations, desktop binds, or
   helpers change.
