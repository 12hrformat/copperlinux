#!/bin/sh
# Copper Desktop gate: shipped Niri skeleton, themes, Waybar/SwayNC CSS,
# launchers and the rootless copper-hub / copper-waybar command surface.
#
# Runs inside a throwaway HOME/XDG tree with PATH stubs, so it needs no root,
# display server, session bus or installed desktop packages.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
skel="$root/iso/rootfs-overlay/usr/share/copper/niri-skel/.config"
PY=python3

passed=0
failed=0
skipped=0

ok() {
    passed=$((passed + 1))
    printf '  ok   %s\n' "$1"
}
bad() {
    failed=$((failed + 1))
    printf '  FAIL %s\n' "$1"
    if [ -n "${2:-}" ]; then
        printf '       %s\n' "$(printf '%s' "$2" | tr '\n' ' ' | cut -c1-240)"
    fi
}
skip() {
    skipped=$((skipped + 1))
    printf '  skip %s\n' "$1"
}

tmp=$(mktemp -d)
cleanup() {
    rm -rf "$tmp"
}
trap cleanup EXIT HUP INT TERM

home="$tmp/home"
mkdir -p "$home/.config" "$home/.cache" "$home/.local/share" "$home/.local/state" \
         "$tmp/runtime" "$tmp/bin" "$tmp/symhome/.config/niri" "$tmp/symhome/.cache" \
         "$tmp/symhome/.local/share" "$tmp/symhome/.local/state" "$tmp/symrun"
chmod 700 "$tmp/runtime" "$tmp/symrun"
cp -R "$skel/." "$home/.config/"

export HOME="$home"
export XDG_CONFIG_HOME="$home/.config"
export XDG_CACHE_HOME="$home/.cache"
export XDG_DATA_HOME="$home/.local/share"
export XDG_STATE_HOME="$home/.local/state"
export XDG_RUNTIME_DIR="$tmp/runtime"
export PYTHONDONTWRITEBYTECODE=1
export PYTHONIOENCODING=utf-8
unset COPPER_DESKTOP_ROOT COPPER_WALLPAPER WAYLAND_DISPLAY NIRI_SOCKET \
      DBUS_SESSION_BUS_ADDRESS COPPER_THEME 2>/dev/null || true

# ---------------------------------------------------------------------------
# PATH stubs.  They keep root-only or machine-specific commands out of the
# gate and let the doctor see every required command as installed.
# ---------------------------------------------------------------------------
for name in waybar swaybg swaync fuzzel foot pkill notify-send playerctl \
            systemd-inhibit bluetoothctl powerprofilesctl wl-copy wl-paste \
            cliphist xwayland-satellite niri; do
    printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/$name"
done

cat > "$tmp/bin/wpctl" <<'EOF'
#!/bin/sh
case "${1:-}" in
    get-volume)
        printf 'Volume: 0.50\n'
        ;;
    set-volume|set-mute)
        exit 0
        ;;
esac
exit 0
EOF

cat > "$tmp/bin/brightnessctl" <<'EOF'
#!/bin/sh
printf 'intel_backlight,backlight,50,100,50%%\n'
exit 0
EOF

cat > "$tmp/bin/powerprofilesctl" <<'EOF'
#!/bin/sh
case "${1:-}" in
    get) printf 'balanced\n' ;;
    list) printf '* balanced:\n' ;;
    *) exit 0 ;;
esac
exit 0
EOF

cat > "$tmp/bin/playerctl" <<'EOF'
#!/bin/sh
case "${1:-}" in
    status) printf 'Stopped\n' ;;
    metadata) : ;;
    *) exit 0 ;;
esac
exit 0
EOF

cat > "$tmp/bin/swaync-client" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -c|-I) printf '0\n' ;;
    -D) printf 'false\n' ;;
    -swb) printf '{}\n' ;;
    *) : ;;
esac
exit 0
EOF

cat > "$tmp/bin/bluetoothctl" <<'EOF'
#!/bin/sh
case "${1:-}" in
    show)
        printf 'Controller 00:11:22:33:44:55\n\tPowered: yes\n'
        ;;
    list)
        printf 'Controller 00:11:22:33:44:55\n'
        ;;
    devices) : ;;
    *) exit 0 ;;
esac
exit 0
EOF

cat > "$tmp/bin/nmcli" <<'EOF'
#!/bin/sh
case "$*" in
    *"device status"*)
        printf 'wlan0:wifi:connected:CopperNet\n'
        exit 0
        ;;
    *"device wifi list"*)
        printf ':CopperNet:80:WPA2:130 Mbit/s:36\n:OpenCafe:55::54 Mbit/s:6\n'
        exit 0
        ;;
    *"general status"*)
        printf 'connected\n'
        exit 0
        ;;
    *"radio wifi"*)
        printf 'enabled\n'
        exit 0
        ;;
    *connect*)
        if [ -n "${NET_CAPTURE:-}" ]; then
            printf '%s\n' "$@" > "$NET_CAPTURE.argv"
            cat > "$NET_CAPTURE.stdin"
        fi
        exit 0
        ;;
esac
exit 0
EOF

chmod +x "$tmp/bin/"*

export PATH="$tmp/bin:/usr/bin:/bin"
export NET_CAPTURE="$tmp/net"

hub="$home/.config/copper-desktop/bin/copper-hub"
panel="$home/.config/copper-desktop/bin/copper-panel"
waybar_cli="$home/.config/copper-desktop/bin/copper-waybar"
quick_cli="$home/.config/copper-desktop/bin/copper-quick-settings"

# ---------------------------------------------------------------------------
echo
echo "=== 1. shipped skeleton: files, encoding, configs and launchers ==="
"$PY" -B - "$skel" "$tmp/static.results" \
    "$root/iso/rootfs-overlay/usr/share/copper/niri-overlay/.config/niri/copper-tweaks.kdl" <<'PY'
from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

skel = Path(sys.argv[1])
results_path = Path(sys.argv[2])
niri_overlay = Path(sys.argv[3])
sys.path.insert(0, str(skel / "copper-desktop" / "lib"))

results: list[tuple[str, str, str]] = []


