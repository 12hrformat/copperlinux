# Hyprland personalization defaults

The ML4W skeleton seeds new Hyprland profiles with the Copper overrides in
`iso/rootfs-overlay/usr/share/copper/hyprland-overlay/.config`.
These include Foot and Kitty opacity, Cava's PulseAudio input and
noncurses output, Waybar spacing, and Hyprland animation speeds.
The Waybar font sizes and ML4W keybindings remain unchanged.

The wallpaper helper uses the bundled `anime-girl.png` for Hyprland.
`COPPER_WALLPAPER` can override it. When the selected image is
unavailable, the helper uses `copper-default.png`. It starts Hyprpaper
with the selected image and falls back to Swaybg if Hyprpaper exits.
XFCE and Niri use `copper-default.png` by default.

Existing home directories retain their settings. To use the wallpaper
without changing the defaults, set `COPPER_WALLPAPER` to an image path
before starting Hyprland. Merge the desired files from
`/usr/share/copper/hyprland-skel/.config` into an existing profile
after backing up local changes.

Run `sh tests/hyprland-personalization-gate.sh` to check the defaults
and wallpaper fallback without starting a graphical session.
