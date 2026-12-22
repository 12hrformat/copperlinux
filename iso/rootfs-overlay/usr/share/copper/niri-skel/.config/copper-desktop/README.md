# Copper Desktop

Copper Desktop is the desktop-independent control layer that ships inside the
Niri session skeleton (`.config/copper-desktop` in the repository, seeded into
`~/.config/copper-desktop` by `startniri`). It adds a theme system, a control
centre, rich Waybar modules, notification styling, safe calculators and
calendars, and a single diagnostic command without requiring root or a live
compositor for text-mode use.

Everything here uses Python 3.12's standard library and runs with `python3 -B`
so importing the suite never drops `__pycache__` into a user's home.

## Entry points

| Command | Purpose |
| --- | --- |
| `bin/copper-hub` | Main CLI and dispatcher for every feature. |
| `bin/copper-panel` | Opinionated shortcut for `copper-hub panel`. |
| `bin/copper-waybar` | Waybar JSON module producer (and `--catalog`, `--text`, `--all`). |

`copper-hub` accepts the global flags `--version`, `--json`, `--color` and
`--no-color` in any position. `--json` turns text output into a stable object
with an `ok` field or a JSON error carrying a `code`; it never mixes prose into
stdout. Commands load their backend lazily, so `--version` and `theme list` do
not need optional desktop services.

```sh
copper-hub --version
copper-hub theme list
copper-hub theme apply catppuccin-mocha
copper-hub theme next --json
copper-hub panel --snapshot --tab dashboard
copper-hub doctor --profile minimal --no-services
copper-hub calc '2^10 + sqrt(144)'
copper-hub convert '10 km to mi'
copper-hub calendar month --month 2026-12
copper-hub hotkeys --category desktop
copper-hub action theme-next
```

## Control centre

`copper-hub panel` (or `copper-panel`) opens a curses control centre with tabs
for dashboard, themes, wallpapers, audio, network, Bluetooth, power, settings
and about. Without a TTY it prints a text snapshot instead, which is what
tests and scripts use. `--start <tab>` selects the initial tab for the curses
UI; `--tab <tab>` selects the snapshot tab. Friendly aliases such as `wifi`,
`bt`, `appearance`, `display` and `system` resolve to the real tabs.

`copper-hub action <name>` runs a named action from the same allowlist the
Niri binds and Waybar buttons use. `copper-hub action panel <tab>` opens the
control centre on a validated tab in a terminal window (Kitty, or Foot as a
fallback).

## Themes and wallpapers

Ten themes ship in `themes/*.kdl`. Each file is a small metadata header plus a
restricted KDL `layout` fragment. The loader checks every token against a
strict allowlist before applying it, so a theme can style Niri borders, gaps,
focus rings and shadows but cannot inject arbitrary nodes, commands or files.

Applying a theme:

1. atomically writes `~/.config/niri/copper-theme.kdl`;
2. adds `include "copper-theme.kdl"` to `~/.config/niri/config.kdl` once if it
   is missing (unless `--no-wire` is passed, and never by replacing a symlink);
3. atomically regenerates `~/.config/waybar/colors.css` and
   `~/.config/swaync/colors.css`;
4. saves the active id in `~/.config/copper-desktop/settings.json`; and
5. optionally asks Waybar/SwayNC to reload and sends a notification.

Wallpapers are discovered from the shipped `/usr/share/copper/wallpapers`
directory and `~/Pictures/Wallpapers` or `~/Pictures`. `swaybg` is invoked with
an argv list and only an existing `swaybg` process is replaced. The scaling
mode is stored in settings (`fill`, `fit`, `stretch`, `center` or `tile`).

## Settings

`copper-hub settings list|get|set|reset` reads and writes validated preference
values in `~/.config/copper-desktop/settings.json`. Unknown keys, wrong types,
out-of-range numbers, invalid interface names and control characters are
rejected with a clear error. Writes go through a temporary file and atomic
rename, and the file is never written through a symlink.

## Waybar modules

`waybar/config.jsonc` wires every module in `copper-waybar`:

`audio`, `notifications`, `media`, `power`, `idle`, `clipboard`, `vitals`,
`brightness`, `battery`, `network` and `bluetooth`.

Each module runs
`~/.config/copper-desktop/bin/copper-waybar <name>`, has
`"return-type": "json"` and an interval, and still prints a valid JSON object
when the backing daemon is absent. Click actions map to validated `copper-hub
action` names; alternate clicks open the relevant control-centre tab.
`colors.css` is generated from the active theme and imported by `style.css`, so
the bar recolours without editing CSS.

The workspace and focused-window scripts remain long-lived Niri event-stream
followers: they print immediately, then update only on relevant events instead
of consuming a process per second.

## Notifications, launcher and terminals

- `swaync/config.json` and `swaync/style.css` place notifications on the top
  right with Do Not Disturb and a notification-centre widget. The CSS imports
  the generated `colors.css`.
- `fuzzel/fuzzel.ini` configures the `Mod+D` launcher with matching colours.
- `foot/foot.ini` provides a Wayland-native fallback terminal alongside kitty.

## Niri key bindings

The default `niri/config.kdl` keeps the upstream layout and adds Copper binds.
The themes layer is included after the base layout, so border and gap changes
from the active theme win.

| Binding | Action |
| --- | --- |
| `Mod+Shift+D` | Open the Copper control centre. |
| `Mod+Shift+T` | Cycle to the next theme. |
| `Mod+Shift+W` | Switch to the next wallpaper. |
| `Mod+Shift+N` | Toggle the notification centre. |
| `Mod+Alt+L` | Lock the session. |
| `Mod+Alt+I` | Toggle the idle inhibitor. |
| `Mod+Alt+C` | Open the calculator in a terminal. |
| `Mod+Alt+K` | Open the hotkey cheat sheet. |
| `Mod+Alt+A` | Open today's calendar agenda. |
| `Mod+Alt+V` | Open the Copper Veil privacy GUI (unchanged). |

## Safety contracts

- Commands are executed with argv lists and bounded timeouts; passwords are
  only read from `getpass` (`network connect --ask`) or stdin
  (`--password-stdin`), never from argv.
- Irreversible power actions and power-menu entries require `--yes`.
- User-owned files are replaced atomically only when they are regular files;
  symlinks are never rewritten.
- Notifications are optional and failures never convert into a green result:
  `doctor` reports `ok`, `warn`, `fail` and `skip` separately, skips are not
  passes, and only `fail` (or `warn` with `--strict`) sets a non-zero exit.
- Shell commands never interpolate untrusted network names or SSIDs into a
  command line.

## Verification

`tests/niri-desktop-gate.sh` exercises the CLI and launchers under a temporary
`HOME`/`XDG_*` tree with PATH stubs; it requires no root, display server or
system bus. `tests/test_niri_desktop.py` unit-tests theme validation, unit
conversion, calendar rendering, settings validation, Waybar payload shape and
the safety rules. CI runs both besides the full boot gates.