def require(condition: object, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def check(name: str, function) -> None:
    try:
        function()
    except Exception as exc:  # noqa: BLE001 - every failure becomes a gate line
        detail = " ".join(str(exc).split()) or type(exc).__name__
        if detail.startswith("AssertionError"):
            detail = detail[len("AssertionError:"):].strip() or type(exc).__name__
        results.append(("FAIL", name, detail[:230]))
    else:
        results.append(("ok", name, ""))


def text_of(rel: str) -> str:
    return (skel / rel).read_text(encoding="utf-8")


REQUIRED = [
    "niri/config.kdl",
    "niri/copper-theme.kdl",
    "waybar/config.jsonc",
    "waybar/style.css",
    "waybar/colors.css",
    "waybar/scripts/workspaces.sh",
    "waybar/scripts/window.sh",
    "swaync/config.json",
    "swaync/style.css",
    "swaync/colors.css",
    "fuzzel/fuzzel.ini",
    "foot/foot.ini",
    "kitty/kitty.conf",
    "copper-desktop/README.md",
    "copper-desktop/bin/copper-hub",
    "copper-desktop/bin/copper-panel",
    "copper-desktop/bin/copper-waybar",
    "copper-desktop/bin/copper-quick-settings",
    "copper-desktop/lib/copper_desktop/core.py",
    "copper-desktop/lib/copper_desktop/cli.py",
    "copper-desktop/lib/copper_desktop/panel.py",
    "copper-desktop/lib/copper_desktop/quick_settings.py",
    "copper-desktop/lib/copper_desktop/quick_settings_gtk.py",
    "copper-desktop/lib/copper_desktop/themes.py",
    "copper-desktop/lib/copper_desktop/waybar.py",
    "copper-desktop/themes/tokyo-night.kdl",
]


def files():
    missing = [rel for rel in REQUIRED
               if not (skel / rel).is_file() or (skel / rel).stat().st_size == 0]
    require(not missing, "missing or empty: " + ", ".join(missing))


def encoding():
    problems: list[str] = []
    for path in sorted(skel.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(skel).as_posix()
        if "__pycache__" in path.parts or path.suffix == ".pyc":
            problems.append(f"bytecode artifact {rel}")
            continue
        data = path.read_bytes()
        if b"\r" in data:
            problems.append(f"CR byte in {rel}")
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError as exc:
            problems.append(f"not UTF-8: {rel} ({exc})")
            continue
        if "\ufffd" in text:
            problems.append(f"replacement character in {rel}")
        if text and not text.endswith("\n"):
            problems.append(f"no trailing newline: {rel}")
    require(not problems, "; ".join(problems[:4]))


def suite_size():
    total = 0
    files_count = 0
    base = skel / "copper-desktop"
    for path in sorted(base.rglob("*")):
        if path.is_file() and "__pycache__" not in path.parts:
            total += len(path.read_text(encoding="utf-8").splitlines())
            files_count += 1
    require(total >= 10000, f"suite is only {total} lines across {files_count} files")


def niri_config():
    text = text_of("niri/config.kdl")
    lines = text.splitlines()
    includes = [i for i, line in enumerate(lines)
                if line.strip() == 'include "copper-theme.kdl"']
    require(len(includes) == 1, f"expected one copper-theme include, got {len(includes)}")
    layouts = [i for i, line in enumerate(lines) if line.strip() == "layout {"]
    require(layouts and includes[0] > layouts[0], "theme include must come after the base layout")
    veil = [line for line in lines if "Mod+Alt+V" in line]
    require(len(veil) == 1, f"Mod+Alt+V appears {len(veil)} times")
    require(re.search(r'Mod\+Alt\+V\s*\{\s*spawn "/usr/bin/copper-veil-ui";\s*\}', veil[0]) is not None,
            "Veil bind changed: " + veil[0].strip())
    expected = {
        "Mod+Shift+D": "panel",
        "Mod+Shift+T": "theme-next",
        "Mod+Shift+W": "wallpaper-next",
        "Mod+Shift+N": "notification-center",
        "Mod+Alt+L": "lock",
        "Mod+Alt+I": "idle-toggle",
        "Mod+Alt+C": "calc",
        "Mod+Alt+K": "hotkeys",
        "Mod+Alt+A": "calendar",
    }
    for chord, action in expected.items():
        matches = [line for line in lines if re.match(rf"^\s*{re.escape(chord)}\s+", line)]
        require(len(matches) == 1, f"{chord} appears {len(matches)} times")
        require(f'copper-hub\\" action {action}"' in matches[0],
                f"{chord} does not run action {action}")
    from copper_desktop.hotkeys import parse_config_binds
    binds = parse_config_binds(text)
    chords = [bind.chord for bind in binds]
    duplicates = sorted({chord for chord in chords if chords.count(chord) > 1})
    require(not duplicates, f"duplicate bind chords: {duplicates}")
    copper = [bind for bind in binds if "copper-hub" in bind.raw_action or "copper-veil" in bind.raw_action]
    require(len(copper) == 10, f"expected 10 Copper binds, found {len(copper)}")


def seeded_theme():
    from copper_desktop.themes import get_theme, parse_theme_file, render_gtk_colors
    theme = parse_theme_file(skel / "niri" / "copper-theme.kdl")
    require(theme.id == "tokyo-night", f"seeded theme id is {theme.id!r}")
    expected = render_gtk_colors(get_theme("tokyo-night"))
    for rel in ("waybar/colors.css", "swaync/colors.css"):
        require(text_of(rel) == expected, f"{rel} does not match the seeded Tokyo Night palette")


def strip_jsonc(text: str) -> str:
    return "\n".join(line for line in text.splitlines()
                     if not line.lstrip().startswith("//"))


def waybar_config():
    from copper_desktop.actions import ACTIONS
    from copper_desktop.panel import TAB_ORDER
    from copper_desktop.waybar import WAYBAR_MODULES, config_module_specs
    cfg = json.loads(strip_jsonc(text_of("waybar/config.jsonc")))
    specs = config_module_specs()
    for name in WAYBAR_MODULES:
        key = f"custom/{name}"
        require(key in cfg, f"missing {key} in config.jsonc")
        require(cfg[key] == specs[key], f"{key} differs from config_module_specs()")
        require(cfg[key].get("exec") == f"~/.config/copper-desktop/bin/copper-waybar {name}",
                f"{key} exec is wrong")
        require(cfg[key].get("return-type") == "json", f"{key} is not a JSON module")
        require(isinstance(cfg[key].get("interval"), int) and cfg[key]["interval"] > 0,
                f"{key} has no positive interval")
    wired = (list(cfg.get("modules-left", [])) + list(cfg.get("modules-center", []))
             + list(cfg.get("modules-right", [])))
    for module in WAYBAR_MODULES:
        require(f"custom/{module}" in wired, f"custom/{module} is not placed in the bar")
    for core in ("custom/workspaces", "custom/window", "clock", "tray"):
        require(core in wired, f"{core} is not placed in the bar")
        require(core in cfg, f"{core} has no configuration")
    prefix = "~/.config/copper-desktop/bin/copper-hub action "
    for key, module in cfg.items():
        if not isinstance(module, dict):
            continue
        for field, value in module.items():
            if not field.startswith("on-") or not isinstance(value, str):
                continue
            if key == "custom/workspaces" and field == "on-click":
                require(value == "niri msg action toggle-overview",
                        f"{key} {field} must toggle overview")
                continue
            require(value.startswith(prefix), f"{key} {field} does not call copper-hub action")
            args = value[len(prefix):].split()
            require(bool(args), f"{key} {field} has no action")
            require(args[0] in ACTIONS or args[0] == "panel",
                    f"{key} {field} uses unknown action {args[0]!r}")
            if args[0] == "panel":
                require(len(args) == 2 and args[1] in TAB_ORDER,
                        f"{key} {field} opens invalid panel tab")
    network = cfg["custom/network"]
    require(network.get("on-click") == prefix + "quick-settings",
            "network left-click must open quick settings")
    require(network.get("on-click-right") == prefix + "wifi-toggle",
            "network right-click must keep toggling Wi-Fi")


def quick_settings_assets():
    from copper_desktop import quick_settings, quick_settings_gtk
    from copper_desktop.settings import Settings

    require(quick_settings.APP_ID == "copper-quick-settings", "wrong quick-settings app id")
    require((quick_settings.WINDOW_WIDTH, quick_settings.WINDOW_HEIGHT) == (392, 548),
            "quick-settings window size drifted from the Niri window rule")
    require(callable(quick_settings_gtk.launch), "GTK launcher entry point is missing")
    require("gi" not in sys.modules, "quick_settings_gtk must import gi lazily")
    css = quick_settings.build_stylesheet(Settings(Path("/nonexistent/settings.json")))
    require("__" not in css, "stylesheet has an unresolved colour token")
    require("JetBrains Mono" in css, "stylesheet does not use the Copper monospace font")
    require("#7aa2f7" in css and "rgba(26, 27, 38" in css,
            "stylesheet does not derive from the Tokyo Night theme roles")
    require("window.qs-window" in css, "stylesheet does not make the RGBA window transparent")
    require("-GtkWidget-selection-background-color:" in css
            and "-GtkWidget-selection-color:" in css,
            "stylesheet uses GTK 3 selection properties without the -GtkWidget- prefix")
    for css_line in css.splitlines():
        stripped = css_line.strip()
        require(not stripped.startswith(("selection-background-color:", "selection-color:")),
                f"stylesheet has invalid GTK 3 property {stripped!r}")
    require(quick_settings.format_snapshot(quick_settings.QuickSettingsSnapshot(
        theme_id="tokyo-night",
        network=quick_settings.NetworkQuickState(True),
        bluetooth=quick_settings.BluetoothQuickState(True),
        notifications=quick_settings.NotificationsQuickState(True),
        idle=quick_settings.IdleQuickState(True),
        power=quick_settings.PowerQuickState(True),
        brightness=quick_settings.BrightnessQuickState(True),
        volume=quick_settings.VolumeQuickState(True),
        battery=quick_settings.BatteryQuickState(True),
    )).startswith("Copper quick settings — tokyo-night"), "snapshot header drifted")


def copper_tweaks():
    text = niri_overlay.read_text(encoding="utf-8")
    anchor = 'match app-id=r#"^copper-quick-settings$"#'
    index = text.find(anchor)
    require(index >= 0, "quick-settings Niri window rule is missing")
    rule = text[index:index + 420]
    for expected in (
        "open-floating true",
        "default-column-width { fixed 392; }",
        "default-window-height { fixed 548; }",
        'default-floating-position x=-12 y=8 relative-to="top-right"',
        "opacity 1.0",
    ):
        require(expected in rule, f"quick-settings window rule is missing {expected!r}")
    require(text.find("opacity 0.94") < index,
            "quick-settings opacity override must follow the inactive-window rule")


def swaync_config():
    cfg = json.loads(text_of("swaync/config.json"))
    require(cfg.get("positionX") == "right" and cfg.get("positionY") == "top",
            "notification popups are not top-right")
    for widget in ("title", "dnd", "notifications"):
        require(widget in cfg.get("widgets", []), f"swaync widget {widget!r} is missing")
    require(isinstance(cfg.get("control-center-width"), int), "control centre width is not an integer")
    require(isinstance(cfg.get("timeout"), int), "notification timeout is not an integer")


def css_files():
    colors = text_of("waybar/colors.css")
    defined = re.findall(r"@define-color\s+(copper_[a-z_]+)\s+(#[0-9a-fA-F]{6});", colors)
    require(len(defined) == 10, f"expected 10 colour roles, found {len(defined)}")
    names = {name for name, _ in defined}
    for required_role in ("copper_accent", "copper_bg", "copper_fg", "copper_surface",
                          "copper_muted", "copper_success", "copper_warning",
                          "copper_danger", "copper_urgent", "copper_border"):
        require(required_role in names, f"{required_role} is not defined")
    require("copper_accent #7aa2f7" in colors, "seeded accent is not Tokyo Night blue")
    require("copper_muted #6b76a8" in colors, "seeded muted colour is not the accessible value")
    require(text_of("swaync/colors.css") == colors, "swaync palette differs from waybar palette")
    for rel in ("waybar/style.css", "swaync/style.css"):
        text = text_of(rel)
        require(text.startswith('@import url("colors.css");'),
                f"{rel} does not import the generated colours first")
        require(text.count("{") == text.count("}"), f"unbalanced braces in {rel}")
        referenced = {token.lstrip("@") for token in re.findall(r"@copper_[a-z_]+", text)}
        missing = sorted(referenced - names)
        require(not missing, f"{rel} references undefined roles: {missing}")
        require("@copper_accent" in text and "@copper_fg" in text,
                f"{rel} does not use the generated palette")
    waybar_css = text_of("waybar/style.css")
    require("#custom-network" in waybar_css
            and "background-color: alpha(@copper_accent, 0.12);" in waybar_css
            and "border-radius: 5px;" in waybar_css,
            "network chip is not styled as an accent-tinted bordered pill")
    require("#custom-network.disconnected" in waybar_css
            and "#custom-network:hover" in waybar_css,
            "network chip state and hover rules are missing")


def app_configs():
    fuzzel = text_of("fuzzel/fuzzel.ini")
    for line in ("[main]", "font=JetBrains Mono:size=12", "[colors]",
                 "background=1a1b26f2", "border=7aa2f7ff", "placeholder=6b76a8ff"):
        require(line in fuzzel, f"fuzzel.ini is missing {line!r}")
    foot = text_of("foot/foot.ini")
    for line in ("[main]", "font=JetBrains Mono:size=11", "[colors]",
                 "foreground=c0caf5", "background=1a1b26", "alpha=0.95", "[csd]"):
        require(line in foot, f"foot.ini is missing {line!r}")
    kitty = text_of("kitty/kitty.conf")
    for line in ("background_opacity 0.9", "foreground              #c0caf5",
                 "background              #1a1b26", "active_tab_background   #7aa2f7"):
        require(line in kitty, f"kitty.conf is missing {line!r}")


def launchers():
    for rel in ("copper-desktop/bin/copper-hub", "copper-desktop/bin/copper-panel",
                "copper-desktop/bin/copper-waybar", "copper-desktop/bin/copper-quick-settings"):
        path = skel / rel
        text = path.read_text(encoding="utf-8")
        require(text.startswith("#!/usr/bin/python3 -B\n"), f"{rel} is not python3 -B")
        require("sys.dont_write_bytecode = True" in text, f"{rel} does not disable bytecode")
        require(os.access(path, os.X_OK), f"{rel} is not executable")
    for rel in ("waybar/scripts/workspaces.sh", "waybar/scripts/window.sh"):
        path = skel / rel
        require(path.read_text(encoding="utf-8").startswith("#!/bin/sh\n"), f"{rel} has no sh shebang")
        require(os.access(path, os.X_OK), f"{rel} is not executable")


check("required skeleton files exist and are non-empty", files)
check("skeleton files are UTF-8, LF-only, newline-terminated and free of bytecode", encoding)
check("suite ships at least 10,000 lines of code and configuration", suite_size)
check("niri config keeps the include, Copper binds and the unique Veil bind", niri_config)
check("seeded theme and generated palettes match Tokyo Night", seeded_theme)
check("quick-settings model, CSS and lazy GTK entry point are intact", quick_settings_assets)
check("Niri floats quick settings top-right at the CSS size and full opacity", copper_tweaks)
check("waybar config wires every JSON module and valid click action", waybar_config)
check("swaync config places the notification centre top-right with widgets", swaync_config)
check("styles import and only reference the generated palette", css_files)
check("fuzzel, foot and kitty configurations carry the seeded palette", app_configs)
check("launchers and waybar scripts have the right shebangs and modes", launchers)

with results_path.open("w", encoding="utf-8", newline="\n") as handle:
    for status, name, detail in results:
        handle.write(f"{status}|{name}|{detail}\n")
PY

while IFS='|' read -r status name detail; do
    case "$status" in
        ok) ok "$name" ;;
        FAIL) bad "$name" "$detail" ;;
        *) bad "$name" "unexpected static result: $status" ;;
    esac
