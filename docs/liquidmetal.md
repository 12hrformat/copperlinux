# LiquidMetal

LiquidMetal is Copper's graphical software manager. It is a GTK 3 application
available independently of the Niri desktop and launched with:

```sh
liquidmetal
```

It is a front end to Ingot, not a second package manager. Ingot remains the
sole authority for repository trust, package integrity, dependency handling,
file ownership, installation, removal, transaction journaling and recovery.

## User experience

- **Discover:** browse the signed Ingot index in pages, search package names
  and categories, and open package details. Signed descriptions are loaded on
  demand and cached only for the current catalog snapshot.
- **Installed:** see the package names and versions recorded by Ingot, filter
  the list, and request removal after confirmation.
- **Updates:** manually check installed packages against signed package
  metadata, see per-package progress and partial-check failures, inspect the
  available changes and explicitly request one update or an Ingot update-all
  transaction. LiquidMetal never silently applies updates.
- **Activity:** see a session-local record of operations initiated through
  this window and their outcomes.

The UI uses the GTK 3 and PyGObject runtime already staged for Copper Veil.
It does not add a new toolkit or a new network client. The application is
installed under `/usr/lib/copper/liquidmetal`, exposed as `/usr/bin/liquidmetal`
and registered with the desktop menu through
`/usr/share/applications/liquidmetal.desktop`.

## Trust and mutation boundary

### Read operations

The backend invokes only these Ingot read commands, using argument arrays and
without a shell:

- `ingot index`: retrieves the signed package index.
- `ingot info NAME`: retrieves and verifies package metadata.
- `ingot list`: reads the installed package database.
- `ingot inspect NAME`: reads and validates an installed manifest.

LiquidMetal validates package identifiers, metadata identity, version syntax,
package size bounds and SHA-256 shape before presenting data. It does not use
package URLs from UI data to download or execute anything. Ingot performs
repository signature verification and payload digest checking.

### Write operations

Only the following mutations are exposed:

- `install NAME`
- `remove NAME`
- `update [NAME]`

The GUI asks for confirmation before every mutation. When run as an ordinary
user, the backend invokes the fixed `/usr/bin/pkexec` path with the fixed
`/usr/bin/ingot` path, so caller-controlled PATH entries cannot select the
privileged executable. The existing Polkit agent handles authentication. When
explicitly run as root, it calls Ingot directly. The child gets a minimal
environment with a fixed system PATH; caller-provided loader, Python,
repository and test environment overrides are not inherited.

The UI does not extract package archives, write into system directories,
modify Ingot manifests or reproduce Ingot's transaction logic. It delegates
all of those responsibilities to Ingot. Package removal is not a dependency
solver: users should review package details and dependencies before removing
libraries or tools used by other software.

### Update semantics

Ingot decides whether a package requires replacement by comparing the verified
payload SHA-256 with the installed manifest. LiquidMetal uses the same
criterion, so it does not offer a misleading update for a version-label change
whose payload bytes are identical.

## Responsiveness and failure handling

- Ingot reads and mutations run on worker threads; GTK callbacks remain on the
  main loop.
- A single operation is allowed at a time. Repeated clicks cannot start
  overlapping package transactions through the same window.
- Read calls and mutations have time limits and run in their own process
  group, so timed-out Ingot commands and their helper processes are terminated.
- Read and mutation output is drained concurrently and retained in bounded
  buffers while the process is running; output volume cannot grow application
  memory without limit.
- A running transaction prevents the window from being closed accidentally.
- Errors, authentication failures and non-zero Ingot exits are shown as
  failures, not converted into success states.
- A successful mutation is followed by a fresh catalog and installed-state
  read before the UI reports the refreshed state.

The activity view is session-local, not a replacement for Copper Veil's
system audit records and not a persistent transaction journal.

## Build and test integration

The GTK runtime is already included by the GUI build stage. The rootfs stage
installs the launcher and verifies that the application modules, desktop entry
and icon are present. The GUI stage verifies the LiquidMetal payload after
staging and uses the same GTK runtime already required by Copper Veil.

Run the focused checks from the repository root:

```sh
sh tests/liquidmetal-gate.sh
python3 -B -m unittest discover -s tests -p test_liquidmetal.py
dbus-run-session -- xvfb-run -a python3 -B -m unittest discover -s tests -p test_liquidmetal_ui.py
```

The LiquidMetal gate is included in `tests/branch-gate.sh` and the ISO
workflow's test inventory. The `liquidmetal-compat.yml` workflow also runs on
pushes to every branch (including `main`), pull requests and manual dispatch.
This matters because Copper's main build workflow intentionally does not run
on pushes to `main`; the focused workflow keeps the adapter and GTK checks
running after upstream changes have landed.

## Current limitations

- The catalog displays packages published in the signed Ingot repository; it
  does not invent or download packages outside that repository.
- The current index provides names and categories. Package descriptions may
  be absent, in which case LiquidMetal says so rather than fabricating them.
- Update checks inspect each installed package's signed metadata and may take
  time on slow networks. They are manual, not silent background work.
- The activity page is scoped to the current application session.
- The GUI and backend tests do not replace a full ISO build, an actual GTK
  desktop smoke test, Polkit authentication testing, or real install/remove
  tests on a disposable Copper VM.

## Release acceptance

Before treating LiquidMetal as release-ready, validate on a built Copper ISO:

1. LiquidMetal appears in the XFCE and Niri application launchers.
2. The signed catalog loads with networking available and shows a useful error
   when offline or when signature verification fails.
3. Package details match the signed Ingot metadata.
4. Install, remove, one-package update and update-all operations ask for
   Polkit authentication and delegate to Ingot.
5. Interruptions and failed downloads are recovered by Ingot's transaction
   mechanism; LiquidMetal reports the failure accurately.
6. Closing the window during a mutation is blocked until the operation ends.
7. A VM snapshot can be restored after the install/remove/update test matrix.
