# Desktop sessions and recovery

Copper includes XFCE and Niri. Hyprland is an optional Ingot install.

## Starting a session

Run `startxfce`, `startniri`, or `starthyprland` from the console. Each launcher
accepts `--check` to report its components. Use `--no` to skip installing
missing optional applications.

Run `copper-desktop` to try XFCE first. You can also run
`copper-desktop niri` or `copper-desktop hyprland` to prefer another session.
The command tries the remaining launchers after a missing launcher or startup
status 20 through 23. A successful session exit returns to the console.
The fallback command skips automatic package installs.

## Configuration

Launchers copy missing files from their shipped skeletons into the user's
home. Existing files remain in place. Hyprland's ML4W based skeleton loads
`~/.config/hypr/custom.lua` when present. Copper supplies that file only if
the skeleton uses the custom hook and the user has no existing custom file.
Edit the copied file to change gaps, colors, blur and animations.

Set `COPPER_LOW_GRAPHICS=1` to turn off blur or
`COPPER_REDUCE_MOTION=1` to turn off animations before starting Hyprland.
For example, `COPPER_LOW_GRAPHICS=1 starthyprland`.

## Checking changes

Run `sh tests/desktop-resilience-gate.sh` for the isolated config copy and
fallback checks. The build workflow also runs the desktop launcher gates and
boots the ISO in QEMU. These checks cannot establish that a compositor works
with every physical display or graphics driver.

The full build and systemd checks are described in [the build guide](../iso/README.md).