done < "$tmp/static.results"

# ---------------------------------------------------------------------------
# JSON helpers.  Every CLI assertion parses stdout as JSON first.
# ---------------------------------------------------------------------------
json_expr() {
    "$PY" -B - "$tmp/out" "$1" >/dev/null 2>"$tmp/json.err" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        d = json.load(handle)
except Exception as exc:  # noqa: BLE001
    sys.stderr.write(f"invalid JSON: {exc}\n")
    raise SystemExit(1)

allowed = {
    "any": any, "all": all, "len": len, "set": set, "sorted": sorted,
    "str": str, "int": int, "float": float, "bool": bool, "min": min,
    "max": max, "abs": abs, "sum": sum, "list": list, "tuple": tuple,
    "isinstance": isinstance, "dict": dict, "range": range, "round": round,
}
env = dict(allowed)
env["__builtins__"] = allowed
env["d"] = d
try:
    value = eval(sys.argv[2], env)
except Exception as exc:  # noqa: BLE001
    sys.stderr.write(f"expression failed: {exc}\n")
    raise SystemExit(1)
if not value:
    sys.stderr.write("assertion evaluated to false\n")
    raise SystemExit(1)
PY
}

hub_json() {
    _desc=$1
    _expr=$2
    shift 2
    if "$hub" "$@" >"$tmp/out" 2>"$tmp/err"; then
        if json_expr "$_expr"; then
            ok "$_desc"
        else
            bad "$_desc" "$(cat "$tmp/json.err" 2>/dev/null)"
        fi
    else
        _rc=$?
        bad "$_desc" "exit $_rc: $(head -c 180 "$tmp/err" 2>/dev/null)"
    fi
}

