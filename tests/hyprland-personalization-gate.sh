#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
overlay="$root/iso/rootfs-overlay/usr/share/copper/hyprland-overlay/.config"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir -p "$tmp/bin" "$tmp/home" "$tmp/runtime" "$tmp/wallpapers"
touch "$tmp/wallpapers/anime-girl.png" "$tmp/wallpapers/copper-default.png" "$tmp/other.png"
sed "s|/usr/share/copper/wallpapers|$tmp/wallpapers|g" \
    "$overlay/ml4w/scripts/copper-wallpaper" > "$tmp/copper-wallpaper"

cat > "$tmp/bin/pkill" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/bin/pgrep" <<'EOF'
#!/bin/sh
[ "${FAKE_HYPRPAPER_FAIL:-0}" = 0 ]
EOF
cat > "$tmp/bin/hyprpaper" <<'EOF'
#!/bin/sh
[ "$1" = --config ] || exit 1
cat "$2" > "$CAPTURE"
exit "${FAKE_HYPRPAPER_FAIL:-0}"
EOF
cat > "$tmp/bin/swaybg" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$CAPTURE.sway"
EOF
chmod 755 "$tmp/bin/"*

export PATH="$tmp/bin:$PATH" HOME="$tmp/home" XDG_RUNTIME_DIR="$tmp/runtime"
export CAPTURE="$tmp/capture"
unset COPPER_WALLPAPER
sh -n "$tmp/copper-wallpaper"
sh "$tmp/copper-wallpaper"
grep -Fq "path = $tmp/wallpapers/anime-girl.png" "$CAPTURE"
rm "$tmp/wallpapers/anime-girl.png"
sh "$tmp/copper-wallpaper"
grep -Fq "path = $tmp/wallpapers/copper-default.png" "$CAPTURE"

export COPPER_WALLPAPER="$tmp/other.png" FAKE_HYPRPAPER_FAIL=1
sh "$tmp/copper-wallpaper"
grep -Fq "path = $COPPER_WALLPAPER" "$CAPTURE"
tries=0
while [ ! -f "$CAPTURE.sway" ] && [ "$tries" -lt 20 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
grep -Fxq "$COPPER_WALLPAPER" "$CAPTURE.sway"
grep -Fq '"spacing": 8' "$overlay/waybar/themes/ml4w-glass-center/config"
grep -Fxq 'alpha=0.85' "$overlay/foot/foot.ini"
grep -Fxq 'background_opacity 0.35' "$overlay/kitty/custom.conf"
grep -Fxq 'method = noncurses' "$overlay/cava/config"
grep -Fq 'leaf = "windowsIn", enabled = true, speed = 6' "$overlay/hypr/custom.lua"
grep -Fq 'leaf = "workspaces", enabled = true, speed = 5.5' "$overlay/hypr/custom.lua"
test -s "$root/iso/rootfs-overlay/usr/share/copper/wallpapers/anime-girl.png"
grep -Fq '/usr/share/copper/wallpapers/copper-default.png' "$root/iso/startxfce.sh"
grep -Fq '/usr/share/copper/wallpapers/copper-default.png' \
    "$root/iso/rootfs-overlay/usr/share/copper/niri-skel/.config/niri/config.kdl"
echo "Hyprland personalization checks passed"
