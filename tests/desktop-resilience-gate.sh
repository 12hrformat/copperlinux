#!/bin/sh
set -eu
repo=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$tmp/tmp" "$tmp/work/.config/hypr" "$tmp/skel/.config/hypr"
export TMPDIR="$tmp/tmp"
printf 'keep\n' > "$tmp/work/.config/hypr/sentinel"
printf 'default\n' > "$tmp/skel/.config/hypr/config"
for launcher in starthyprland startniri; do
    sed -n '/^seed_config() {/,/^}/p' "$repo/iso/$launcher.sh" > "$tmp/function"
    [ -s "$tmp/function" ] || { echo "Missing seed function: $launcher" >&2; exit 1; }
    mkdir "$tmp/home-$launcher"
    (
        cd "$tmp/work"
        HOME="$tmp/home-$launcher"; SKEL="$tmp/skel"; NULLDEV=/dev/null
        export HOME
        say() { :; }
        . "$tmp/function"
        seed_config
        [ -f .config/hypr/sentinel ]
        [ "$(cat "$HOME/.config/hypr/config")" = default ]
        printf 'user edit\n' > "$HOME/.config/hypr/config"
        seed_config
        [ "$(cat "$HOME/.config/hypr/config")" = 'user edit' ]
    )
    printf '  ok %s preserves user files and working directory\n' "$launcher"
done
[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ] || {
    echo "Seed temporary directory was not removed" >&2; exit 1; }
mkdir "$tmp/bin"
cat > "$tmp/bin/startxfce" <<'EOF'
#!/bin/sh
echo xfce >> "$DESKTOP_LOG"
exit 20
EOF
cat > "$tmp/bin/startniri" <<'EOF'
#!/bin/sh
echo niri >> "$DESKTOP_LOG"
exit 0
EOF
chmod +x "$tmp/bin/startxfce" "$tmp/bin/startniri"
export DESKTOP_LOG="$tmp/desktop.log"
PATH="$tmp/bin:$PATH" sh "$repo/iso/rootfs-overlay/usr/bin/copper-desktop" xfce
[ "$(cat "$DESKTOP_LOG")" = "$(printf 'xfce\nniri')" ]
printf '  ok desktop startup fallback\n'
sed -n '/^cmd_search() {/,/^}/p' "$repo/iso/rootfs-overlay/usr/bin/ingot" > "$tmp/search"
[ -s "$tmp/search" ] || { echo "Missing Ingot search" >&2; exit 1; }
cat > "$tmp/index" <<'EOF'
{
  "copperinstaller": "tools",
  "example": "desktop"
}
EOF
(
    . "$tmp/search"
    fixture="$tmp/index"
    repo_base() { echo local; }
    make_tmp() { mktemp "$TMPDIR/ingot.XXXXXX"; }
    fetch_verified_meta() { cp "$fixture" "$1"; }
    [ "$(cmd_search COPPER)" = "copperinstaller tools" ]
    [ -z "$(cmd_search '[' 2> "$tmp/search-error")" ]
    grep -q 'no packages matched' "$tmp/search-error"
)
printf '  ok Ingot search handles literal queries and empty results\n'
for unit in copper-firstboot.service copper-console.service copper-seatd.service; do
    [ -f "$repo/iso/systemd/$unit" ] || { echo "Missing $unit" >&2; exit 1; }
    grep -qF "$unit" "$repo/iso/build.sh" || { echo "Unstaged $unit" >&2; exit 1; }
done
printf '  ok Copper boot units are present in the build\n'