hub_json_fail() {
    _desc=$1
    _expr=$2
    shift 2
    if "$hub" "$@" >"$tmp/out" 2>"$tmp/err"; then
        bad "$_desc" "expected a non-zero exit"
    else
        if json_expr "$_expr"; then
            ok "$_desc"
        else
            bad "$_desc" "$(cat "$tmp/json.err" 2>/dev/null)"
        fi
    fi
}

# ---------------------------------------------------------------------------
echo
echo "=== 2. copper-hub: version, themes and accessibility ==="
if "$hub" --version >"$tmp/out" 2>"$tmp/err" && grep -qxF 'copper-hub 1.0.0' "$tmp/out"; then
    ok "copper-hub --version"
else
    bad "copper-hub --version" "$(head -c 160 "$tmp/out" 2>/dev/null)"
fi

hub_json "theme verify validates every shipped theme" \
    "d['count'] == 10 and len(d['themes']) == 10 and 'tokyo-night' in d['themes']" \
    --json theme verify
hub_json "theme list starts on Tokyo Night with no warnings" \
    "d['current'] == 'tokyo-night' and len(d['themes']) == 10 and d['warnings'] == []" \
    --json theme list

"$hub" --json theme verify >"$tmp/verify.json"
"$PY" -B -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1], encoding="utf-8"))["themes"]))' \
    "$tmp/verify.json" > "$tmp/themes.txt"
while IFS= read -r theme_id; do
    if "$hub" --json theme a11y "$theme_id" >"$tmp/out" 2>"$tmp/err" \
        && json_expr "d['problems'] == [] and d['passes_aa_body'] is True"; then
        ok "theme $theme_id passes contrast checks"
    else
        bad "theme $theme_id passes contrast checks" "$(cat "$tmp/json.err" 2>/dev/null)"
    fi
done < "$tmp/themes.txt"

hub_json "theme apply writes the active fragment and both colour files" \
    "d['theme']['id'] == 'catppuccin-mocha' and d['include_present'] is True and d['wired_now'] is False and d['waybar_colors'] is True and d['swaync_colors'] is True and d['warnings'] == []" \
    --json theme apply catppuccin-mocha --no-reload --no-notify
if grep -qF 'copper_accent #89b4fa;' "$home/.config/waybar/colors.css" \
   && grep -qF 'copper_accent #89b4fa;' "$home/.config/swaync/colors.css" \
   && grep -qF 'active-color "#89b4fa"' "$home/.config/niri/copper-theme.kdl"; then
    ok "theme apply regenerates the palette files"
else
    bad "theme apply regenerates the palette files" "accent #89b4fa not found in generated files"
fi
include_count=$(grep -cF 'include "copper-theme.kdl"' "$home/.config/niri/config.kdl" || true)
if [ "$include_count" -eq 1 ]; then
    ok "theme apply does not duplicate the include"
else
    bad "theme apply does not duplicate the include" "found $include_count include lines"
fi
hub_json "theme current reports the applied id" \
    "d['id'] == 'catppuccin-mocha' and d['theme']['id'] == 'catppuccin-mocha'" \
    --json theme current
hub_json_fail "theme apply rejects an unknown id" \
    "d.get('ok') is False and d.get('code') == 'unknown-theme'" \
    --json theme apply does-not-exist --no-reload --no-notify
hub_json "theme apply --no-wire leaves the existing include in place" \
    "d['theme']['id'] == 'gruvbox-dark' and d['include_present'] is True and d['wired_now'] is False" \
    --json theme apply gruvbox-dark --no-wire --no-reload --no-notify
hub_json "theme apply restores Tokyo Night" \
    "d['theme']['id'] == 'tokyo-night' and d['warnings'] == []" \
    --json theme apply tokyo-night --no-reload --no-notify
hub_json "theme wire is idempotent once the include exists" \
    "d['wired_now'] is False and d['include_present'] is True" \
    --json theme wire

printf 'layout {\n    gaps 8\n}\n' > "$tmp/sym-target.kdl"
ln -s "$tmp/sym-target.kdl" "$tmp/symhome/.config/niri/config.kdl"
if env HOME="$tmp/symhome" XDG_CONFIG_HOME="$tmp/symhome/.config" \
       XDG_CACHE_HOME="$tmp/symhome/.cache" XDG_DATA_HOME="$tmp/symhome/.local/share" \
       XDG_STATE_HOME="$tmp/symhome/.local/state" XDG_RUNTIME_DIR="$tmp/symrun" \
       "$hub" --json theme wire >"$tmp/out" 2>"$tmp/err"; then
    bad "theme wire refuses a symlinked niri config" "exited zero"
elif json_expr "d['wired_now'] is False and d['include_present'] is False" \
        && [ -L "$tmp/symhome/.config/niri/config.kdl" ] \
        && ! grep -qF 'include "copper-theme.kdl"' "$tmp/sym-target.kdl"; then
    ok "theme wire refuses a symlinked niri config"
else
    bad "theme wire refuses a symlinked niri config" "$(cat "$tmp/json.err" 2>/dev/null)"
fi

# ---------------------------------------------------------------------------
echo
echo "=== 3. settings: validation, persistence and resets ==="
hub_json "settings list reports defaults" \
    "d['values']['theme.id'] == 'tokyo-night' and d['values']['waybar.audio_step'] == 5" \
    --json settings list
hub_json "settings set updates a bounded integer" \
    "d['old'] == 5 and d['new'] == 10" \
    --json settings set waybar.audio_step 10
hub_json "settings get reports the override" \
    "d['value'] == 10 and d['overridden'] is True" \
    --json settings get waybar.audio_step
hub_json_fail "settings set rejects an out-of-range integer" \
    "d.get('ok') is False and d.get('code') == 'out-of-range'" \
    --json settings set waybar.audio_step 999
hub_json_fail "settings set rejects an unknown key" \
    "d.get('ok') is False and d.get('code') == 'unknown-setting'" \
    --json settings set bogus.key 1
hub_json_fail "settings set rejects a non-boolean" \
    "d.get('ok') is False and d.get('code') == 'invalid-value'" \
    --json settings set panel.compact maybe
hub_json_fail "settings set rejects an invalid choice" \
    "d.get('ok') is False and d.get('code') == 'invalid-choice'" \
    --json settings set wallpaper.mode diagonal
hub_json_fail "settings set rejects an unsafe interface name" \
    "d.get('ok') is False and d.get('code') == 'invalid-interface'" \
    --json settings set waybar.network_interface 'wlan0;rm'
hub_json "settings reset restores one default" \
    "d['values']['waybar.audio_step'] == 5" \
    --json settings reset waybar.audio_step

# ---------------------------------------------------------------------------
echo
echo "=== 4. calculator, unit conversion and unit catalogue ==="
hub_json "calc evaluates powers, addition and sqrt" \
    "d['formatted'] == '1036' and d['value'] == 1036" \
    --json calc '2^10 + sqrt(144)'
hub_json "calc --deg evaluates trigonometry in degrees" \
    "d['angle_mode'] == 'deg' and d['formatted'] == '0.5'" \
    --json calc --deg 'sin(30)'
hub_json_fail "calc rejects division by zero" \
    "d.get('ok') is False and d.get('code') == 'division-by-zero'" \
    --json calc '1/0'
hub_json "convert distance with exact dimension" \
    "d['from'] == 'km' and d['to'] == 'mi' and d['dimension'] == 'length' and abs(d['result'] - 6.2137119223733395) < 1e-9" \
    --json convert '10 km to mi'
hub_json "convert temperature with offset" \
    "d['dimension'] == 'temperature' and d['formatted'] == '37.7777777778'" \
    --json convert '100 f to c'
hub_json_fail "convert rejects an unknown unit" \
    "d.get('ok') is False and d.get('code') == 'unknown-unit'" \
    --json convert '10 km to nope'
hub_json "units lists metric and imperial length symbols" \
    "d['dimension'] == 'length' and 'km' in [u['symbol'] for u in d['units']] and 'mi' in [u['symbol'] for u in d['units']]" \
    --json units length

# ---------------------------------------------------------------------------
echo
echo "=== 5. calendar: events, repeats, grid, agenda, export and import ==="
hub_json "calendar add stores an event with a time" \
    "d['event']['id'] == 1 and d['event']['title'] == 'Dentist' and d['event']['time'] == '09:30' and d['total'] == 1" \
    --json calendar add Dentist 2026-12-28 --time 09:30
hub_json "calendar add stores a weekly repeat with an end date" \
    "d['event']['title'] == 'Standup' and d['event']['repeat'] == 'weekly' and d['event']['until'] == '2027-01-11' and d['total'] == 2" \
    --json calendar add Standup 2026-12-21 --time 09:00 --repeat weekly --until 2027-01-11
hub_json "calendar month renders the grid and an event marker row" \
    "d['year'] == 2026 and d['month'] == 12 and 'December 2026' in d['text'] and '*' in d['text'].splitlines()[-1]" \
    --json calendar month --month 2026-12
hub_json "calendar month --summary lists events per day" \
    "'21: Standup' in d['text'] and '28: Standup, Dentist' in d['text']" \
    --json calendar month --month 2026-12 --summary
hub_json "calendar agenda expands weekly repeats" \
    "d['date'] == '2027-01-04' and [e['title'] for e in d['events']] == ['Standup']" \
    --json calendar agenda 2027-01-04
hub_json "calendar agenda lists both events on the day" \
    "d['date'] == '2026-12-28' and sorted(e['title'] for e in d['events']) == ['Dentist', 'Standup']" \
    --json calendar agenda 2026-12-28
hub_json "calendar export writes an ICS file and returns it" \
    "d['events'] == 2 and d['output'] is not None and 'BEGIN:VCALENDAR' in d['ics'] and 'RRULE:FREQ=WEEKLY' in d['ics']" \
    --json calendar export --output "$tmp/cal.ics"
if [ -s "$tmp/cal.ics" ] && grep -qF 'BEGIN:VEVENT' "$tmp/cal.ics"; then
    ok "calendar export leaves a non-empty ICS file"
else
    bad "calendar export leaves a non-empty ICS file" "missing $tmp/cal.ics"
fi
cat > "$tmp/import.ics" <<'ICS'
BEGIN:VCALENDAR
VERSION:2.0
BEGIN:VEVENT
UID:gate-import-1@example.test
DTSTAMP:20261221T000000Z
DTSTART;VALUE=DATE:20261229
SUMMARY:Imported event
END:VEVENT
END:VCALENDAR
ICS
hub_json "calendar import adds a new ICS event" \
    "d['added'] == 1 and d['skipped'] == 0 and d['total'] == 3 and any(e['title'] == 'Imported event' for e in d['events'])" \
    --json calendar import "$tmp/import.ics"
cat > "$tmp/invalid.ics" <<'ICS'
BEGIN:VCALENDAR
VERSION:2.0
BEGIN:VEVENT
UID:gate-import-bad@example.test
SUMMARY:Missing start date
END:VEVENT
END:VCALENDAR
ICS
hub_json "calendar import skips malformed VEVENTs without changing events" \
    "d['added'] == 0 and d['skipped'] == 1 and d['total'] == 3" \
    --json calendar import "$tmp/invalid.ics"
hub_json_fail "calendar remove rejects an unknown event id" \
    "d.get('ok') is False and d.get('code') == 'event-not-found'" \
    --json calendar remove 999

# ---------------------------------------------------------------------------
echo
echo "=== 6. hotkeys, panel snapshots and actions ==="
hub_json "hotkeys reads all ten Copper Desktop binds" \
    "d['warnings'] == [] and len(d['binds']) == 10 and len({b['chord'] for b in d['binds']}) == 10 and {'Mod+Shift+D', 'Mod+Shift+T', 'Mod+Shift+W', 'Mod+Shift+N', 'Mod+Alt+L', 'Mod+Alt+I', 'Mod+Alt+C', 'Mod+Alt+K', 'Mod+Alt+A', 'Mod+Alt+V'} == {b['chord'] for b in d['binds']}" \
    --json hotkeys --category 'Copper Desktop'
hub_json "hotkeys keeps the exact Veil bind and describes every action" \
    "any(b['chord'] == 'Mod+Alt+V' and b['actions'] == ['spawn /usr/bin/copper-veil-ui'] for b in d['binds']) and any(b['chord'] == 'Mod+Alt+L' and b['description'] == 'Lock the session' for b in d['binds']) and all('Copper' not in b['description'] or b['chord'] != 'Mod+Shift+D' or b['description'] == 'Open the Copper control centre' for b in d['binds'])" \
    --json hotkeys --category 'Copper Desktop'
if "$hub" hotkeys >"$tmp/out" 2>"$tmp/err" \
   && grep -qF 'Copper Desktop' "$tmp/out" && grep -qF 'Mod+Shift+D' "$tmp/out"; then
    ok "hotkeys text cheat sheet includes the Copper Desktop section"
else
    bad "hotkeys text cheat sheet includes the Copper Desktop section" "missing section or bind"
fi

hub_json "panel snapshot renders the dashboard" \
    "d['tab'] == 'dashboard' and 'Dashboard' in d['snapshot']" \
    --json panel --snapshot --tab dashboard
hub_json "panel snapshot resolves the wifi alias to network" \
    "d['tab'] == 'network' and 'Network' in d['snapshot']" \
    --json panel --snapshot --tab wifi
hub_json "panel snapshot --all renders every tab" \
    "d['all_tabs'] is True and all(name in d['snapshot'] for name in ('Dashboard', 'Themes', 'Wallpapers', 'Audio', 'Network', 'Bluetooth', 'Power', 'Settings', 'About'))" \
    --json panel --snapshot --all
hub_json_fail "panel rejects an unknown tab" \
    "d.get('ok') is False and d.get('code') == 'unknown-tab'" \
    --json panel --snapshot --tab bogus
if "$panel" --snapshot --tab power >"$tmp/out" 2>"$tmp/err" \
   && grep -qF 'Power' "$tmp/out"; then
    ok "copper-panel launcher renders a power snapshot"
else
    bad "copper-panel launcher renders a power snapshot" "$(head -c 160 "$tmp/err" 2>/dev/null)"
fi

hub_json "action theme-next runs the validated dispatcher" \
    "d['ok'] is True and d['action'] == 'theme-next' and d['result']['theme']['id'] == 'catppuccin-mocha'" \
    --json action theme-next
hub_json_fail "action rejects an unknown action name" \
    "d.get('ok') is False and d.get('code') == 'unknown-action'" \
    --json action not-a-real-action
hub_json "theme apply restores Tokyo Night after cycling" \
    "d['theme']['id'] == 'tokyo-night' and d['warnings'] == []" \
    --json theme apply tokyo-night --no-reload --no-notify
hub_json "session actions lists validated compositor actions" \
    "len(d['actions']) > 20 and any(a['name'] == 'toggle-overview' for a in d['actions'])" \
    --json session actions
hub_json_fail "session action rejects an unknown compositor action" \
    "d.get('ok') is False and d.get('code') == 'unknown-action'" \
    --json session action not-real
hub_json "session actions exposes close-window --id arity" \
    "any(a['name'] == 'close-window' and a['max_args'] == 2 for a in d['actions'])" \
    --json session actions
hub_json "session action forwards a validated close-window --id" \
    "d['action'] == 'close-window' and d['arguments'] == ['--id', '42']" \
    --json session action close-window --id 42
hub_json_fail "session action rejects close-window --id 0" \
    "d.get('ok') is False and d.get('code') == 'invalid-action-args'" \
    --json session action close-window --id 0
hub_json_fail "session action rejects a non-numeric close-window id" \
    "d.get('ok') is False and d.get('code') == 'invalid-action-args'" \
    --json session action close-window --id abc
hub_json_fail "session action rejects close-window with extra arguments" \
    "d.get('ok') is False and d.get('code') == 'invalid-action-args'" \
    --json session action close-window --id 42 extra
hub_json_fail "session action rejects unknown close-window flags" \
    "d.get('ok') is False and d.get('code') == 'invalid-action-args'" \
    --json session action close-window --window 42

# ---------------------------------------------------------------------------
echo
echo "=== 7. quick-settings: snapshot, scan and launcher ==="
hub_json "quick-settings snapshot reports tiles from the stub backends" \
    "d['app_id'] == 'copper-quick-settings' and d['theme'] == 'tokyo-night' and set(d) == {'app_id','theme','network','bluetooth','notifications','idle','power','brightness','volume','battery','networks','scan_error'} and d['network']['available'] is True and d['network']['connected'] is True and d['network']['kind'] == 'wifi' and d['network']['connection'] == 'CopperNet' and d['network']['interface'] == 'wlan0' and d['network']['wifi_present'] is True and d['network']['wifi_enabled'] is True and d['network']['status'] == 'CopperNet' and d['network']['active'] is True and d['bluetooth']['available'] is True and d['bluetooth']['powered'] is True and d['bluetooth']['status'] == 'On' and d['notifications']['available'] is True and d['notifications']['dnd'] is False and d['idle']['available'] is True and d['idle']['active'] is False and d['power']['current'] == 'balanced' and d['power']['status'] == 'Balanced' and d['brightness']['percent'] == 50 and d['volume']['percent'] == 50 and d['volume']['status'] == '50%' and isinstance(d['battery'], dict) and d['networks'] == [] and d['scan_error'] == ''" \
    --json quick-settings
hub_json "quick-settings --scan returns parsed Wi-Fi rows" \
    "d['scan_error'] == '' and sorted(n['ssid'] for n in d['networks']) == ['CopperNet', 'OpenCafe'] and any(n['ssid'] == 'CopperNet' and n['secured'] is True and n['signal'] == 80 for n in d['networks']) and any(n['ssid'] == 'OpenCafe' and n['secured'] is False for n in d['networks'])" \
    --json quick-settings --scan
if "$quick_cli" --snapshot >"$tmp/out" 2>"$tmp/err" \
   && grep -qF 'Copper quick settings' "$tmp/out" \
   && grep -qF 'Wi-Fi: CopperNet' "$tmp/out" \
   && grep -qF 'Bluetooth: On' "$tmp/out"; then
    ok "copper-quick-settings launcher renders a text snapshot"
else
    bad "copper-quick-settings launcher renders a text snapshot" "$(head -c 180 "$tmp/err" 2>/dev/null)"
fi
if "$quick_cli" --scan >"$tmp/out" 2>"$tmp/err" \
   && grep -qF 'Copper quick settings' "$tmp/out" \
   && grep -qF 'CopperNet' "$tmp/out"; then
    ok "copper-quick-settings --scan prints a text snapshot with scanned networks"
else
    bad "copper-quick-settings --scan prints a text snapshot with scanned networks" "$(head -c 180 "$tmp/err" 2>/dev/null)"
fi

# ---------------------------------------------------------------------------
echo
echo "=== 8. network safety: passwords stay out of argv ==="
hub_json "network status reports the stub connection" \
    "d['connected'] is True and d['connection'] == 'CopperNet' and d['wifi_enabled'] is True" \
    --json network status
hub_json "network connect without a password does not pass --ask" \
    "d['connected'] is True and d['ssid'] == 'CopperNet'" \
    --json network connect CopperNet
if [ -f "$tmp/net.argv" ] && ! grep -qxF -- '--ask' "$tmp/net.argv"; then
    ok "open network connect omits --ask"
else
    bad "open network connect omits --ask" "argv: $(tr '\n' ' ' < "$tmp/net.argv" 2>/dev/null)"
fi

secret='s3cret-WiFi-pass'
printf '%s\n' "$secret" | "$hub" --json network connect CopperNet --password-stdin \
    >"$tmp/out" 2>"$tmp/err" || true
if json_expr "d['connected'] is True and d['ssid'] == 'CopperNet'"; then
    if [ -f "$tmp/net.argv" ] && ! grep -qF "$secret" "$tmp/net.argv" \
       && grep -qxF -- '--ask' "$tmp/net.argv"; then
        ok "protected connect keeps the password out of argv"
    else
        bad "protected connect keeps the password out of argv" "secret appeared in argv or --ask missing"
    fi
    if [ -f "$tmp/net.stdin" ] && grep -qxF "$secret" "$tmp/net.stdin"; then
        ok "protected connect delivers the password on stdin"
    else
        bad "protected connect delivers the password on stdin" "stdin capture did not contain the secret"
    fi
else
    bad "protected connect keeps the password out of argv" "$(cat "$tmp/json.err" 2>/dev/null)"
    bad "protected connect delivers the password on stdin" "connect command failed"
fi

if "$hub" --json network connect CopperNet --password-stdin </dev/null \
        >"$tmp/out" 2>"$tmp/err"; then
    bad "empty --password-stdin is rejected" "exited zero"
elif json_expr "d.get('ok') is False and d.get('code') == 'missing-password'"; then
    ok "empty --password-stdin is rejected"
else
    bad "empty --password-stdin is rejected" "$(cat "$tmp/json.err" 2>/dev/null)"
fi
hub_json_fail "network connect rejects using --ask and --password-stdin together" \
    "d.get('ok') is False and d.get('code') == 'invalid-usage'" \
    --json network connect CopperNet --ask --password-stdin

# ---------------------------------------------------------------------------
echo
echo "=== 9. copper-waybar: catalogue, all modules and JSON shape ==="
# The catalogue is checked by a single python process that reads the suite's
# own module list from the seeded copy.
"$waybar_cli" --catalog >"$tmp/catalog.json" 2>"$tmp/err"
if "$PY" -B - "$tmp/catalog.json" "$home/.config/copper-desktop/lib" <<'PY'
import json
import sys

sys.path.insert(0, sys.argv[2])
from copper_desktop.actions import ACTIONS
from copper_desktop.panel import TAB_ORDER
from copper_desktop.waybar import WAYBAR_MODULES

catalog = json.load(open(sys.argv[1], encoding="utf-8"))
assert isinstance(catalog, list) and len(catalog) == len(WAYBAR_MODULES)
assert [item["name"] for item in catalog] == list(WAYBAR_MODULES)
for item in catalog:
    for field in ("title", "description"):
        assert isinstance(item[field], str) and item[field]
    for field in ("click", "alternate_click", "scroll_up", "scroll_down"):
        value = item[field]
        if not value:
            continue
        parts = value.split()
        assert parts[0] in ACTIONS or parts[0] == "panel", (item["name"], field, value)
        if parts[0] == "panel":
            assert len(parts) == 2 and parts[1] in TAB_ORDER, (item["name"], value)
PY
then
    ok "copper-waybar --catalog lists every module with valid actions"
else
    bad "copper-waybar --catalog lists every module with valid actions" "$(head -c 180 "$tmp/err" 2>/dev/null)"
fi

if "$waybar_cli" --all >"$tmp/out" 2>"$tmp/err" && json_expr \
    "set(d) == {'audio','notifications','media','power','idle','clipboard','vitals','brightness','battery','network','bluetooth'} and all(isinstance(v, dict) and all(isinstance(v.get(k), str) for k in ('text','tooltip','class','alt')) and v['class'] != '' for v in d.values())"; then
    ok "copper-waybar --all emits one shaped JSON object per module"
else
    bad "copper-waybar --all emits one shaped JSON object per module" "$(cat "$tmp/json.err" 2>/dev/null)$(head -c 120 "$tmp/err" 2>/dev/null)"
fi

for module in audio notifications media power idle clipboard vitals brightness battery network bluetooth; do
    if "$waybar_cli" "$module" >"$tmp/out" 2>"$tmp/err" && json_expr \
        "isinstance(d, dict) and all(isinstance(d.get(k), str) for k in ('text','tooltip','class','alt')) and d['class'] != '' and isinstance(d.get('name'), str)"; then
        ok "copper-waybar $module returns a valid JSON module"
    else
        bad "copper-waybar $module returns a valid JSON module" "$(cat "$tmp/json.err" 2>/dev/null)"
    fi
done

if "$waybar_cli" list >"$tmp/out" 2>"$tmp/err" \
   && [ "$(grep -cE '^(audio|notifications|media|power|idle|clipboard|vitals|brightness|battery|network|bluetooth)[[:space:]]' "$tmp/out" || true)" -eq 11 ]; then
    ok "copper-waybar list documents all eleven modules"
else
    bad "copper-waybar list documents all eleven modules" "expected eleven module rows"
fi
waybar_text_lines=$("$waybar_cli" --all --text 2>/dev/null | grep -c '^[a-z]*:' || true)
if [ "$waybar_text_lines" -eq 11 ]; then
    ok "copper-waybar --all --text prints eleven lines"
else
    bad "copper-waybar --all --text prints eleven lines" "found $waybar_text_lines"
fi

# ---------------------------------------------------------------------------
echo
echo "=== 10. doctor (minimal, no live services) and bytecode hygiene ==="
hub_json "doctor minimal without services has no failures or warnings" \
    "d['profile'] == 'minimal' and d['ok'] is True and d['strict_ok'] is True and d['counts']['fail'] == 0 and d['counts']['warn'] == 0 and d['counts']['ok'] >= 20" \
    --json doctor --profile minimal --no-services
hub_json "doctor reports skips separately from passes" \
    "d['counts']['skip'] > 0 and d['counts']['skip'] + d['counts']['ok'] + d['counts']['warn'] + d['counts']['fail'] == len(d['checks'])" \
    --json doctor --profile minimal --no-services
if "$hub" --json doctor --profile minimal --no-services >"$tmp/out" 2>"$tmp/err" \
   && json_expr "d['strict_ok'] is True and all(c['status'] in ('ok', 'skip') for c in d['checks']) and any(c['status'] == 'skip' for c in d['checks'])"; then
    ok "doctor skip entries are not reported as ok"
else
    bad "doctor skip entries are not reported as ok" "$(cat "$tmp/json.err" 2>/dev/null)"
fi

leaked=$(find "$home" "$skel" -type d -name '__pycache__' -print -quit 2>/dev/null || true)
leaked_pyc=$(find "$home" "$skel" -type f -name '*.pyc' -print -quit 2>/dev/null || true)
if [ -z "$leaked" ] && [ -z "$leaked_pyc" ]; then
    ok "running the suite created no __pycache__ or .pyc files"
else
    bad "running the suite created no __pycache__ or .pyc files" "found ${leaked:-$leaked_pyc}"
fi

# ---------------------------------------------------------------------------
echo
printf 'niri-desktop-gate: %s passed, %s failed, %s skipped\n' "$passed" "$failed" "$skipped"
if [ "$failed" -ne 0 ]; then
    exit 1
fi
if [ "$passed" -eq 0 ]; then
    echo "niri-desktop-gate: no checks ran" >&2
    exit 1
fi
exit 0
