#!/usr/bin/env bash
# Gate for the Copper Veil desktop GUI and native desktop integration:
#   - unprivileged /usr/bin/copper-veil-ui launcher and desktop entry
#   - pure-stdlib backend (strict validators, bounded process runner, fixed
#     pkexec -> /usr/bin/copper-veil argv, sanitized environment, strict
#     output parsers, snapshot/domain/lease/handoff/ledger operations)
#   - application discovery/inspection (read-only, no candidate execution);
#   - GTK 3 view (unprivileged display of validated state only, typed
#     confirmations, read-only lease run hint for issued leases only)
#   - Niri Mod+Alt+V bind and Hyprland SUPER + ALT + V wrapper
#
# Sections:
#   1. rootless static checks and headless main.py diagnostics;
#   2. Python unit tests for backend.py/main.py plus application discovery;
#   3. root integration through a non-setuid fake elevate wrapper to the real
#      root CLI and compiled helpers in temporary state (16 steps);
#   4. GTK 3 view smoke tests, run headlessly through broadwayd when the
#      Gtk-3.0 typelib and a display are available; otherwise every smoke
#      check is reported as an explicit skip and never as passing.
#
# Run: sudo bash tests/veil-ui-gate.sh

set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
UI_DIR="$REPO/iso/veil/ui"
UI_LAUNCH="$REPO/iso/veil/copper-veil-ui"
UI_BACKEND="$UI_DIR/backend.py"
UI_MAIN="$UI_DIR/main.py"
UI_VIEW="$UI_DIR/view.py"
UI_APPLICATIONS="$UI_DIR/applications.py"
DESKTOP="$REPO/iso/rootfs-overlay/usr/share/applications/copper-veil.desktop"
NIRI_SKEL="$REPO/iso/rootfs-overlay/usr/share/copper/niri-skel/.config/niri/config.kdl"
STARTHYP="$REPO/iso/starthyprland.sh"
BUILD="$REPO/iso/build.sh"
WORKFLOW="$REPO/.github/workflows/build-iso.yml"
BRANCH_GATE="$REPO/tests/branch-gate.sh"
WORKFLOW_GATE="$REPO/tests/workflow-gate.sh"
STARTNIRI_GATE="$REPO/tests/startniri-gate.sh"
STARTHYP_GATE="$REPO/tests/starthyprland-gate.sh"
CLI="$REPO/iso/veil/copper-veil"

pass=0; fail=0; skip=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf '  FAIL  %s -- %s\n' "$1" "${2:-}"; fail=$((fail + 1)); }
skipn(){ printf '  skip  %s: %s\n' "$1" "$2"; skip=$((skip + 1)); }

for f in "$UI_LAUNCH" "$UI_BACKEND" "$UI_MAIN" "$UI_VIEW" "$UI_APPLICATIONS" "$DESKTOP" \
         "$NIRI_SKEL" "$STARTHYP" "$BUILD" "$WORKFLOW" "$BRANCH_GATE" \
         "$WORKFLOW_GATE" "$STARTNIRI_GATE" "$STARTHYP_GATE" "$CLI"; do
    [ -s "$f" ] || { echo "FAIL missing or empty $f" >&2; exit 1; }
done

CAP=$(mktemp -d "${TMPDIR:-/tmp}/veil-ui-gate.XXXXXX") || { echo "FAIL mktemp" >&2; exit 1; }
OUT="$CAP/out"; ERR="$CAP/err"
INT_BASE=
BD_PID=
cleanup() {
    if [ -n "${BD_PID:-}" ]; then
        kill "$BD_PID" 2>/dev/null || true
        wait "$BD_PID" 2>/dev/null || true
    fi
    if [ -n "${INT_BASE:-}" ] && [ -d "$INT_BASE" ]; then
        if command -v awk >/dev/null 2>&1 && [ -r /proc/self/mountinfo ]; then
            for _mp in $(awk -v b="$INT_BASE/" 'index($5,b)==1{print $5}' /proc/self/mountinfo | sort -r); do
                umount "$_mp" 2>/dev/null || true
            done
        fi
        rm -rf -- "$INT_BASE" 2>/dev/null || true
    fi
    rm -rf -- "$CAP" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

req() { # label file pattern...
    _l=$1; _f=$2; shift 2
    _m=""
    for _p in "$@"; do
        grep -qF -- "$_p" "$_f" || _m="$_m [$_p]"
    done
    if [ -z "$_m" ]; then ok "$_l"; else bad "$_l" "missing in ${_f##*/}:$_m"; fi
}
no_pat() { # label file regex...
    _l=$1; _f=$2; shift 2
    _m=""
    for _p in "$@"; do
        grep -qE -- "$_p" "$_f" && _m="$_m /$_p/"
    done
    if [ -z "$_m" ]; then ok "$_l"; else bad "$_l" "forbidden in ${_f##*/}:$_m"; fi
}
extract_fn() { # file funcname -> stdout
    awk -v n="$2" '$0 == n "() {" {on=1} on {print} on && /^}/ {exit}' "$1"
}
run_cap() { "$@" >"$OUT" 2>"$ERR"; RC=$?; }

PY=$(command -v python3 2>/dev/null || true)

# ---------------------------------------------------------------- static files
echo "=== static: files, launcher, desktop entry, Niri/Hyprland, build wiring"

_ok=1
for f in "$UI_LAUNCH" "$UI_BACKEND" "$UI_MAIN" "$UI_VIEW" "$UI_APPLICATIONS" "$DESKTOP" "$NIRI_SKEL" "$STARTHYP"; do
    [ -s "$f" ] || _ok=0
done
if [ "$_ok" = 1 ]; then
    ok "GUI launcher, Python modules, desktop entry, Niri config and Hyprland launcher are present"
else
    bad "GUI launcher, Python modules, desktop entry, Niri config and Hyprland launcher are present" "missing or empty file"
fi

_ok=1
for f in "$UI_LAUNCH" "$UI_BACKEND" "$UI_MAIN" "$UI_VIEW" "$DESKTOP"; do
    [ "$(tail -c 1 -- "$f" | wc -l | tr -d ' ')" = 1 ] || _ok=0
    LC_ALL=C grep -q "$(printf '\r')" "$f" 2>/dev/null && _ok=0
    LC_ALL=C grep -q '[^ -~]' "$f" 2>/dev/null && _ok=0
done
if [ "$_ok" = 1 ]; then
    ok "GUI files are printable ASCII, LF-only and newline-terminated"
else
    bad "GUI files are printable ASCII, LF-only and newline-terminated" "CR, tab, non-ASCII or missing trailing LF"
fi

if [ "$(head -n 1 "$UI_LAUNCH")" = "#!/bin/sh" ]; then
    ok "GUI launcher shebang is #!/bin/sh"
else
    bad "GUI launcher shebang is #!/bin/sh" "got: $(head -n 1 "$UI_LAUNCH")"
fi
if bash -n "$UI_LAUNCH" 2>"$ERR"; then
    ok "bash -n parses iso/veil/copper-veil-ui"
else
    bad "bash -n parses iso/veil/copper-veil-ui" "$(tr '\n' '|' < "$ERR")"
fi
if command -v dash >/dev/null 2>&1; then
    if dash -n "$UI_LAUNCH" 2>"$ERR"; then
        ok "dash -n parses iso/veil/copper-veil-ui"
    else
        bad "dash -n parses iso/veil/copper-veil-ui" "$(tr '\n' '|' < "$ERR")"
    fi
else
    skipn "dash -n parses iso/veil/copper-veil-ui" "dash not installed"
fi
if command -v busybox >/dev/null 2>&1; then
    if busybox sh -n "$UI_LAUNCH" 2>"$ERR"; then
        ok "busybox sh -n parses iso/veil/copper-veil-ui"
    else
        bad "busybox sh -n parses iso/veil/copper-veil-ui" "$(tr '\n' '|' < "$ERR")"
    fi
else
    skipn "busybox sh -n parses iso/veil/copper-veil-ui" "busybox not installed"
fi

awk '!/^[[:space:]]*#/ {print}' "$UI_LAUNCH" > "$CAP/launcher.code"
req "launcher fixes PATH, validates interpreter/module, exits 20 and execs python3 -I -B" "$CAP/launcher.code" \
    'set -u' \
    'PATH=/usr/bin:/bin' \
    'export PATH' \
    'PYTHON=/usr/bin/python3' \
    'UIDIR=/usr/lib/copper/veil/ui' \
    'MAIN=$UIDIR/main.py' \
    '[ ! -x "$PYTHON" ]' \
    '[ ! -f "$MAIN" ] || [ ! -r "$MAIN" ]' \
    'exit 20' \
    'exec "$PYTHON" -I -B "$MAIN" "$@"'
no_pat "launcher never invokes sudo, pkexec, eval, a shell or network tools" "$CAP/launcher.code" \
    '(^|[;&|[:space:]])(sudo|pkexec|eval|setuid)([[:space:]]|$)' \
    'exec[[:space:]]+/bin/sh' \
    '`' \
    'curl|wget|nc '

if [ ! -x /usr/bin/python3 ] || [ -e /usr/lib/copper/veil/ui/main.py ]; then
    skipn "launcher exits 20 when its installed GUI module is missing" "installed python3 or GUI module present on this host"
else
    run_cap sh "$UI_LAUNCH"
    if [ "$RC" = 20 ] && [ ! -s "$OUT" ] && grep -qF 'missing or unreadable' "$ERR"; then
        ok "launcher exits 20 when its installed GUI module is missing"
    else
        bad "launcher exits 20 when its installed GUI module is missing" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
fi

req "desktop entry launches the GUI directly as an unprivileged application" "$DESKTOP" \
    '[Desktop Entry]' \
    'Type=Application' \
    'Name=Copper Veil' \
    'Comment=Privacy domains, leases, handoff and ledger' \
    'Exec=/usr/bin/copper-veil-ui' \
    'TryExec=/usr/bin/copper-veil-ui' \
    'Terminal=false' \
    'Categories=Settings;Security;System;' \
    'StartupNotify=true'
if grep -qE '^Exec=.*(%|sh -c|pkexec|sudo|/bin/sh)' "$DESKTOP"; then
    bad "desktop entry Exec has no field codes or shell invocation" "unsafe Exec line"
else
    ok "desktop entry Exec has no field codes or shell invocation"
fi

awk '!/^[[:space:]]*\/\// {print}' "$NIRI_SKEL" > "$CAP/niri.active"
if grep -qE '^[[:space:]]*Mod\+Alt\+V[[:space:]]+\{[[:space:]]*spawn "/usr/bin/copper-veil-ui";[[:space:]]*\}$' "$CAP/niri.active" \
   && [ "$(grep -cF 'Mod+Alt+V' "$CAP/niri.active")" = 1 ]; then
    ok "Niri config binds Mod+Alt+V exactly once to spawn /usr/bin/copper-veil-ui"
else
    bad "Niri config binds Mod+Alt+V exactly once to spawn /usr/bin/copper-veil-ui" "missing or duplicated active bind"
fi
req "startniri-gate asserts the shipped Niri Copper Veil bind" "$STARTNIRI_GATE" \
    'Mod+Alt+V' \
    'spawn "/usr/bin/copper-veil-ui"'

req "starthyprland points HYPRLAND_CONFIG at a wrapper that loads hyprland.lua and binds SUPER + ALT + V" "$STARTHYP" \
    'VEIL_WRAPPER=$user_conf/.copper-veil-session.lua' \
    '-- Generated by starthyprland on every launch; do not edit.' \
    'require("hyprland")' \
    'hl.bind("SUPER + ALT + V", hl.dsp.exec_cmd("/usr/bin/copper-veil-ui"))' \
    'HYPRLAND_CONFIG=$VEIL_WRAPPER' \
    'export HYPRLAND_CONFIG' \
    'say "Copper Veil: SUPER + ALT + V opens the Copper Veil GUI"'
req "starthyprland respects user config/override and warns on any disabled wrapper path" "$STARTHYP" \
    'warning: HYPRLAND_CONFIG is already set; leaving it and the Copper Veil wrapper untouched' \
    'the Copper Veil hotkey was not added' \
    'is not a regular file; refusing to overwrite it' \
    'umask 077; set -C; : > "$_vc_try"' \
    'unset HYPRLAND_CONFIG' \
    'mv -f "$_vc_tmp" "$VEIL_WRAPPER"'
req "starthyprland-gate covers the Copper Veil wrapper, override and skip paths" "$STARTHYP_GATE" \
    '.copper-veil-session.lua' \
    'Copper Veil: SUPER + ALT + V opens the Copper Veil GUI' \
    'HYPRLAND_CONFIG='

_bc=$(extract_fn "$BUILD" build_copper)
if [ -n "$_bc" ]; then
    printf '%s\n' "$_bc" > "$CAP/build_copper.txt"
    req "build_copper installs GUI launcher 0755 and Python modules 0644" "$CAP/build_copper.txt" \
        'install -m 0755 "$ROOT/veil/copper-veil-ui" "$TGT/usr/bin/copper-veil-ui"' \
        'mkdir -p "$TGT/usr/lib/copper/veil/ui"' \
        'chmod 0755 "$TGT/usr/lib/copper/veil/ui"' \
        'install -m 0644 "$ROOT/veil/ui/backend.py" "$TGT/usr/lib/copper/veil/ui/backend.py"' \
        'install -m 0644 "$ROOT/veil/ui/main.py" "$TGT/usr/lib/copper/veil/ui/main.py"' \
        'install -m 0644 "$ROOT/veil/ui/view.py" "$TGT/usr/lib/copper/veil/ui/view.py"' \
        'install -m 0644 "$ROOT/veil/ui/applications.py" "$TGT/usr/lib/copper/veil/ui/applications.py"'
else
    bad "build_copper function found in build.sh" "extraction returned nothing"
fi
_bg=$(extract_fn "$BUILD" build_gui)
if [ -n "$_bg" ]; then
    printf '%s\n' "$_bg" > "$CAP/build_gui.txt"
    req "build_gui installs python3, python3-gi and gir1.2-gtk-3.0 and verifies the Gtk typelib" "$CAP/build_gui.txt" \
        'python3 python3-gi gir1.2-gtk-3.0' \
        '[ -r "$TGT/usr/lib/x86_64-linux-gnu/girepository-1.0/Gtk-3.0.typelib" ]'
else
    bad "build_gui function found in build.sh" "extraction returned nothing"
fi
_as=$(extract_fn "$BUILD" assert_shell_scripts_parse)
if printf '%s\n' "$_as" | grep -qF 'iso/veil/copper-veil-ui'; then
    ok "build.sh assert_shell_scripts_parse includes iso/veil/copper-veil-ui"
else
    bad "build.sh assert_shell_scripts_parse includes iso/veil/copper-veil-ui" "not in extracted function"
fi

# Match the launcher as a token in the workflow's shell-syntax loop.
# The file list may wrap or group multiple paths on one line; requiring a
# particular trailing backslash made this gate fail on harmless YAML edits.
if awk '
    /^[[:space:]]*for s in / { block=""; in_loop=1 }
    in_loop { block = block $0 "\n" }
    in_loop && /bash -n "\$s"/ {
        active = block
        gsub(/#[^\n]*/, "", active)
        if (active ~ /iso\/veil\/copper-veil-ui/) found=1
        in_loop=0
    }
    END { exit !found }
' "$WORKFLOW"; then
    ok "build-iso.yml parses the Copper Veil GUI launcher in its shell-syntax loop"
else
    bad "build-iso.yml parses the Copper Veil GUI launcher in its shell-syntax loop" "launcher is missing from the bash -n file list"
fi
if [ "$(grep -cF "'iso/veil/**'" "$WORKFLOW")" -eq 2 ]; then
    ok "build-iso.yml cache keys hash iso/veil/** in both caches"
else
    bad "build-iso.yml cache keys hash iso/veil/** in both caches" "missing iso/veil/** cache input"
fi
req "workflow-gate requires tests/veil-ui-gate.sh in build-iso" "$WORKFLOW_GATE" \
    'tests/veil-ui-gate.sh'

awk '/tests\/veil-ui-gate\.sh:/ {on=1} on {print} on && /record veil-ui-gate\.sh ok/ {exit}' "$BRANCH_GATE" > "$CAP/branch_block.txt"
if [ -s "$CAP/branch_block.txt" ]; then
    req "branch-gate runs veil-ui-gate and records skips as skipped, not passing" "$CAP/branch_block.txt" \
        'bash tests/veil-ui-gate.sh' \
        "grep -c '^  skip  '" \
        'record veil-ui-gate.sh skipped' \
        'record veil-ui-gate.sh ok'
else
    bad "branch-gate runs veil-ui-gate and records skips as skipped, not passing" "runner block not found"
fi

# ------------------------------------------------------------ static: security
req "backend fixes pkexec, root CLI, passwd path, bounds and argv construction" "$UI_BACKEND" \
    'PKEXEC = "/usr/bin/pkexec"' \
    'COPPER_VEIL = "/usr/bin/copper-veil"' \
    'PASSWD_PATH = "/etc/passwd"' \
    'DEFAULT_TIMEOUT = 120.0' \
    'MAX_OUTPUT_BYTES = 32 * 1024 * 1024' \
    'FIXED_PATH = "/usr/sbin:/usr/bin:/sbin:/bin"' \
    'argv = [PKEXEC, COPPER_VEIL] + list(args)'
no_pat "backend never uses a shell, eval/exec, pickle, logging or stdout printing" "$UI_BACKEND" \
    'shell=True' \
    'os\.system' \
    'os\.popen' \
    'subprocess\.getoutput' \
    '(^|[^A-Za-z_])eval\(' \
    '(^|[^A-Za-z_])exec\(' \
    'pickle' \
    '__import__\(' \
    'import logging' \
    'logging\.' \
    '(^|[^A-Za-z_])print\('

req "view keeps the lease run hint read-only and only for issued leases" "$UI_VIEW" \
    'self.lease_run_entry.set_editable(False)' \
    'if state == "issued":' \
    'self.lease_run_entry.set_text(backend.lease_run_hint(lease_id))' \
    'self.lease_run_entry.set_text("")' \
    '"Lease state is %s; no run hint." % state'
req "view requires typed confirmations, explicit handoff ack and ephemeral-only vanish" "$UI_VIEW" \
    'self.ledger_clear_entry.get_text() != "CLEAR"' \
    'if not self.handoff_confirm.get_active():' \
    'if self.selected_domain_persistence != "ephemeral":' \
    'self.domain_confirm_entry.get_text() != name' \
    'Type CLEAR to clear the ledger'
req "view help documents Niri/Hyprland shortcuts, terminal commands and no command entry" "$UI_VIEW" \
    'Niri: Mod+Alt+V' \
    'Hyprland: SUPER + ALT + V' \
    'The GUI never opens a terminal' \
    'exposes no command ' \
    'entry for that step.'
no_pat "view never spawns processes or executes user text; file selection is limited to GTK chooser" "$UI_VIEW" \
    'subprocess' \
    'os\.system' \
    'os\.popen' \
    'Popen' \
    'shell=True' \
    '(^|[^A-Za-z_])eval\(' \
    '(^|[^A-Za-z_])exec\(' \
    'pickle' \
    'Gtk\.EntryCompletion'
if [ "$(grep -cF 'Gtk.Entry()' "$UI_VIEW")" = 8 ] \
   && [ "$(grep -cF 'self.lease_run_entry.set_editable(False)' "$UI_VIEW")" = 1 ]; then
    ok "view has only the eight fixed inputs and the sole non-editable entry is the run hint"
else
    bad "view has only the eight fixed inputs and the sole non-editable entry is the run hint" "entry inventory changed"
fi

req "main.py fixes the CLI path and handles --check, --help and bad usage" "$UI_MAIN" \
    'PKEXEC = "/usr/bin/pkexec"' \
    'COPPER_VEIL = "/usr/bin/copper-veil"' \
    'if argv in (["--help"], ["-h"]):' \
    'if argv == ["--check"]:' \
    'if argv:' \
    'return 2' \
    'desktop prerequisites are missing' \
    'the root CLI is still available in a terminal'
no_pat "main.py never spawns shells or evaluates input" "$UI_MAIN" \
    'subprocess' \
    'os\.system' \
    'os\.popen' \
    '(^|[^A-Za-z_])eval\(' \
    '(^|[^A-Za-z_])exec\(' \
    'pickle'

# ------------------------------------------------ headless main.py behaviour
if [ -z "$PY" ]; then
    skipn "Python GUI modules parse as Python 3" "python3 not installed"
    skipn "main.py --check reports ordered headless diagnostics and exits 1" "python3 not installed"
    skipn "main.py --help prints usage and exits 0" "python3 not installed"
    skipn "main.py rejects unknown arguments with rc 2 and usage on stderr" "python3 not installed"
    skipn "main.py refuses to open the GUI without prerequisites and reports diagnostics" "python3 not installed"
else
    if "$PY" -I -B -c 'import ast,sys; [ast.parse(open(p,"rb").read(), filename=p) for p in sys.argv[1:]]' \
            "$UI_BACKEND" "$UI_MAIN" "$UI_VIEW" 2>"$ERR"; then
        ok "Python GUI modules parse as Python 3"
    else
        bad "Python GUI modules parse as Python 3" "$(head -c 200 "$ERR" | tr '\n' '|')"
    fi

    env -u DISPLAY -u WAYLAND_DISPLAY -u WAYLAND_SOCKET "$PY" -I -B "$UI_MAIN" --check >"$OUT" 2>"$ERR"; RC=$?
    _keys=$(sed -n 's/=.*//p' "$OUT" | tr '\n' ' ')
    if [ "$RC" = 1 ] && [ ! -s "$ERR" ] \
       && [ "$(wc -l < "$OUT" | tr -d ' ')" = 7 ] \
       && [ "$_keys" = "python backend gtk display pkexec copper_veil result " ] \
       && grep -qE '^python=[0-9]+\.[0-9]+\.[0-9]+' "$OUT" \
       && grep -qxF 'backend=ok' "$OUT" \
       && grep -qxF 'display=absent' "$OUT" \
       && grep -qxF 'result=unavailable' "$OUT"; then
        ok "main.py --check reports ordered headless diagnostics and exits 1"
    else
        bad "main.py --check reports ordered headless diagnostics and exits 1" "rc=$RC keys=$_keys err=$(head -c 120 "$ERR" | tr '\n' '|')"
    fi

    run_cap "$PY" -I -B "$UI_MAIN" --help
    if [ "$RC" = 0 ] && [ ! -s "$ERR" ] \
       && grep -qF 'usage: copper-veil-ui' "$OUT" \
       && grep -qF -- '--check' "$OUT"; then
        ok "main.py --help prints usage and exits 0"
    else
        bad "main.py --help prints usage and exits 0" "rc=$RC err=$(head -c 120 "$ERR" | tr '\n' '|')"
    fi

    run_cap "$PY" -I -B "$UI_MAIN" --bogus
    if [ "$RC" = 2 ] && [ ! -s "$OUT" ] \
       && grep -qF 'unknown argument: --bogus' "$ERR" \
       && grep -qF 'usage: copper-veil-ui' "$ERR"; then
        ok "main.py rejects unknown arguments with rc 2 and usage on stderr"
    else
        bad "main.py rejects unknown arguments with rc 2 and usage on stderr" "rc=$RC err=$(head -c 120 "$ERR" | tr '\n' '|')"
    fi

    env -u DISPLAY -u WAYLAND_DISPLAY -u WAYLAND_SOCKET "$PY" -I -B "$UI_MAIN" >"$OUT" 2>"$ERR"; RC=$?
    if [ "$RC" = 1 ] && [ ! -s "$OUT" ] \
       && grep -qF 'desktop prerequisites are missing' "$ERR" \
       && grep -qxF 'display=absent' "$ERR" \
       && grep -qxF 'result=unavailable' "$ERR" \
       && grep -qF 'the root CLI is still available in a terminal' "$ERR"; then
        ok "main.py refuses to open the GUI without prerequisites and reports diagnostics"
    else
        bad "main.py refuses to open the GUI without prerequisites and reports diagnostics" "rc=$RC err=$(head -c 160 "$ERR" | tr '\n' '|')"
    fi
fi

# ---------------------------------------------------------- Python unit tests
echo
echo "=== Python unit tests: backend.py and main.py (headless) ==="
if [ -z "$PY" ]; then
    skipn "Python backend unit tests" "python3 not installed"
else
    cat > "$CAP/test_unit.py" <<'VEIL_UI_UNIT_PY'

# Unit tests for iso/veil/ui/backend.py (loaded from argv[2]).
# Results are written to argv[1] as TSV lines: status<TAB>name<TAB>detail

import builtins
import contextlib
import io
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import types

RESULTS_PATH = sys.argv[1]
UI_DIR = sys.argv[2]
TMPDIR = tempfile.mkdtemp(prefix="veil-ui-unit.")

sys.path.insert(0, UI_DIR)
import backend

ORIGINAL_PASSWD_PATH = backend.PASSWD_PATH
RESULTS = []


def _clean(value):
    text = str(value)
    for ch in ("\t", "\r", "\n"):
        text = text.replace(ch, " ")
    return text[:400]


def record(status, name, detail=""):
    with open(RESULTS_PATH, "a", encoding="ascii") as handle:
        if detail:
            handle.write("%s\t%s\t%s\n" % (status, name, _clean(detail)))
        else:
            handle.write("%s\t%s\n" % (status, name))


def check(name, fn):
    try:
        fn()
    except Exception as exc:  # noqa: BLE001 - test harness reports every failure
        record("fail", name, "%s: %s" % (type(exc).__name__, exc))
    else:
        record("ok", name)


def raises_validation(fn):
    try:
        fn()
    except backend.ValidationError as exc:
        assert exc.kind == "invalid-input", exc.kind
        return exc
    except Exception as exc:  # noqa: BLE001
        raise AssertionError("expected ValidationError, got %r" % (exc,))
    raise AssertionError("expected ValidationError, nothing raised")


def raises_out_bad(fn):
    try:
        fn()
    except backend.VeilError as exc:
        assert exc.kind == "invalid-output", "kind=%r" % exc.kind
        assert not isinstance(exc, backend.ValidationError)
        return exc
    except Exception as exc:  # noqa: BLE001
        raise AssertionError("expected invalid-output, got %r" % (exc,))
    raise AssertionError("expected invalid-output, nothing raised")


def raises_veil(fn, kind):
    try:
        fn()
    except backend.VeilError as exc:
        assert exc.kind == kind, "wanted kind %r got %r (%s)" % (kind, exc.kind, exc)
        return exc
    except Exception as exc:  # noqa: BLE001
        raise AssertionError("expected VeilError(%s), got %r" % (kind, exc))
    raise AssertionError("expected VeilError(%s), nothing raised" % kind)


@contextlib.contextmanager
def patched(obj, name, value):
    old = getattr(obj, name)
    setattr(obj, name, value)
    try:
        yield
    finally:
        setattr(obj, name, old)


@contextlib.contextmanager
def env_vars(values):
    saved = {}
    for key, value in values.items():
        saved[key] = os.environ.get(key)
        if value is None:
            os.environ.pop(key, None)
        else:
            os.environ[key] = value
    try:
        yield
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def wait_dead(pid, timeout=3.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with open("/proc/%d/stat" % pid, "r", encoding="ascii") as handle:
                data = handle.read()
        except FileNotFoundError:
            return True
        except OSError:
            return True
        right = data.rfind(")")
        if right != -1 and data[right + 2:right + 3] == "Z":
            return True
        time.sleep(0.02)
    return False


# ------------------------------------------------------------------ constants

def test_constants():
    assert backend.PKEXEC == "/usr/bin/pkexec"
    assert backend.COPPER_VEIL == "/usr/bin/copper-veil"
    assert ORIGINAL_PASSWD_PATH == "/etc/passwd"
    assert backend.DEFAULT_TIMEOUT == 120.0
    assert backend.MAX_OUTPUT_BYTES == 32 * 1024 * 1024
    assert backend.FIXED_PATH == "/usr/sbin:/usr/bin:/sbin:/bin"
    assert backend.ALLOWED_ENV == (
        "DISPLAY",
        "WAYLAND_DISPLAY",
        "XAUTHORITY",
        "XDG_RUNTIME_DIR",
        "XDG_SESSION_TYPE",
        "XDG_SESSION_ID",
        "XDG_SEAT",
        "XDG_VTNR",
        "XDG_CURRENT_DESKTOP",
        "XDG_SESSION_DESKTOP",
        "DESKTOP_SESSION",
        "DBUS_SESSION_BUS_ADDRESS",
    )


def test_backend_import_has_no_gtk():
    assert "gi" not in sys.modules
    assert "Gtk" not in sys.modules


# ------------------------------------------------------------------- validators

def test_domain_valid():
    for value in ("a", "work", "a-b9", "x" * 32, "a--b"):
        assert backend.validate_domain(value) == value


def test_domain_invalid():
    for value in ("", "Work", "1work", "-work", "a" * 33, "a/b", "a b",
                  "a\n", "caf\u00e9", "a_b", None, 7, "work\x00", " work"):
        raises_validation(lambda v=value: backend.validate_domain(v))


def test_network_persistence_valid():
    for value in ("none", "local", "internet"):
        assert backend.validate_network(value) == value
    for value in ("persistent", "ephemeral"):
        assert backend.validate_persistence(value) == value


def test_network_persistence_invalid():
    for value in ("", "None", "lan", "internet\n", None, 1, "none "):
        raises_validation(lambda v=value: backend.validate_network(v))
    for value in ("", "Persistent", "tmpfs", "persistent\n", None, True):
        raises_validation(lambda v=value: backend.validate_persistence(v))


def test_uuid_valid():
    value = "01234567-89ab-cdef-0123-456789abcdef"
    assert backend.validate_uuid(value) == value


def test_uuid_invalid():
    for value in ("", "01234567-89ab-cdef-0123-456789abcde",
                  "01234567-89ab-cdef-0123-456789abcdef0",
                  "01234567-89AB-cdef-0123-456789abcdef",
                  "0123456789abcdef0123456789abcdef",
                  "01234567-89ab-cdef-0123-456789abcdeg",
                  "01234567-89ab-cdef-0123-456789abcdef\n", None, 12):
        raises_validation(lambda v=value: backend.validate_uuid(v))


def test_purpose_valid():
    for value in ("x", "research notes", "a" * 256, "punct !@#$%^&*()", " "):
        assert backend.validate_purpose(value) == value


def test_purpose_invalid():
    for value in ("", "a" * 257, "tab\there", "line\nfeed", "cr\rhere",
                  "nul\x00here", "caf\u00e9", "\x1f", "\x7f", None, 5):
        raises_validation(lambda v=value: backend.validate_purpose(v))


def test_duration_valid():
    cases = {
        "1": 1, "1s": 1, "30s": 30, "10m": 600, "1h": 3600,
        "24h": 86400, "86400": 86400, "86400s": 86400, "1440m": 86400,
        "60m": 3600, "3600s": 3600, "000010m": 600, "000001": 1,
    }
    for text, want in cases.items():
        assert backend.validate_duration(text) == want, (text, want)


def test_duration_invalid():
    for value in ("", "0", "0s", "0m", "0h", "86401", "86401s", "1441m",
                  "25h", "999999", "-1", "+1", "1d", "1S", "1M", "1H",
                  "1 m", "1.5m", "1234567", "000000", "0000000",
                  None, 10, "1\n", "1m "):
        raises_validation(lambda v=value: backend.validate_duration(v))


def test_handoff_name_valid():
    for value in ("a", "report.txt", "A_b-c.d", "0file", "a" * 128, "a..b"):
        assert backend.validate_handoff_name(value) == value


def test_handoff_name_invalid():
    for value in ("", ".hidden", "-dash", "_under", "a" * 129, "a/b",
                  "a b", "caf\u00e9", "a\n", "a\x00b", None, 9):
        raises_validation(lambda v=value: backend.validate_handoff_name(v))


def test_count_valid():
    assert backend.validate_count(1) == 1
    assert backend.validate_count(50) == 50
    assert backend.validate_count(100000) == 100000
    assert backend.validate_count("1") == 1
    assert backend.validate_count("00050") == 50
    assert backend.validate_count("100000") == 100000


def test_count_invalid():
    for value in (0, -1, 100001, True, False, 1.0, "0", "100001", "",
                  "1.0", " 5", "5 ", "abc", "9" * 33, None, [5], "1\n"):
        raises_validation(lambda v=value: backend.validate_count(v))


def test_bool_valid():
    assert backend.validate_bool(True) is True
    assert backend.validate_bool(False) is False


def test_bool_invalid():
    for value in (0, 1, "true", "false", None, [], 1.0):
        raises_validation(lambda v=value: backend.validate_bool(v))


PASSWD_GOOD = (
    b"root:x:0:0:root:/root:/bin/sh\n"
    b"alice:x:1000:1000:Alice:/home/alice:/bin/bash\n"
    b"bob:x:1001:1002:Bob:/home/bob:/bin/sh\n"
    b".dotted:x:1002:1002:Dotted:/home/dotted:/bin/sh\n"
    b"9start:x:1003:1003:Numeric:/home/9start:/bin/sh\n"
    b"nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n"
)


def write_passwd(data):
    handle = tempfile.NamedTemporaryFile(dir=TMPDIR, delete=False)
    handle.write(data)
    handle.close()
    return handle.name


def test_eligible_local_account_accepts():
    path = write_passwd(PASSWD_GOOD)
    with patched(backend, "PASSWD_PATH", path):
        assert backend.eligible_local_account("alice") is True
        assert backend.eligible_local_account("bob") is True
        assert backend.eligible_local_account("nobody") is True
        assert backend.eligible_local_account("root") is False
        assert backend.eligible_local_account("missing") is False
        assert backend.validate_owner("alice") == "alice"
        assert backend.validate_owner("nobody") == "nobody"
        assert backend.eligible_local_account(".dotted") is True
        assert backend.eligible_local_account("9start") is True
        assert backend.validate_owner(".dotted") == ".dotted"
        assert backend.validate_owner("9start") == "9start"


def test_eligible_local_account_bounds():
    cases = [
        (b"u:x:999:1000::/:/bin/sh\n", False),
        (b"u:x:1000:0::/:/bin/sh\n", False),
        (b"u:x:1000:65535::/:/bin/sh\n", False),
        (b"u:x:65534:65534::/:/bin/sh\n", True),
        (b"u:x:65535:1000::/:/bin/sh\n", False),
        (b"u:x:01000:1000::/:/bin/sh\n", False),
        (b"u:x:1000:01000::/:/bin/sh\n", False),
        (b"u:x:abc:1000::/:/bin/sh\n", False),
        (b"u:x:1000::/:/bin/sh:/extra\n", False),
        (b"u:x:1000:1000::/bin/sh\n", False),
        (b"u:x:1000:1000::/:/bin/sh", True),
        (b"u:x:1000:1000::/:/bin/sh\nu:x:1000:1000::/:/bin/sh\n", False),
        (b"u:x:1000:1000::/:/bin/sh\nu:x:1001:1000::/:/bin/sh\n", False),
        (b"u:x:1000:1000::/:/bin/sh\nx:1000:1000::/:/bin/sh\n", True),
    ]
    for index, (data, want) in enumerate(cases):
        path = write_passwd(data)
        with patched(backend, "PASSWD_PATH", path):
            got = backend.eligible_local_account("u")
            assert got is want, "case %d: wanted %r got %r" % (index, want, got)


def test_eligible_local_account_name_and_file_errors():
    path = write_passwd(PASSWD_GOOD)
    with patched(backend, "PASSWD_PATH", path):
        for bad in ("", "a" * 33, "a/b", "a b", "a:b", "caf\u00e9", None, 5, "a\n"):
            assert backend.eligible_local_account(bad) is False, repr(bad)
    with patched(backend, "PASSWD_PATH", os.path.join(TMPDIR, "no-such-passwd")):
        assert backend.eligible_local_account("alice") is False
    big = os.path.join(TMPDIR, "big-passwd")
    with open(big, "wb") as handle:
        handle.write(PASSWD_GOOD)
        handle.truncate(8 * 1024 * 1024 + 1)
    with patched(backend, "PASSWD_PATH", big):
        assert backend.eligible_local_account("alice") is False


def test_validate_owner_rejects():
    path = write_passwd(PASSWD_GOOD)
    with patched(backend, "PASSWD_PATH", path):
        for bad in ("root", "missing", "", "a" * 33, "a/b", "a b",
                    "caf\u00e9", None, 9):
            raises_validation(lambda v=bad: backend.validate_owner(v))


def test_owner_regex_alignment():
    want = r"[A-Za-z0-9_.-]{1,32}"
    assert backend._OWNER_RE.pattern == want
    assert backend._ACCOUNT_RE.pattern == want
    assert backend.DOMAIN_ROW_KEYS == (
        "name", "root", "owner", "network", "persistence", "id"
    )
    for value in ("alice", "9user", ".dot", "-dash", "_under", "a.b-c_9"):
        assert backend._OWNER_RE.fullmatch(value), value
        assert backend._ACCOUNT_RE.fullmatch(value), value
    for value in ("", "a" * 33, "a/b", "a b", "caf\u00e9", "a\n"):
        assert backend._OWNER_RE.fullmatch(value) is None, value
        assert backend._ACCOUNT_RE.fullmatch(value) is None, value


PASSWD_OPS = write_passwd(PASSWD_GOOD)
backend.PASSWD_PATH = PASSWD_OPS


# --------------------------------------------------------------- sanitized env

def test_sanitized_env_whitelist():
    env = {
        "DISPLAY": ":9", "WAYLAND_DISPLAY": "wayland-1",
        "XAUTHORITY": "/tmp/xauth", "XDG_RUNTIME_DIR": "/run/user/1000",
        "XDG_SESSION_TYPE": "wayland", "XDG_SESSION_ID": "3",
        "XDG_SEAT": "seat0", "XDG_VTNR": "1",
        "XDG_CURRENT_DESKTOP": "niri", "XDG_SESSION_DESKTOP": "niri",
        "DESKTOP_SESSION": "niri", "DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/bus",
    }
    with env_vars(env):
        got = backend.sanitized_env()
    for key, value in env.items():
        assert got.get(key) == value, key
    assert got["PATH"] == backend.FIXED_PATH
    assert got["LC_ALL"] == "C"
    assert set(got) == set(env) | {"PATH", "LC_ALL"}


def clear_session_env():
    return {key: None for key in backend.ALLOWED_ENV}


def test_sanitized_env_drops_danger():
    env = {
        "DISPLAY": ":1",
        "COPPER_VEIL_STATE_DIR": "/evil/state",
        "COPPER_VEIL_RUN_DIR": "/evil/run",
        "COPPER_VEIL_WORKSPACE": "/evil/ws",
        "COPPER_VEIL_LIB": "/evil/lib",
        "PKEXEC_UID": "0",
        "LD_PRELOAD": "/evil.so",
        "LD_LIBRARY_PATH": "/evil",
        "PYTHONPATH": "/evil",
        "PYTHONSTARTUP": "/evil.py",
        "BASH_ENV": "/evil.sh",
        "ENV": "/evil.sh",
        "HOME": "/root",
        "USER": "root",
        "PATH": "/evil/bin",
        "LC_ALL": "en_US.UTF-8",
        "TMPDIR": "/evil/tmp",
    }
    with env_vars(clear_session_env()):
        with env_vars(env):
            got = backend.sanitized_env()
    assert set(got) == {"DISPLAY", "PATH", "LC_ALL"}, sorted(got)
    assert got["PATH"] == backend.FIXED_PATH
    assert got["LC_ALL"] == "C"


# ------------------------------------------------------------------ runner args

def test_run_bounded_rejects_argv_shape():
    for argv in ([], (), "true", None, 5, {"a": 1}):
        try:
            backend.run_bounded(argv, {}, timeout=1)
        except ValueError:
            pass
        else:
            raise AssertionError("argv accepted: %r" % (argv,))


def test_run_bounded_rejects_bad_argv_items():
    for argv in (["/bin/true", 5], ["/bin/true", None], ["/bin/true", "a\x00b"]):
        try:
            backend.run_bounded(argv, {}, timeout=1)
        except ValueError:
            pass
        else:
            raise AssertionError("argv accepted: %r" % (argv,))


def test_run_bounded_rejects_bad_env():
    for env in ([], "PATH=/bin", None, 5, ()):
        try:
            backend.run_bounded(["/bin/true"], env, timeout=1)
        except ValueError:
            pass
        else:
            raise AssertionError("env accepted: %r" % (env,))


def test_run_bounded_rejects_bad_timeout():
    for timeout in (0, -1, -0.5, True, False, float("nan"), float("inf"),
                    float("-inf"), "1", None):
        try:
            backend.run_bounded(["/bin/true"], {}, timeout=timeout)
        except ValueError:
            pass
        else:
            raise AssertionError("timeout accepted: %r" % (timeout,))


def test_run_bounded_rejects_bad_max_bytes():
    for value in (0, -1, True, False, 1.5, "10", None):
        try:
            backend.run_bounded(["/bin/true"], {}, timeout=1, max_bytes=value)
        except ValueError:
            pass
        else:
            raise AssertionError("max_bytes accepted: %r" % (value,))


def test_run_bounded_popen_contract():
    seen = {}

    def fake_popen(argv, **kwargs):
        seen["argv"] = argv
        seen["kwargs"] = kwargs
        raise OSError("synthetic spawn failure")

    env = {"PATH": "/usr/bin"}
    with patched(backend.subprocess, "Popen", fake_popen):
        exc = raises_veil(lambda: backend.run_bounded(["/bin/true", "arg"], env, timeout=3, max_bytes=99), "spawn-failed")
    assert exc.message
    assert seen["argv"] == ["/bin/true", "arg"]
    kw = seen["kwargs"]
    assert kw["stdin"] == subprocess.DEVNULL
    assert kw["stdout"] == subprocess.PIPE
    assert kw["stderr"] == subprocess.PIPE
    assert kw["env"] is env
    assert kw["close_fds"] is True
    assert kw["start_new_session"] is True
    assert kw["bufsize"] == 0


# --------------------------------------------------------------- runner runtime

PY = sys.executable
BASE_ENV = {"PATH": backend.FIXED_PATH, "LC_ALL": "C"}


def py_c(code, *args):
    return [PY, "-I", "-B", "-c", code] + list(args)


def test_run_bounded_success_and_stdin_closed():
    code = (
        "import sys\n"
        "data=sys.stdin.buffer.read()\n"
        "sys.stdout.write('out:%d\\n' % len(data))\n"
        "sys.stderr.write('err\\n')\n"
    )
    rc, out, err = backend.run_bounded(py_c(code), BASE_ENV, timeout=10)
    assert rc == 0
    assert out == "out:0\n", repr(out)
    assert err == "err\n", repr(err)


def test_run_bounded_empty_output():
    rc, out, err = backend.run_bounded(py_c("pass"), BASE_ENV, timeout=10)
    assert (rc, out, err) == (0, "", "")


def test_run_bounded_new_session():
    code = "import os,sys; sys.stdout.write('%s %s %s' % (os.getpid(), os.getsid(0), os.getpgrp()))"
    rc, out, err = backend.run_bounded(py_c(code), BASE_ENV, timeout=10)
    assert rc == 0 and err == ""
    pid, sid, pgrp = out.split()
    assert pid == sid == pgrp, (pid, sid, pgrp)


def test_run_bounded_nonzero_and_signal():
    rc, out, err = backend.run_bounded(py_c("import sys; sys.stdout.write('a'); sys.exit(7)"), BASE_ENV, timeout=10)
    assert (rc, out, err) == (7, "a", "")
    code = "import os,signal; os.kill(os.getpid(), signal.SIGKILL)"
    rc, out, err = backend.run_bounded(py_c(code), BASE_ENV, timeout=10)
    assert rc == -signal.SIGKILL, rc


def test_run_bounded_large_output():
    code = (
        "import sys\n"
        "for _ in range(40):\n"
        "    sys.stdout.buffer.write(b'a' * 8192)\n"
        "    sys.stderr.buffer.write(b'b' * 4096)\n"
        "sys.stdout.buffer.flush(); sys.stderr.buffer.flush()\n"
    )
    rc, out, err = backend.run_bounded(py_c(code), BASE_ENV, timeout=10, max_bytes=1024 * 1024)
    assert rc == 0
    assert len(out) == 40 * 8192
    assert len(err) == 40 * 4096
    assert out == "a" * len(out) and err == "b" * len(err)


def test_run_bounded_exact_limit():
    code = "import sys; sys.stdout.write('12345')"
    rc, out, err = backend.run_bounded(py_c(code), BASE_ENV, timeout=10, max_bytes=5)
    assert (rc, out, err) == (0, "12345", "")
    raises_veil(lambda: backend.run_bounded(py_c(code), BASE_ENV, timeout=10, max_bytes=4), "output-limit")


def test_run_bounded_combined_limit():
    code = (
        "import sys\n"
        "sys.stdout.write('a' * 40000); sys.stdout.flush()\n"
        "sys.stderr.write('b' * 40000); sys.stderr.flush()\n"
    )
    raises_veil(lambda: backend.run_bounded(py_c(code), BASE_ENV, timeout=10, max_bytes=65536), "output-limit")


def test_run_bounded_timeout_kills_group():
    pidfile = os.path.join(TMPDIR, "pids-timeout")
    code = (
        "import os,subprocess,sys,time\n"
        "p=subprocess.Popen([sys.executable,'-I','-B','-c','import time; time.sleep(30)'])\n"
        "with open(sys.argv[1],'w') as f:\n"
        "    f.write('%d %d' % (os.getpid(), p.pid))\n"
        "    f.flush()\n"
        "time.sleep(30)\n"
    )
    start = time.monotonic()
    exc = raises_veil(
        lambda: backend.run_bounded(py_c(code, pidfile), BASE_ENV, timeout=1.5),
        "timeout",
    )
    elapsed = time.monotonic() - start
    assert exc.message
    assert 0.5 <= elapsed < 6.0, elapsed
    with open(pidfile, "r", encoding="ascii") as handle:
        parent, child = [int(part) for part in handle.read().split()]
    assert wait_dead(parent), "helper still alive: %d" % parent
    assert wait_dead(child), "helper child still alive: %d" % child


def test_run_bounded_rejects_bad_encoding_and_nul():
    raises_veil(
        lambda: backend.run_bounded(py_c("import sys; sys.stdout.buffer.write(b'\\xff')"), BASE_ENV, timeout=10),
        "invalid-output",
    )
    raises_veil(
        lambda: backend.run_bounded(py_c("import sys; sys.stderr.buffer.write(b'\\xfe')"), BASE_ENV, timeout=10),
        "invalid-output",
    )
    raises_veil(
        lambda: backend.run_bounded(py_c("import sys; sys.stdout.buffer.write(b'a\\x00b\\n')"), BASE_ENV, timeout=10),
        "invalid-output",
    )
    raises_veil(
        lambda: backend.run_bounded(py_c("import sys; sys.stderr.buffer.write(b'\\x00')"), BASE_ENV, timeout=10),
        "invalid-output",
    )


def test_run_bounded_spawn_failure():
    exc = raises_veil(
        lambda: backend.run_bounded([os.path.join(TMPDIR, "no-such-helper")], {}, timeout=1),
        "spawn-failed",
    )
    assert exc.message


# --------------------------------------------------------------- transport unit

def test_run_privileged_raw_fixed_argv_and_env():
    calls = []

    def fake_run(argv, env, timeout=backend.DEFAULT_TIMEOUT, max_bytes=backend.MAX_OUTPUT_BYTES):
        calls.append((argv, env, timeout, max_bytes))
        return 0, "ok\n", ""

    env = {"DISPLAY": ":4", "WAYLAND_DISPLAY": None, "COPPER_VEIL_STATE_DIR": "/evil",
           "LD_PRELOAD": "/evil.so", "PATH": "/evil"}
    with env_vars(env):
        with patched(backend, "run_bounded", fake_run):
            rc, out, err = backend.run_privileged_raw(["show", "work"])
    assert (rc, out, err) == (0, "ok\n", "")
    assert len(calls) == 1
    argv, callenv, timeout, max_bytes = calls[0]
    assert argv == ["/usr/bin/pkexec", "/usr/bin/copper-veil", "show", "work"]
    assert callenv["DISPLAY"] == ":4"
    assert "WAYLAND_DISPLAY" not in callenv
    assert "COPPER_VEIL_STATE_DIR" not in callenv
    assert "LD_PRELOAD" not in callenv
    assert callenv["PATH"] == backend.FIXED_PATH
    assert callenv["LC_ALL"] == "C"
    assert timeout == backend.DEFAULT_TIMEOUT
    assert max_bytes == backend.MAX_OUTPUT_BYTES


def test_run_privileged_raw_args_verbatim_and_limits():
    calls = []

    def fake_run(argv, env, timeout=100.0, max_bytes=1000):
        calls.append((argv, env, timeout, max_bytes))
        return 0, "", ""

    weird = ["handoff", "--name", "a b;$(x)`y`", "--yes"]
    with patched(backend, "run_bounded", fake_run):
        backend.run_privileged_raw(weird, timeout=12.5, max_bytes=4096)
    assert calls[0][0] == ["/usr/bin/pkexec", "/usr/bin/copper-veil"] + weird
    assert calls[0][2] == 12.5 and calls[0][3] == 4096


def test_run_privileged_raw_error_mapping():
    def raising(kind):
        def fake(argv, env, timeout=1, max_bytes=1):
            raise backend.VeilError(kind, "boom")
        return fake

    with patched(backend, "run_bounded", raising("spawn-failed")):
        exc = raises_veil(lambda: backend.run_privileged_raw(["status"]), "auth-failed")
        assert "cannot execute" in exc.message
    for kind in ("timeout", "output-limit", "invalid-output"):
        with patched(backend, "run_bounded", raising(kind)):
            exc = raises_veil(lambda k=kind: backend.run_privileged_raw(["status"]), kind)
            assert exc.message == "boom"
    with patched(backend, "run_bounded", lambda *a, **k: (126, "", "")):
        raises_veil(lambda: backend.run_privileged_raw(["status"]), "auth-cancelled")
    with patched(backend, "run_bounded", lambda *a, **k: (127, "", "")):
        raises_veil(lambda: backend.run_privileged_raw(["status"]), "auth-failed")
    with patched(backend, "run_bounded", lambda *a, **k: (3, "out", "err")):
        assert backend.run_privileged_raw(["status"]) == (3, "out", "err")


def test_error_summary():
    assert backend._error_summary("first\nsecond\n\n") == "second"
    assert backend._error_summary("") == ""
    assert backend._error_summary(" \n\t\n") == ""
    assert backend._error_summary("a\tb\x07c\n") == "a b c"
    assert backend._error_summary("caf\u00e9\n") == "caf"
    long = "x" * 700
    assert backend._error_summary(long + "\n") == "x" * 500
    assert backend._error_summary("\n".join(["one", "  last  "])) == "last"


def test_run_ok_mapping():
    with patched(backend, "run_privileged_raw", lambda args: (0, "hello\n", "")):
        assert backend._run_ok(["x"]) == "hello\n"
    with patched(backend, "run_privileged_raw", lambda args: (2, "", "bad usage\n")):
        exc = raises_veil(lambda: backend._run_ok(["x"]), "usage-error")
        assert exc.message == "bad usage"
    with patched(backend, "run_privileged_raw", lambda args: (2, "", "")):
        exc = raises_veil(lambda: backend._run_ok(["x"]), "usage-error")
        assert "status 2" in exc.message
    with patched(backend, "run_privileged_raw", lambda args: (1, "", "failed hard\n")):
        exc = raises_veil(lambda: backend._run_ok(["x"]), "command-failed")
        assert exc.message == "failed hard"
    with patched(backend, "run_privileged_raw", lambda args: (7, "", "")):
        exc = raises_veil(lambda: backend._run_ok(["x"]), "command-failed")
        assert "status 7" in exc.message


# ------------------------------------------------------------------ line helpers

def test_lines_helpers_valid():
    assert backend._lines_nonempty("a\nb\n", "x") == ["a", "b"]
    assert backend._lines_allow_empty("", "x") == []
    assert backend._lines_allow_empty("a\n", "x") == ["a"]
    assert backend._lines_allow_empty("a\nb\n", "x") == ["a", "b"]


def test_lines_nonempty_rejects():
    for value in ("", "a", "a\r\n", "a\rb\n", "a\x00b\n", "a\n\n", "\n", None, 5):
        raises_out_bad(lambda v=value: backend._lines_nonempty(v, "x"))
    for value in ("\n", "a\n\n", "a", "a\r\n", "a\x00\n", None):
        raises_out_bad(lambda v=value: backend._lines_allow_empty(v, "x"))


def test_ordered_kv_accepts():
    line = "name=work root=/var/lib/copper/veil/domains/work owner=alice network=none persistence=persistent id=%s" % UUID1
    got = backend._ordered_kv_line(line, backend.DOMAIN_ROW_KEYS, "domain")
    assert got == {
        "name": "work", "root": "/var/lib/copper/veil/domains/work",
        "owner": "alice", "network": "none", "persistence": "persistent",
        "id": UUID1,
    }
    got2 = backend._ordered_kv_line("a=x=y b=z", ("a", "b"), "x")
    assert got2 == {"a": "x=y", "b": "z"}


def test_ordered_kv_rejects():
    keys = ("a", "b")
    for line in ("", "b=1 a=2", "a=1", "a=1 b=2 c=3", "a=1  b=2",
                 " a=1 b=2", "a=1 b=2 ", "a=1\tb=2", "a= b=2", "a=1 b=",
                 "a=1 b=2\x00", "a=1 z=2", None, 5):
        raises_out_bad(lambda v=line: backend._ordered_kv_line(v, keys, "x"))


def test_prefixed_kv():
    got = backend._prefixed_kv_line("destroyed name=work persistence=ephemeral\n", "destroyed", ("name", "persistence"), "destroy")
    assert got == {"name": "work", "persistence": "ephemeral"}
    for text in ("destroyed name=work persistence=ephemeral", "destroyed  name=work persistence=ephemeral\n",
                 "bad name=work persistence=ephemeral\n", "destroyed name=work persistence=ephemeral\nextra\n",
                 "destroyed\n", "", "destroyed name=work\n"):
        raises_out_bad(lambda v=text: backend._prefixed_kv_line(v, "destroyed", ("name", "persistence"), "destroy"))


UUID1 = "11111111-2222-3333-4444-555555555555"
UUID2 = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
UUID3 = "00000000-0000-0000-0000-000000000000"
UUID4 = "12345678-1234-1234-1234-123456789abc"


def lease_row_text(**over):
    fields = {
        "id": UUID1, "domain": "work", "state": "issued", "network": "none",
        "persistence": "persistent", "owner": "alice", "reusable": "no",
        "expires_at": "1700000100",
    }
    fields.update(over)
    return " ".join("%s=%s" % (k, fields[k]) for k in backend.LEASE_LIST_KEYS)


def lease_show_text(**over):
    fields = {
        "id": UUID1, "domain": "work", "purpose": "research notes",
        "network": "local", "persistence": "persistent", "owner": "alice",
        "uid": "1000", "gid": "1000", "state": "issued",
        "issued_at": "1700000000", "expires_at": "1700000600",
        "reusable": "yes", "claimed_at": "-", "unit": "-",
        "gate": "/run/copper/veil/leases/%s.gate" % UUID1,
    }
    fields.update(over)
    return "".join("%s=%s\n" % (k, fields[k]) for k in backend.LEASE_SHOW_KEYS)


def ledger_fields(**over):
    fields = {
        "timestamp": "1700000000", "event": "domain.create", "domain": "work",
        "lease": "-", "network": "none", "persistence": "persistent",
        "name": "-", "size": "-", "sha256": "-", "result": "ok",
        "detail": "created",
    }
    fields.update(over)
    return "\t".join(str(fields[k]) for k in backend.LEDGER_KEYS)


def test_parse_lease_row_valid():
    for state in backend._LEASE_STATES:
        row = backend.parse_lease_row(lease_row_text(state=state))
        assert row["id"] == UUID1 and row["state"] == state


def test_parse_lease_row_rejects():
    bads = [
        lease_row_text(id="bad"), lease_row_text(domain="Work"),
        lease_row_text(state="live"), lease_row_text(network="lan"),
        lease_row_text(persistence="tmpfs"), lease_row_text(owner="a/b"),
        lease_row_text(reusable="true"), lease_row_text(expires_at="12a"),
        lease_row_text(expires_at="1" * 13),
        lease_row_text() + "\n", " " + lease_row_text(),
        lease_row_text().replace("domain=work", "domain=work\x00"),
    ]
    for line in bads:
        raises_out_bad(lambda v=line: backend.parse_lease_row(v))


def test_parse_lease_show_valid():
    got = backend.parse_lease_show(lease_show_text())
    assert got["id"] == UUID1 and got["purpose"] == "research notes"
    got = backend.parse_lease_show(lease_show_text(purpose="a=b"))
    assert got["purpose"] == "a=b"
    active = lease_show_text(
        state="active", claimed_at="1700000010",
        unit="copper-veil-" + UUID1,
    )
    assert backend.parse_lease_show(active)["state"] == "active"
    revoking = lease_show_text(
        state="revoking", claimed_at="1700000010",
        unit="copper-veil-" + UUID1,
    )
    assert backend.parse_lease_show(revoking)["state"] == "revoking"
    for state in ("issued", "used", "revoked", "expired"):
        assert backend.parse_lease_show(lease_show_text(state=state))["state"] == state


def test_parse_lease_show_rejects_structure():
    for text in ("", lease_show_text().rstrip("\n"),
                 lease_show_text().replace("purpose=", "domain=x\npurpose=", 1),
                 lease_show_text() + "\n", lease_show_text() + "extra=1\n",
                 lease_show_text().replace("id=" + UUID1, "id=bad", 1)):
        raises_out_bad(lambda v=text: backend.parse_lease_show(v))


def test_parse_lease_show_rejects_fields():
    bads = [
        lease_show_text(purpose=""), lease_show_text(purpose="x" * 257),
        lease_show_text(purpose="tab\tx"), lease_show_text(purpose="caf\u00e9"),
        lease_show_text(uid="999"), lease_show_text(uid="65535"),
        lease_show_text(uid="abc"), lease_show_text(gid="0"),
        lease_show_text(gid="65535"), lease_show_text(domain="Work"),
        lease_show_text(network="lan"), lease_show_text(persistence="tmpfs"),
        lease_show_text(owner="a/b"), lease_show_text(state="live"),
        lease_show_text(issued_at="1699999999"),
        lease_show_text(issued_at="abc"),
        lease_show_text(expires_at="1700000000"),
        lease_show_text(expires_at="1700086401"),
        lease_show_text(reusable="true"),
        lease_show_text(claimed_at="1700000010"),
        lease_show_text(unit="copper-veil-" + UUID1),
    ]
    for text in bads:
        raises_out_bad(lambda v=text: backend.parse_lease_show(v))


def test_parse_lease_show_claims_and_gate():
    active = lease_show_text(state="active", claimed_at="1700000010", unit="copper-veil-" + UUID1)
    for over in (
        {"claimed_at": "-"}, {"claimed_at": "abc"},
        {"unit": "copper-veil-" + UUID2}, {"unit": "-"},
        {"gate": "relative/leases/%s.gate" % UUID1},
        {"gate": "/run/copper/veil/leases/%s.gate" % UUID2},
        {"gate": "/run/../leases/%s.gate" % UUID1},
        {"gate": ""},
    ):
        fields = {
            "id": UUID1, "domain": "work", "purpose": "research notes",
            "network": "local", "persistence": "persistent", "owner": "alice",
            "uid": "1000", "gid": "1000", "state": "active",
            "issued_at": "1700000000", "expires_at": "1700000600",
            "reusable": "yes", "claimed_at": "1700000010",
            "unit": "copper-veil-" + UUID1,
            "gate": "/run/copper/veil/leases/%s.gate" % UUID1,
        }
        fields.update(over)
        text = "".join("%s=%s\n" % (k, fields[k]) for k in backend.LEASE_SHOW_KEYS)
        raises_out_bad(lambda v=text: backend.parse_lease_show(v))


def test_parse_ledger_rows_valid():
    row = backend.parse_ledger_row(ledger_fields())
    assert row["event"] == "domain.create" and row["lease"] == "-"
    lease = ledger_fields(event="lease.run", lease=UUID2, result="timeout",
                          detail="rc=124", network="internet", persistence="ephemeral")
    row = backend.parse_ledger_row(lease)
    assert row["lease"] == UUID2 and row["result"] == "timeout"
    copy = ledger_fields(
        event="handoff.copy", domain="dest", name="report.pdf", size="1234",
        sha256="a" * 64, result="ok", detail="from=src",
    )
    row = backend.parse_ledger_row(copy)
    assert row["name"] == "report.pdf" and row["detail"] == "from=src"
    deny = ledger_fields(
        event="handoff.deny", domain="dest", name="report.pdf", size="-",
        sha256="-", result="denied", detail="reason=6",
    )
    row = backend.parse_ledger_row(deny)
    assert row["result"] == "denied" and row["detail"] == "reason=6"
    assert backend.parse_ledger_row(ledger_fields(timestamp="1" * 32))["timestamp"] == "1" * 32
    assert backend.parse_ledger_text("") == []
    assert len(backend.parse_ledger_text(ledger_fields() + "\n" + copy + "\n")) == 2


def test_parse_ledger_row_rejects_base_fields():
    cases = [
        "only\ttwo", ledger_fields() + "\textra",
        ledger_fields(timestamp="123"), ledger_fields(timestamp="1" * 33),
        ledger_fields(timestamp="abc"), ledger_fields(timestamp="1699999999"),
        ledger_fields(event="domain.explode"),
        ledger_fields(domain="Work"), ledger_fields(lease="bad"),
        ledger_fields(network="lan"), ledger_fields(persistence="tmpfs"),
        ledger_fields(result="maybe"), ledger_fields(name="x"),
        ledger_fields(size="1"), ledger_fields(sha256="a" * 64),
        ledger_fields(detail="bad\x00"), ledger_fields(detail="caf\u00e9"),
        ledger_fields(detail="a" * 4097),
    ]
    for line in cases:
        raises_out_bad(lambda v=line: backend.parse_ledger_row(v))


def test_parse_ledger_handoff_rejects():
    good_copy = dict(event="handoff.copy", domain="dest", name="f.bin",
                     size="1", sha256="b" * 64, result="ok", detail="from=src")
    good_deny = dict(event="handoff.deny", domain="dest", name="f.bin",
                     size="-", sha256="-", result="denied", detail="reason=5")
    bads = []
    for over in (
        {"name": ".bad"}, {"name": ""}, {"name": "a/b"},
        {"size": "x"}, {"size": "-"},
        {"sha256": "B" * 64}, {"sha256": "b" * 63}, {"sha256": "-"},
        {"result": "failed"}, {"detail": "src"},
        {"detail": "from=bad/domain"}, {"detail": "from="},
        {"domain": "Bad"},
    ):
        fields = dict(good_copy); fields.update(over)
        bads.append(ledger_fields(**fields))
    for over in (
        {"name": ".bad"}, {"size": "1"}, {"sha256": "b" * 64},
        {"result": "ok"}, {"result": "failed"},
        {"detail": "reason="}, {"detail": "why=1"}, {"detail": "reason"},
    ):
        fields = dict(good_deny); fields.update(over)
        bads.append(ledger_fields(**fields))
    for line in bads:
        raises_out_bad(lambda v=line: backend.parse_ledger_row(v))


def test_parse_ledger_text_rejects_newlines():
    for text in ("\n", ledger_fields() + "\n\n", ledger_fields() + "\r\n",
                 ledger_fields(), None, 3):
        raises_out_bad(lambda v=text: backend.parse_ledger_text(v))


def domain_row_text(name="work", root=None, owner="alice", network="none", persistence="persistent", id=UUID3):
    if root is None:
        root = "/var/lib/copper/veil/domains/%s" % name
    return "name=%s root=%s owner=%s network=%s persistence=%s id=%s" % (
        name, root, owner, network, persistence, id)


def snapshot_text(
    landlock=("landlock_abi=7", "landlock_scopes=abstract-unix-socket,signal"),
    domains=(), leases=(), ledger=(), domains_count=None, leases_count=None,
    ledger_bytes=None, ledger_events=None, ledger_pending=0,
    extra_status=(), header="snapshot=1",
):
    if domains_count is None:
        domains_count = len(domains)
    if leases_count is None:
        leases_count = len(leases)
    if ledger_events is None:
        ledger_events = len(ledger)
    if ledger_bytes is None:
        ledger_bytes = 0 if ledger_events == 0 else 4096
    lines = [header, "@status",
             "state_dir=/var/lib/copper/veil",
             "run_dir=/run/copper/veil",
             "workspace=/run/copper-veil",
             "lib=/usr/lib/copper/veil",
             "domains=%d" % domains_count,
             "leases=%d" % leases_count,
             "ledger_bytes=%d" % ledger_bytes,
             "ledger_events=%d" % ledger_events,
             "ledger_pending=%d" % ledger_pending]
    lines.extend(extra_status)
    lines.extend(landlock)
    lines.append("@domains")
    lines.extend(domains)
    lines.append("@leases")
    lines.extend(leases)
    lines.append("@ledger")
    lines.extend(ledger)
    return "\n".join(lines) + "\n"


def test_parse_snapshot_minimal_available():
    got = backend.parse_snapshot(snapshot_text(), 50)
    assert got["version"] == 1 and got["count"] == 50
    assert got["landlock"] == {"degraded": False, "abi": 7, "scopes": "abstract-unix-socket,signal"}
    assert got["domains"] == [] and got["leases"] == [] and got["ledger"] == []
    assert got["status"]["domains"] == 0 and got["status"]["leases"] == 0
    assert got["status"]["ledger_pending"] == 0
    got = backend.parse_snapshot(snapshot_text(), "50")
    assert got["count"] == 50
    assert backend.parse_snapshot(snapshot_text(ledger_pending=3), 50)["status"]["ledger_pending"] == 3


def test_parse_snapshot_populated_and_limited():
    domains = [
        domain_row_text("work", persistence="persistent", id=UUID3),
        domain_row_text("ephem", root="/run/copper/veil/domains/ephem", persistence="ephemeral", network="local", id=UUID4),
    ]
    leases = [lease_row_text(id=UUID1), lease_row_text(id=UUID2, domain="ephem", state="revoked", persistence="ephemeral")]
    ledger = [ledger_fields(), ledger_fields(event="lease.grant", lease=UUID1, network="local")]
    full = snapshot_text(domains=domains, leases=leases, ledger=ledger, ledger_bytes=123, ledger_events=2, ledger_pending=1)
    got = backend.parse_snapshot(full, 10)
    assert len(got["domains"]) == 2 and len(got["leases"]) == 2
    assert got["domains"][0]["id"] == UUID3 and got["domains"][1]["id"] == UUID4
    assert len(got["ledger"]) == 2 and got["status"]["ledger_events"] == 2
    assert got["status"]["ledger_pending"] == 1
    limited = snapshot_text(domains=domains, leases=leases, ledger=ledger[:1], ledger_bytes=123, ledger_events=2)
    got = backend.parse_snapshot(limited, 1)
    assert len(got["ledger"]) == 1 and got["count"] == 1
    got = backend.parse_snapshot(
        snapshot_text(landlock=("landlock=unavailable", "landlock_scopes=unavailable")), 50
    )
    assert got["landlock"] == {"degraded": True, "abi": None, "scopes": "unavailable"}


def test_parse_snapshot_rejects_header_status():
    cases = [
        snapshot_text(header="snapshot=2"), snapshot_text(header=""),
        snapshot_text().replace("@status\n", "", 1),
        snapshot_text().replace("state_dir=/var/lib/copper/veil", "run_dir=/run/copper/veil\nstate_dir=/var/lib/copper/veil", 1),
        snapshot_text().replace("state_dir=/var/lib/copper/veil", "state_dir=relative", 1),
        snapshot_text().replace("domains=0", "domains=abc", 1),
        snapshot_text().replace("leases=0", "leases=-1", 1),
        snapshot_text().replace("ledger_bytes=0", "ledger_bytes=x", 1),
        snapshot_text().replace("ledger_pending=0", "ledger_pending=x", 1),
        snapshot_text().replace("ledger_pending=0\n", "", 1),
        snapshot_text().replace("ledger_pending=0", "ledger_pending=-1", 1),
        snapshot_text().rstrip("\n"), snapshot_text() + "\n",
        snapshot_text().replace("\n", "\r\n"),
    ]
    for text in cases:
        raises_out_bad(lambda v=text: backend.parse_snapshot(v, 50))


def test_parse_snapshot_rejects_landlock():
    cases = [
        snapshot_text(landlock=("landlock_abi=7",)),
        snapshot_text(landlock=("landlock_abi=x", "landlock_scopes=unavailable")),
        snapshot_text(landlock=("landlock_abi=7", "landlock_scopes=")),
        snapshot_text(landlock=("landlock_abi=7", "landlock_scopes=bad/scope")),
        snapshot_text(landlock=("landlock=unavailable",)),
        snapshot_text(landlock=("landlock=nope", "landlock_scopes=unavailable")),
        snapshot_text(landlock=("landlock=unavailable", "landlock_scopes=bad scope")),
        snapshot_text(landlock=()),
    ]
    for text in cases:
        raises_out_bad(lambda v=text: backend.parse_snapshot(v, 50))


def test_parse_snapshot_rejects_sections_and_rows():
    good_d = domain_row_text("work")
    good_l = lease_row_text(id=UUID1)
    good_g = ledger_fields()
    cases = [
        snapshot_text().replace("@domains\n", "", 1),
        snapshot_text().replace("@leases\n", "", 1),
        snapshot_text().replace("@ledger\n", "", 1),
        snapshot_text(domains=("bogus row",)),
        snapshot_text(leases=("bogus row",)),
        snapshot_text(ledger=("bogus row",)),
        snapshot_text(domains=(good_d, domain_row_text("work", root="/tmp/work"))),
        snapshot_text(domains=(domain_row_text("work", id="bad"),)),
        snapshot_text(domains=(good_d, domain_row_text("work", id=UUID4))),
        snapshot_text(leases=(good_l, lease_row_text(id=UUID1, state="used"))),
        snapshot_text(domains=(good_d, good_d)),
        snapshot_text(leases=(good_l, good_l)),
    ]
    for text in cases:
        raises_out_bad(lambda v=text: backend.parse_snapshot(v, 50))


def test_parse_snapshot_rejects_count_mismatches():
    good_d = domain_row_text("work")
    good_l = lease_row_text(id=UUID1)
    good_g = ledger_fields()
    cases = [
        snapshot_text(domains=(good_d,), domains_count=0),
        snapshot_text(domains=(good_d,), domains_count=2),
        snapshot_text(leases=(good_l,), leases_count=0),
        snapshot_text(leases=(good_l,), leases_count=2),
        snapshot_text(ledger_events=1, ledger_bytes=0, ledger=(good_g,)),
        snapshot_text(ledger_events=0, ledger_bytes=10, ledger=()),
        snapshot_text(ledger_events=2, ledger=(good_g,)),
        snapshot_text(ledger_events=1, ledger=()),
        snapshot_text(ledger=(good_g, good_g), ledger_events=1),
    ]
    for text in cases:
        raises_out_bad(lambda v=text: backend.parse_snapshot(v, 50))
    raises_out_bad(lambda: backend.parse_snapshot(snapshot_text(ledger=(good_g, good_g), ledger_events=2), 1))
    for bad in (0, 100001, True, "0", "x"):
        raises_validation(lambda v=bad: backend.parse_snapshot(snapshot_text(), v))


# ------------------------------------------------------------------- operations

class CallCapture:
    def __init__(self, *outputs):
        self.calls = []
        self.outputs = list(outputs)

    def __call__(self, args):
        self.calls.append(list(args))
        if not self.outputs:
            raise AssertionError("unexpected extra _run_ok call: %r" % (args,))
        out = self.outputs.pop(0)
        if isinstance(out, Exception):
            raise out
        return out


def test_create_domain():
    out = "name=work root=/var/lib/copper/veil/domains/work owner=alice network=local persistence=ephemeral id=%s\n" % UUID1
    cap = CallCapture(out)
    with patched(backend, "_run_ok", cap):
        row = backend.create_domain("work", "alice", "local", "ephemeral")
    assert cap.calls == [["create", "work", "--user", "alice", "--network", "local", "--persistence", "ephemeral"]]
    assert row == {
        "name": "work", "root": "/var/lib/copper/veil/domains/work",
        "owner": "alice", "network": "local", "persistence": "ephemeral",
        "id": UUID1,
    }


def test_create_domain_bad_output():
    good = "name=work root=/var/lib/copper/veil/domains/work owner=alice network=local persistence=ephemeral id=%s\n" % UUID1
    bads = [
        good.replace("name=work", "name=home"),
        good.replace("owner=alice", "owner=bob"),
        good.replace("network=local", "network=none"),
        good.replace("persistence=ephemeral", "persistence=persistent"),
        good.replace("root=/var/lib/copper/veil/domains/work", "root=relative"),
        good.replace("id=" + UUID1, "id=bad"),
        good.replace(" id=" + UUID1, ""),
        good + "extra=1\n", good.rstrip("\n"), "",
    ]
    for text in bads:
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.create_domain("work", "alice", "local", "ephemeral"))


def test_create_domain_validation_before_run():
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        for args in (("Bad", "alice", "none", "ephemeral"),
                     ("work", "root", "none", "ephemeral"),
                     ("work", "alice", "lan", "ephemeral"),
                     ("work", "alice", "none", "tmpfs")):
            raises_validation(lambda a=args: backend.create_domain(*a))
    assert cap.calls == []


def test_list_domains():
    cap = CallCapture("", domain_row_text("a") + "\n" + domain_row_text("b", root="/tmp/b", id=UUID4) + "\n")
    with patched(backend, "_run_ok", cap):
        assert backend.list_domains() == []
        rows = backend.list_domains()
    assert cap.calls == [["list"], ["list"]]
    assert [r["name"] for r in rows] == ["a", "b"]
    assert [r["id"] for r in rows] == [UUID3, UUID4]
    for text in (domain_row_text("a") + "\n" + domain_row_text("a") + "\n", "bad\n", "x\r\n",
                 domain_row_text("a", id="bad") + "\n",
                 domain_row_text("a").replace(" id=" + UUID3, "") + "\n"):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(backend.list_domains)


def show_text(name="work", id=UUID1):
    return (
        "name=%s\nroot=/var/lib/copper/veil/domains/%s\n"
        "workspace=/run/copper-veil/%s\nowner=alice\nnetwork=none\n"
        "persistence=persistent\nlive_leases=0\nid=%s\n" % (name, name, name, id)
    )


def test_show_domain():
    cap = CallCapture(show_text())
    with patched(backend, "_run_ok", cap):
        got = backend.show_domain("work")
    assert cap.calls == [["show", "work"]]
    assert got["name"] == "work" and got["live_leases"] == "0" and got["id"] == UUID1
    for text in (show_text("other"), show_text().replace("live_leases=0", "live_leases=x"),
                 show_text().replace("network=none", "network=lan"),
                 show_text().replace("workspace=/run/copper-veil/work", "workspace=relative"),
                 show_text(id="bad"),
                 show_text().replace("id=" + UUID1 + "\n", ""),
                 show_text() + "extra=1\n", show_text().rstrip("\n")):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.show_domain("work"))
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        raises_validation(lambda: backend.show_domain("Bad"))
    assert cap.calls == []


def test_set_network():
    cap = CallCapture(
        "name=work network=internet result=ok\n",
        "name=work network=internet result=unchanged\n",
    )
    with patched(backend, "_run_ok", cap):
        assert backend.set_network("work", "internet")["result"] == "ok"
        assert backend.set_network("work", "internet")["result"] == "unchanged"
    assert cap.calls == [["set-network", "work", "internet"], ["set-network", "work", "internet"]]
    for text in ("name=work network=none result=ok\n", "name=other network=internet result=ok\n",
                 "name=work network=internet result=maybe\n", "name=work network=internet result=ok",
                 "name=work network=internet result=ok\nextra\n", ""):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.set_network("work", "internet"))
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        raises_validation(lambda: backend.set_network("Bad", "internet"))
        raises_validation(lambda: backend.set_network("work", "lan"))
    assert cap.calls == []


def test_destroy_domain():
    cap = CallCapture("destroyed name=work persistence=persistent\n")
    with patched(backend, "_run_ok", cap):
        got = backend.destroy_domain("work")
    assert cap.calls == [["destroy", "work", "--yes"]]
    assert got == {"name": "work", "persistence": "persistent"}
    for text in ("destroyed name=other persistence=persistent\n",
                 "destroyed name=work persistence=tmpfs\n",
                 "destroyed name=work persistence=persistent", ""):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.destroy_domain("work"))
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        raises_validation(lambda: backend.destroy_domain("Bad"))
    assert cap.calls == []


def test_vanish_domain():
    cap = CallCapture("vanished name=work persistence=ephemeral\n")
    with patched(backend, "_run_ok", cap):
        got = backend.vanish_domain("work")
    assert cap.calls == [["vanish", "work", "--yes"]]
    assert got == {"name": "work", "persistence": "ephemeral"}
    for text in ("vanished name=work persistence=persistent\n",
                 "vanished name=other persistence=ephemeral\n",
                 "vanished name=work persistence=ephemeral", ""):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.vanish_domain("work"))
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        raises_validation(lambda: backend.vanish_domain("Bad"))
    assert cap.calls == []


def grant_out(reusable=False, domain="work"):
    return (
        "id=%s domain=%s network=local persistence=ephemeral owner=alice "
        "state=issued expires_at=1700000600 reusable=%s\n"
        % (UUID1, domain, "yes" if reusable else "no")
    )


def test_grant_lease():
    cap = CallCapture(grant_out(False), grant_out(True))
    with patched(backend, "_run_ok", cap):
        got = backend.grant_lease("work", "research notes", "10m", False)
        got2 = backend.grant_lease("work", "research notes", "1h", True)
    assert cap.calls == [
        ["lease", "grant", "work", "--purpose", "research notes", "--duration", "10m"],
        ["lease", "grant", "work", "--purpose", "research notes", "--duration", "1h", "--reusable"],
    ]
    assert got["id"] == UUID1 and got["state"] == "issued" and got["reusable"] == "no"
    assert got2["reusable"] == "yes"


def test_grant_lease_bad_output():
    bads = [
        grant_out(False).replace("state=issued", "state=used"),
        grant_out(False).replace("reusable=no", "reusable=yes"),
        grant_out(False).replace("domain=work", "domain=other"),
        grant_out(False).replace("id=" + UUID1, "id=bad"),
        grant_out(False).replace("owner=alice", "owner=a/b"),
        grant_out(False).replace("expires_at=1700000600", "expires_at=abc"),
        grant_out(False) + "extra=1\n", grant_out(False).rstrip("\n"), "",
    ]
    for text in bads:
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.grant_lease("work", "x", "10m", False))
    with patched(backend, "_run_ok", CallCapture(grant_out(False))):
        raises_out_bad(lambda: backend.grant_lease("work", "x", "10m", True))


def test_grant_lease_validation_before_run():
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        for args in (("Bad", "x", "10m", False), ("work", "", "10m", False),
                     ("work", "x", "0", False), ("work", "x", "10m", 1),
                     ("work", "x", "10m", "yes")):
            raises_validation(lambda a=args: backend.grant_lease(*a))
    assert cap.calls == []


def test_list_leases():
    rows_text = lease_row_text(id=UUID1) + "\n" + lease_row_text(id=UUID2, state="used") + "\n"
    cap = CallCapture("", rows_text)
    with patched(backend, "_run_ok", cap):
        assert backend.list_leases() == []
        rows = backend.list_leases()
    assert cap.calls == [["lease", "list"], ["lease", "list"]]
    assert [r["id"] for r in rows] == [UUID1, UUID2]
    for text in (lease_row_text() + "\n" + lease_row_text() + "\n", "bad\n", lease_row_text()):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(backend.list_leases)


def test_show_lease():
    cap = CallCapture(lease_show_text())
    with patched(backend, "_run_ok", cap):
        got = backend.show_lease(UUID1)
    assert cap.calls == [["lease", "show", UUID1]]
    assert got["id"] == UUID1 and got["purpose"] == "research notes"
    with patched(backend, "_run_ok", CallCapture(lease_show_text(id=UUID2, gate="/run/copper/veil/leases/%s.gate" % UUID2))):
        raises_out_bad(lambda: backend.show_lease(UUID1))
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        raises_validation(lambda: backend.show_lease("bad"))
    assert cap.calls == []


def test_revoke_lease():
    out = "revoked id=%s domain=work state=revoked\n" % UUID1
    cap = CallCapture(out)
    with patched(backend, "_run_ok", cap):
        got = backend.revoke_lease(UUID1)
    assert cap.calls == [["lease", "revoke", UUID1]]
    assert got == {"id": UUID1, "domain": "work", "state": "revoked"}
    for text in ("revoked id=%s domain=work state=used\n" % UUID1,
                 "revoked id=%s domain=work state=revoked\n" % UUID2,
                 "revoked id=bad domain=work state=revoked\n",
                 "revoked id=%s domain=Work state=revoked\n" % UUID1,
                 "revoked id=%s domain=work state=revoked" % UUID1, ""):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.revoke_lease(UUID1))
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        raises_validation(lambda: backend.revoke_lease("not-a-uuid"))
    assert cap.calls == []


def test_lease_run_hint():
    want = "sudo /usr/bin/copper-veil lease run %s -- <program> [args...]" % UUID1
    assert backend.lease_run_hint(UUID1) == want
    raises_validation(lambda: backend.lease_run_hint("bad"))


def test_handoff_operation():
    sha = "0123456789abcdef" * 4
    out = "ok name=report.txt from=work to=ephem size=1234 sha256=%s\n" % sha
    cap = CallCapture(out)
    with patched(backend, "_run_ok", cap):
        got = backend.handoff("work", "ephem", "report.txt")
    assert cap.calls == [["handoff", "--from", "work", "--to", "ephem", "--name", "report.txt", "--yes"]]
    assert got == {"name": "report.txt", "from": "work", "to": "ephem", "size": "1234", "sha256": sha}


def test_handoff_rejects_output():
    sha = "a" * 64
    good = "ok name=report.txt from=work to=ephem size=1234 sha256=%s\n" % sha
    bads = [
        good.replace("name=report.txt", "name=other.txt"),
        good.replace("from=work", "from=other"),
        good.replace("to=ephem", "to=other"),
        good.replace("size=1234", "size=abc"),
        good.replace("size=1234", "size=-1"),
        good.replace(sha, "A" * 64),
        good.replace(sha, "a" * 63),
        good.replace("ok ", "no ", 1),
        good + "extra=1\n", good.rstrip("\n"), "",
    ]
    for text in bads:
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.handoff("work", "ephem", "report.txt"))


def test_handoff_validation_before_run():
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        raises_validation(lambda: backend.handoff("work", "work", "report.txt"))
        raises_validation(lambda: backend.handoff("Bad", "ephem", "report.txt"))
        raises_validation(lambda: backend.handoff("work", "Bad", "report.txt"))
        raises_validation(lambda: backend.handoff("work", "ephem", ".bad"))
    assert cap.calls == []


def test_identity_flags():
    sha = "0123456789abcdef" * 4
    cap = CallCapture(
        "name=work network=local result=ok\n",
        "destroyed name=work persistence=persistent\n",
        "vanished name=work persistence=ephemeral\n",
        grant_out(False),
        "ok name=report.txt from=work to=ephem size=1234 sha256=%s\n" % sha,
    )
    with patched(backend, "_run_ok", cap):
        backend.set_network("work", "local", domain_id=UUID1)
        backend.destroy_domain("work", domain_id=UUID1)
        backend.vanish_domain("work", domain_id=UUID1)
        backend.grant_lease("work", "research notes", "10m", False, domain_id=UUID1)
        backend.handoff(
            "work", "ephem", "report.txt", source_id=UUID1, destination_id=UUID2
        )
    assert cap.calls == [
        ["set-network", "work", "local", "--id", UUID1],
        ["destroy", "work", "--yes", "--id", UUID1],
        ["vanish", "work", "--yes", "--id", UUID1],
        ["lease", "grant", "work", "--purpose", "research notes",
         "--duration", "10m", "--id", UUID1],
        ["handoff", "--from", "work", "--to", "ephem", "--name", "report.txt",
         "--yes", "--from-id", UUID1, "--to-id", UUID2],
    ]
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        raises_validation(lambda: backend.set_network("work", "local", domain_id="bad"))
        raises_validation(lambda: backend.destroy_domain("work", domain_id="bad"))
        raises_validation(lambda: backend.vanish_domain("work", domain_id="bad"))
        raises_validation(
            lambda: backend.grant_lease("work", "note", "10m", False, domain_id="bad")
        )
        raises_validation(
            lambda: backend.handoff("work", "ephem", "file", source_id="bad")
        )
        raises_validation(
            lambda: backend.handoff("work", "ephem", "file", destination_id="bad")
        )
    assert cap.calls == []


def reconcile_line(**over):
    fields = {
        "pending": "0", "committed": "0", "uncommitted": "0",
        "unverifiable": "0", "appended": "0", "duplicate": "0",
    }
    fields.update(over)
    return "reconcile " + " ".join(
        "%s=%s" % (key, fields[key]) for key in backend.RECONCILE_KEYS
    ) + "\n"


def test_reconcile_ledger():
    cap = CallCapture(
        reconcile_line(pending="3", committed="2", uncommitted="1",
                       appended="1", duplicate="1"),
        reconcile_line(pending="4", committed="1", uncommitted="1",
                       unverifiable="2", appended="0", duplicate="1"),
    )
    with patched(backend, "_run_ok", cap):
        got = backend.reconcile_ledger()
        got2 = backend.reconcile_ledger()
    assert cap.calls == [["ledger", "reconcile"], ["ledger", "reconcile"]]
    assert got == {
        "pending": 3, "committed": 2, "uncommitted": 1,
        "unverifiable": 0, "appended": 1, "duplicate": 1,
    }
    assert got2 == {
        "pending": 4, "committed": 1, "uncommitted": 1,
        "unverifiable": 2, "appended": 0, "duplicate": 1,
    }
    assert backend.RECONCILE_KEYS == (
        "pending", "committed", "uncommitted", "unverifiable", "appended",
        "duplicate",
    )
    bads = [
        reconcile_line().replace("reconcile ", "reconciled ", 1),
        reconcile_line().replace(" duplicate=0", "", 1),
        reconcile_line() + " duplicate=0",
        reconcile_line().replace(" duplicate=0", " extra=0", 1),
        reconcile_line(pending="x"),
        reconcile_line(appended="-1"),
        reconcile_line(pending="1", committed="1", appended="0", duplicate="0"),
        reconcile_line(pending="2", appended="0", duplicate="0"),
        reconcile_line().rstrip("\n"),
        reconcile_line() + "\n",
        "",
    ]
    for text in bads:
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(lambda v=text: backend.reconcile_ledger())


def test_show_ledger():
    row = ledger_fields()
    cap = CallCapture("", row + "\n")
    with patched(backend, "_run_ok", cap):
        assert backend.show_ledger() == []
        rows = backend.show_ledger(200)
    assert cap.calls == [["ledger", "show", "50"], ["ledger", "show", "200"]]
    assert len(rows) == 1 and rows[0]["event"] == "domain.create"
    cap = CallCapture(row + "\n")
    with patched(backend, "_run_ok", cap):
        backend.show_ledger("100000")
    assert cap.calls == [["ledger", "show", "100000"]]
    with patched(backend, "_run_ok", CallCapture("bad\n")):
        raises_out_bad(lambda: backend.show_ledger(5))
    cap = CallCapture()
    with patched(backend, "_run_ok", cap):
        for bad in (0, 100001, True, "x"):
            raises_validation(lambda v=bad: backend.show_ledger(v))
    assert cap.calls == []


def test_rotate_ledger():
    cap = CallCapture("ledger rotated\n", "ledger is empty; nothing rotated\n")
    with patched(backend, "_run_ok", cap):
        assert backend.rotate_ledger() == {"rotated": True, "message": "ledger rotated"}
        assert backend.rotate_ledger() == {"rotated": False, "message": "ledger is empty; nothing rotated"}
    assert cap.calls == [["ledger", "rotate"], ["ledger", "rotate"]]
    for text in ("", "ledger rotated", "ledger rotated\nextra\n",
                 "Ledger rotated\n", "ledger is empty\n", "ledger is empty; nothing rotated"):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(backend.rotate_ledger)


def test_clear_ledger():
    cap = CallCapture("ledger cleared\n")
    with patched(backend, "_run_ok", cap):
        assert backend.clear_ledger() == {"message": "ledger cleared"}
    assert cap.calls == [["ledger", "clear", "--yes"]]
    for text in ("", "ledger cleared", "ledger cleared\n\n", "cleared\n", "ledger cleared \n"):
        with patched(backend, "_run_ok", CallCapture(text)):
            raises_out_bad(backend.clear_ledger)


def test_snapshot_wrapper_success():
    good = snapshot_text()
    degraded = snapshot_text(landlock=("landlock=unavailable", "landlock_scopes=unavailable"))
    calls = []

    def fake(args):
        calls.append(list(args))
        return 0, good, ""

    with patched(backend, "run_privileged_raw", fake):
        got = backend.snapshot()
    assert calls == [["snapshot", "50"]]
    assert got["landlock"]["degraded"] is False and got["count"] == 50

    def fake2(args):
        calls.append(list(args))
        return 1, degraded, ""

    with patched(backend, "run_privileged_raw", fake2):
        got = backend.snapshot("7")
    assert calls[-1] == ["snapshot", "7"]
    assert got["landlock"]["degraded"] is True and got["count"] == 7


def test_snapshot_wrapper_failures():
    good = snapshot_text()
    degraded = snapshot_text(landlock=("landlock=unavailable", "landlock_scopes=unavailable"))
    cases = [
        ((1, "", "boom\n"), "command-failed", "boom"),
        ((1, "", ""), "command-failed", "snapshot failed"),
        ((2, "", "bad count\n"), "usage-error", "bad count"),
        ((2, "", ""), "usage-error", "snapshot"),
        ((3, "", "broken\n"), "command-failed", "broken"),
        ((3, "", ""), "command-failed", "status 3"),
    ]
    for ret, kind, needle in cases:
        with patched(backend, "run_privileged_raw", lambda args, r=ret: r):
            exc = raises_veil(lambda: backend.snapshot(10), kind)
            assert needle in exc.message, (needle, exc.message)
    for rc, text, stderr, needle in (
        (0, degraded, "", "Landlock"),
        (0, "", "", ""),
        (1, good, "", "degraded"),
        (1, "bad\n", "", ""),
        (0, "bad\n", "", ""),
    ):
        with patched(backend, "run_privileged_raw", lambda args, r=rc, t=text, e=stderr: (r, t, e)):
            exc = raises_veil(lambda: backend.snapshot(10), "invalid-output")
            assert needle in exc.message, (needle, exc.message)


def test_snapshot_wrapper_validation():
    calls = []
    with patched(backend, "run_privileged_raw", lambda args: calls.append(args)):
        for bad in (0, 100001, True, "x"):
            raises_validation(lambda v=bad: backend.snapshot(v))
    assert calls == []


# ------------------------------------------------------------------ main module

def test_main_probe_ready_with_fake_gtk():
    sys.path.insert(0, UI_DIR)
    import main as uimain

    fake_gi = types.ModuleType("gi")
    fake_gi.require_version = lambda namespace, version: None
    fake_repo = types.ModuleType("gi.repository")
    fake_gtk = types.SimpleNamespace(
        get_major_version=lambda: 3,
        get_minor_version=lambda: 24,
        get_micro_version=lambda: 41,
    )
    fake_repo.Gtk = fake_gtk
    fake_gi.repository = fake_repo
    saved = {k: sys.modules.get(k) for k in ("gi", "gi.repository", "gi.repository.Gtk")}
    sys.modules["gi"] = fake_gi
    sys.modules["gi.repository"] = fake_repo
    sys.modules["gi.repository.Gtk"] = fake_gtk
    try:
        with patched(uimain, "_executable", lambda path: True):
            with env_vars({"DISPLAY": ":42", "WAYLAND_DISPLAY": None}):
                info = uimain.probe()
        assert info["backend"] == "ok"
        assert info["gtk"] == "3.24.41", info
        assert info["display"] == "present"
        assert info["pkexec"] == "present" and info["copper_veil"] == "present"
        assert info["result"] == "ready", info
    finally:
        for key, value in saved.items():
            if value is None:
                sys.modules.pop(key, None)
            else:
                sys.modules[key] = value


def test_main_probe_unavailable_and_gui_refusal():
    sys.path.insert(0, UI_DIR)
    import main as uimain

    with patched(uimain, "_executable", lambda path: path == uimain.PKEXEC):
        with env_vars({"DISPLAY": None, "WAYLAND_DISPLAY": None}):
            info = uimain.probe()
    assert info["pkexec"] == "present" and info["copper_veil"] == "missing"
    assert info["display"] == "absent"
    assert info["result"] == "unavailable"

    with patched(uimain, "_executable", lambda path: False):
        with env_vars({"DISPLAY": None, "WAYLAND_DISPLAY": None}):
            info = uimain.probe()
            out = io.StringIO()
            err = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = uimain.run_gui()
    assert info["pkexec"] == "missing" and info["result"] == "unavailable"
    assert rc == 1 and out.getvalue() == ""
    text = err.getvalue()
    assert "prerequisites are missing" in text and "result=unavailable" in text
    assert "copper_veil=missing" in text
    assert "the root CLI is still available in a terminal" in text


def test_main_argument_handling():
    sys.path.insert(0, UI_DIR)
    import main as uimain

    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        assert uimain.main(["--help"]) == 0
    assert "usage: copper-veil-ui" in out.getvalue()
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        assert uimain.main(["-h"]) == 0
    assert "--check" in out.getvalue()
    err = io.StringIO()
    out = io.StringIO()
    with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
        assert uimain.main(["--bogus"]) == 2
    assert out.getvalue() == ""
    assert "unknown argument: --bogus" in err.getvalue()
    assert "usage: copper-veil-ui" in err.getvalue()
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        assert uimain.main(["--check", "extra"]) == 2


# ---------------------------------------------------------------------- run all

try:
    check("backend constants match the fixed root-CLI contract", test_constants)
    check("backend imports without GTK or display modules", test_backend_import_has_no_gtk)

    check("validate_domain accepts valid names", test_domain_valid)
    check("validate_domain rejects malformed names", test_domain_invalid)
    check("network and persistence validators accept known values", test_network_persistence_valid)
    check("network and persistence validators fail closed", test_network_persistence_invalid)
    check("validate_uuid accepts canonical lowercase UUIDs", test_uuid_valid)
    check("validate_uuid rejects malformed UUIDs", test_uuid_invalid)
    check("validate_purpose accepts 1..256 printable ASCII", test_purpose_valid)
    check("validate_purpose rejects controls, non-ASCII and oversize", test_purpose_invalid)
    check("validate_duration converts accepted durations to seconds", test_duration_valid)
    check("validate_duration rejects out-of-range and malformed durations", test_duration_invalid)
    check("validate_handoff_name accepts valid names", test_handoff_name_valid)
    check("validate_handoff_name rejects unsafe names", test_handoff_name_invalid)
    check("validate_count accepts integer and digit-string counts", test_count_valid)
    check("validate_count rejects bool, range and malformed counts", test_count_invalid)
    check("validate_bool accepts only real booleans", test_bool_valid)
    check("validate_bool rejects truthy and string values", test_bool_invalid)
    check("eligible_local_account resolves eligible /etc/passwd accounts", test_eligible_local_account_accepts)
    check("eligible_local_account enforces uid/gid bounds and single records", test_eligible_local_account_bounds)
    check("eligible_local_account rejects bad names, missing and oversize files", test_eligible_local_account_name_and_file_errors)
    check("validate_owner rejects root, missing and malformed owners", test_validate_owner_rejects)
    check("owner regexes match the root CLI policy and account grammar", test_owner_regex_alignment)

    check("sanitized_env keeps all whitelisted session variables", test_sanitized_env_whitelist)
    check("sanitized_env drops COPPER_VEIL_*, loader and interpreter variables", test_sanitized_env_drops_danger)

    check("run_bounded rejects non-sequence and empty argv", test_run_bounded_rejects_argv_shape)
    check("run_bounded rejects non-string and NUL argv items", test_run_bounded_rejects_bad_argv_items)
    check("run_bounded rejects non-dict env", test_run_bounded_rejects_bad_env)
    check("run_bounded rejects zero, negative, bool and non-finite timeouts", test_run_bounded_rejects_bad_timeout)
    check("run_bounded rejects invalid max_bytes values", test_run_bounded_rejects_bad_max_bytes)
    check("run_bounded launches Popen with fixed safe keyword arguments", test_run_bounded_popen_contract)

    check("run_bounded captures stdout/stderr with stdin closed", test_run_bounded_success_and_stdin_closed)
    check("run_bounded accepts empty output", test_run_bounded_empty_output)
    check("run_bounded starts the helper in a new session/process group", test_run_bounded_new_session)
    check("run_bounded returns nonzero status and signal termination", test_run_bounded_nonzero_and_signal)
    check("run_bounded reads large stdout and stderr without deadlock", test_run_bounded_large_output)
    check("run_bounded enforces the exact output byte boundary", test_run_bounded_exact_limit)
    check("run_bounded caps combined stdout and stderr bytes", test_run_bounded_combined_limit)
    check("run_bounded timeout kills the helper process group", test_run_bounded_timeout_kills_group)
    check("run_bounded rejects invalid UTF-8 and NUL output", test_run_bounded_rejects_bad_encoding_and_nul)
    check("run_bounded maps exec failure to spawn-failed", test_run_bounded_spawn_failure)

    check("run_privileged_raw invokes fixed pkexec+copper-veil with sanitized env", test_run_privileged_raw_fixed_argv_and_env)
    check("run_privileged_raw passes arguments verbatim and forwards limits", test_run_privileged_raw_args_verbatim_and_limits)
    check("run_privileged_raw maps spawn/auth/rc statuses safely", test_run_privileged_raw_error_mapping)
    check("_error_summary selects a printable bounded last line", test_error_summary)
    check("_run_ok maps exit codes to usage-error/command-failed", test_run_ok_mapping)

    check("line helpers parse LF-terminated output", test_lines_helpers_valid)
    check("line helpers reject CR, NUL, blank and unterminated output", test_lines_nonempty_rejects)
    check("_ordered_kv_line accepts exact ordered key=value lines", test_ordered_kv_accepts)
    check("_ordered_kv_line rejects order, spacing and field errors", test_ordered_kv_rejects)
    check("_prefixed_kv_line accepts prefixed ordered lines and rejects variants", test_prefixed_kv)
    check("parse_lease_row accepts every lease state", test_parse_lease_row_valid)
    check("parse_lease_row rejects malformed lease rows", test_parse_lease_row_rejects)
    check("parse_lease_show accepts settled and claimed lease records", test_parse_lease_show_valid)
    check("parse_lease_show rejects structural damage", test_parse_lease_show_rejects_structure)
    check("parse_lease_show rejects invalid field values", test_parse_lease_show_rejects_fields)
    check("parse_lease_show enforces claim fields and matching gate paths", test_parse_lease_show_claims_and_gate)
    check("parse_ledger_row accepts base, lease and handoff rows", test_parse_ledger_rows_valid)
    check("parse_ledger_row rejects invalid base fields and bytes", test_parse_ledger_row_rejects_base_fields)
    check("parse_ledger_row enforces handoff.copy and handoff.deny fields", test_parse_ledger_handoff_rejects)
    check("parse_ledger_text rejects malformed newline framing", test_parse_ledger_text_rejects_newlines)
    check("parse_snapshot parses minimal available-Landlock snapshot", test_parse_snapshot_minimal_available)
    check("parse_snapshot parses populated rows and limits ledger rows", test_parse_snapshot_populated_and_limited)
    check("parse_snapshot rejects header, status and framing errors", test_parse_snapshot_rejects_header_status)
    check("parse_snapshot rejects malformed Landlock sections", test_parse_snapshot_rejects_landlock)
    check("parse_snapshot rejects missing sections, bad rows and duplicates", test_parse_snapshot_rejects_sections_and_rows)
    check("parse_snapshot rejects count and ledger disagreements", test_parse_snapshot_rejects_count_mismatches)

    check("create_domain builds fixed argv and validates response", test_create_domain)
    check("create_domain rejects mismatched or malformed output", test_create_domain_bad_output)
    check("create_domain validates before invoking the runner", test_create_domain_validation_before_run)
    check("list_domains parses rows and rejects duplicates", test_list_domains)
    check("show_domain parses details and rejects mismatches", test_show_domain)
    check("set_network parses ok/unchanged and rejects mismatches", test_set_network)
    check("destroy_domain validates output and argv", test_destroy_domain)
    check("vanish_domain requires ephemeral result and matching name", test_vanish_domain)
    check("grant_lease builds argv with/without --reusable", test_grant_lease)
    check("grant_lease rejects mismatched or malformed output", test_grant_lease_bad_output)
    check("grant_lease validates before invoking the runner", test_grant_lease_validation_before_run)
    check("list_leases parses rows and rejects duplicates", test_list_leases)
    check("show_lease parses record and rejects mismatches", test_show_lease)
    check("revoke_lease parses revoked row and rejects mismatches", test_revoke_lease)
    check("lease_run_hint returns the root-terminal hint only", test_lease_run_hint)
    check("handoff passes fixed argv and parses verification output", test_handoff_operation)
    check("handoff rejects malformed or mismatched output", test_handoff_rejects_output)
    check("handoff validates domains/name before invoking the runner", test_handoff_validation_before_run)
    check("identity flags pass validated --id/--from-id/--to-id argv", test_identity_flags)
    check("show_ledger requests bounded rows and parses TSV", test_show_ledger)
    check("rotate_ledger maps exact rotate/empty messages", test_rotate_ledger)
    check("clear_ledger requires the exact cleared message", test_clear_ledger)
    check("reconcile_ledger parses counts and rejects inconsistent totals", test_reconcile_ledger)
    check("snapshot accepts rc0 available and rc1 degraded snapshots", test_snapshot_wrapper_success)
    check("snapshot maps failures and rc/degraded mismatches", test_snapshot_wrapper_failures)
    check("snapshot validates count before invoking the runner", test_snapshot_wrapper_validation)

    check("main.probe reports ready only with all prerequisites", test_main_probe_ready_with_fake_gtk)
    check("main.probe/run_gui refuse unavailable desktops with diagnostics", test_main_probe_unavailable_and_gui_refusal)
    check("main argument handling covers help and bad usage", test_main_argument_handling)
finally:
    shutil.rmtree(TMPDIR, ignore_errors=True)

VEIL_UI_UNIT_PY
    UNIT_RESULTS="$CAP/unit.tsv"
    : > "$UNIT_RESULTS"
    "$PY" -I -B "$CAP/test_unit.py" "$UNIT_RESULTS" "$UI_DIR" >"$OUT" 2>"$ERR"
    _rc=$?
    _n=0
    while IFS=$'\t' read -r _status _name _detail; do
        [ -n "$_status" ] || continue
        _n=$((_n + 1))
        case "$_status" in
            ok)   ok "$_name" ;;
            fail) bad "$_name" "${_detail:-failed}" ;;
            skip) skipn "$_name" "${_detail:-skipped}" ;;
            *)    bad "unit result row" "unexpected status: $_status" ;;
        esac
    done < "$UNIT_RESULTS"
    if [ "$_rc" -ne 0 ]; then
        bad "Python unit suite exited cleanly" "rc=$_rc $(head -c 200 "$ERR" | tr '\n' '|')"
    elif [ "$_n" -ne 96 ]; then
        bad "Python unit suite completed all 96 checks" "got $_n result rows"
    fi
fi

# ------------------------------------------------------- root CLI integration
echo
echo "=== root integration: backend -> fake pkexec wrapper -> real CLI and helpers ==="
CCBIN=$(command -v gcc || command -v cc || true)
if [ -z "$PY" ]; then
    skipn "root CLI integration via fake pkexec wrapper (16 steps)" "python3 not installed"
elif [ "$(id -u)" -ne 0 ]; then
    skipn "root CLI integration via fake pkexec wrapper (16 steps)" "must run as root (use sudo)"
elif [ -z "$CCBIN" ]; then
    skipn "root CLI integration via fake pkexec wrapper (16 steps)" "no C compiler (gcc/cc) available"
else
    INT_BASE=$(mktemp -d /var/lib/veil-ui-int.XXXXXX 2>/dev/null || mktemp -d "${TMPDIR:-/tmp}/veil-ui-int.XXXXXX") || INT_BASE=
    if [ -z "$INT_BASE" ]; then
        bad "integration fixture directory created" "mktemp failed"
    else
        chmod 0711 "$INT_BASE"
        INT_STATE="$INT_BASE/state"
        INT_RUN="$INT_BASE/run"
        INT_WS="$INT_BASE/ws"
        INT_LIB="$INT_BASE/lib"
        INT_BIN="$INT_BASE/bin"
        mkdir -p "$INT_STATE" "$INT_RUN" "$INT_WS" "$INT_LIB" "$INT_BIN" 2>/dev/null || true
        chmod 0700 "$INT_STATE" "$INT_RUN" "$INT_WS" "$INT_BIN" 2>/dev/null || true
        chmod 0755 "$INT_LIB" 2>/dev/null || true
        _ic_ok=1
        _ic_err=
        for _pair in "copper-veil-exec:copper-veil-exec.c" "copper-veil-handoff:copper-veil-handoff.c" "copper-veil-pty:copper-veil-pty.c"; do
            _bin=${_pair%%:*}
            _src=${_pair##*:}
            if ! "$CCBIN" -std=c11 -Wall -Wextra -Werror -O2 -o "$INT_LIB/$_bin" "$REPO/iso/veil/$_src" >"$OUT" 2>"$ERR"; then
                _ic_ok=0
                _ic_err="$_bin: $(head -c 160 "$ERR" | tr '\n' '|')"
                break
            fi
            chmod 0755 "$INT_LIB/$_bin"
        done
        if [ "$_ic_ok" -ne 1 ]; then
            bad "integration helpers compile clean (-std=c11 -Wall -Wextra -Werror -O2)" "$_ic_err"
            skipn "root CLI integration via fake pkexec wrapper (16 steps)" "helpers failed to compile"
        else
            INT_LOG="$INT_BASE/elevate.log"
            INT_WRAP="$INT_BIN/elevate"
            cat > "$INT_WRAP" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$INT_LOG"
COPPER_VEIL_STATE_DIR="$INT_STATE" COPPER_VEIL_RUN_DIR="$INT_RUN" COPPER_VEIL_WORKSPACE="$INT_WS" COPPER_VEIL_LIB="$INT_LIB" exec "\$@"
EOF
            chmod 0755 "$INT_WRAP"
            TMPFS_OK=0
            mkdir -p "$INT_BASE/probe" 2>/dev/null || true
            chmod 0700 "$INT_BASE/probe" 2>/dev/null || true
            if mount -t tmpfs -o size=1m,mode=0700 tmpfs "$INT_BASE/probe" 2>/dev/null; then
                if umount "$INT_BASE/probe" 2>/dev/null; then
                    TMPFS_OK=1
                fi
            fi
            rmdir "$INT_BASE/probe" 2>/dev/null || true
            cat > "$CAP/test_integration.py" <<'VEIL_UI_INTEGRATION_PY'

# Root integration tests: Copper Veil Python backend -> fake pkexec wrapper ->
# real root CLI and compiled helpers under temporary disjoint state dirs.
# Results: argv[1] TSV status/name/detail. Remaining args describe the fixture.

import hashlib
import os
import stat
import subprocess
import sys
import time

RESULTS_PATH = sys.argv[1]
UI_DIR = sys.argv[2]
WRAPPER = sys.argv[3]
CLI = sys.argv[4]
STATE = sys.argv[5]
RUN = sys.argv[6]
WSROOT = sys.argv[7]
LIB = sys.argv[8]
ELEVATE_LOG = sys.argv[9]
TMPFS_OK = sys.argv[10] == "1"

sys.path.insert(0, UI_DIR)
import backend


def record(status, name, detail=""):
    text = str(detail)
    for ch in ("\t", "\r", "\n"):
        text = text.replace(ch, " ")
    text = text[:400]
    with open(RESULTS_PATH, "a", encoding="ascii") as handle:
        if detail:
            handle.write("%s\t%s\t%s\n" % (status, name, text))
        else:
            handle.write("%s\t%s\n" % (status, name))


class Skip(Exception):
    pass


CTX = {}


def step(name, fn, needs=(), skip_if_broken=True):
    if skip_if_broken and CTX.get("broken"):
        record("skip", name, "skipped after an earlier integration failure")
        return
    for key in needs:
        if not CTX.get(key):
            record("skip", name, "missing prerequisite: %s" % key)
            return
    try:
        fn()
    except Skip as exc:
        record("skip", name, str(exc))
    except Exception as exc:  # noqa: BLE001
        record("fail", name, "%s: %s" % (type(exc).__name__, exc))
        if skip_if_broken:
            CTX["broken"] = True
    else:
        record("ok", name)


def backend_error(expected_kind, fn):
    try:
        fn()
    except backend.VeilError as exc:
        assert exc.kind == expected_kind, "wanted %s got %s (%s)" % (expected_kind, exc.kind, exc.message)
        return exc
    raise AssertionError("expected VeilError(%s), nothing raised" % expected_kind)


def validation_error(fn):
    try:
        fn()
    except backend.ValidationError as exc:
        assert exc.kind == "invalid-input"
        return exc
    raise AssertionError("expected ValidationError, nothing raised")


def elevate_lines():
    try:
        with open(ELEVATE_LOG, "r", encoding="utf-8") as handle:
            return handle.read().splitlines()
    except FileNotFoundError:
        return []


def stat_is_root_0600(path):
    st = os.lstat(path)
    return (
        stat.S_ISREG(st.st_mode)
        and st.st_uid == 0
        and st.st_gid == 0
        and stat.S_IMODE(st.st_mode) == 0o600
    )


def pick_owner():
    try:
        with open("/etc/passwd", "rb") as handle:
            raw = handle.read(8 * 1024 * 1024 + 1)
    except OSError:
        return None
    if len(raw) > 8 * 1024 * 1024:
        return None
    counts = {}
    ids = {}
    for line in raw.split(b"\n"):
        parts = line.split(b":")
        if len(parts) != 7:
            continue
        try:
            name = parts[0].decode("ascii")
        except UnicodeDecodeError:
            continue
        counts[name] = counts.get(name, 0) + 1
        ids[name] = (parts[2], parts[3])
    for name in sorted(counts):
        if counts[name] != 1:
            continue
        if not backend.eligible_local_account(name):
            continue
        uid_b, gid_b = ids[name]
        try:
            uid = int(uid_b.decode("ascii"), 10)
            gid = int(gid_b.decode("ascii"), 10)
        except (UnicodeDecodeError, ValueError):
            continue
        return name, uid, gid
    return None


OWNER_INFO = pick_owner()
if OWNER_INFO is None:
    record("skip", "root CLI integration via fake elevate wrapper", "no eligible local /etc/passwd account")
    sys.exit(0)
OWNER, OWNER_UID, OWNER_GID = OWNER_INFO

backend.PKEXEC = WRAPPER
backend.COPPER_VEIL = CLI
# Keep backend.PASSWD_PATH at the real /etc/passwd; owner validation must agree
# with what the CLI will resolve.
assert backend.PASSWD_PATH == "/etc/passwd"


# ------------------------------------------------------------------- fixture

def test_fixture():
    assert os.path.isfile(WRAPPER) and os.access(WRAPPER, os.X_OK)
    st = os.lstat(WRAPPER)
    assert st.st_uid == 0 and st.st_gid == 0
    assert (st.st_mode & 0o6000) == 0, "test wrapper must not be setuid/setgid"
    assert os.path.isfile(CLI)
    assert os.path.isdir(STATE) and os.path.isdir(RUN) and os.path.isdir(WSROOT) and os.path.isdir(LIB)
    for helper in ("copper-veil-exec", "copper-veil-handoff", "copper-veil-pty"):
        path = os.path.join(LIB, helper)
        hst = os.lstat(path)
        assert stat.S_ISREG(hst.st_mode) and hst.st_uid == 0 and hst.st_gid == 0
        assert stat.S_IMODE(hst.st_mode) & 0o022 == 0
        assert stat.S_IMODE(hst.st_mode) & 0o111


step("integration fixture: non-setuid fake wrapper, CLI, helpers and temp dirs", test_fixture, skip_if_broken=False)


# ------------------------------------------------------------------- invalid input

def test_invalid_inputs_do_not_invoke_wrapper():
    before = len(elevate_lines())
    calls = [
        lambda: backend.create_domain("Bad", OWNER, "none", "persistent"),
        lambda: backend.create_domain("okay", "root", "none", "persistent"),
        lambda: backend.create_domain("okay", OWNER, "lan", "persistent"),
        lambda: backend.create_domain("okay", OWNER, "none", "tmpfs"),
        lambda: backend.show_domain("Bad"),
        lambda: backend.set_network("Bad", "none"),
        lambda: backend.set_network("okay", "lan"),
        lambda: backend.set_network("okay", "none", domain_id="bad"),
        lambda: backend.destroy_domain("Bad"),
        lambda: backend.destroy_domain("okay", domain_id="bad"),
        lambda: backend.vanish_domain("Bad"),
        lambda: backend.vanish_domain("okay", domain_id="bad"),
        lambda: backend.grant_lease("Bad", "purpose", "10m", False),
        lambda: backend.grant_lease("okay", "", "10m", False),
        lambda: backend.grant_lease("okay", "purpose", "0", False),
        lambda: backend.grant_lease("okay", "purpose", "10m", 1),
        lambda: backend.grant_lease("okay", "purpose", "10m", False, domain_id="bad"),
        lambda: backend.show_lease("not-a-uuid"),
        lambda: backend.revoke_lease("not-a-uuid"),
        lambda: backend.handoff("Bad", "okay", "file"),
        lambda: backend.handoff("okay", "okay", "file"),
        lambda: backend.handoff("okay", "other", "../escape"),
        lambda: backend.handoff("okay", "other", "file", source_id="bad"),
        lambda: backend.handoff("okay", "other", "file", destination_id="bad"),
        lambda: backend.show_ledger(0),
        lambda: backend.show_ledger(100001),
        lambda: backend.show_ledger(True),
        lambda: backend.snapshot(0),
        lambda: backend.snapshot(100001),
        lambda: backend.snapshot("abc"),
    ]
    for fn in calls:
        validation_error(fn)
    after = len(elevate_lines())
    assert before == after, "invalid input reached the wrapper: %d -> %d" % (before, after)


step("invalid GUI inputs are rejected before pkexec/CLI is invoked", test_invalid_inputs_do_not_invoke_wrapper, skip_if_broken=False)


# ------------------------------------------------------------------- work domain

def test_create_work_domain():
    row = backend.create_domain("work", OWNER, "none", "persistent")
    root = os.path.join(STATE, "domains", "work")
    workspace = os.path.join(WSROOT, "work")
    backend.validate_uuid(row["id"])
    assert row == {
        "name": "work",
        "root": root,
        "owner": OWNER,
        "network": "none",
        "persistence": "persistent",
        "id": row["id"],
    }, row
    assert os.path.isdir(root) and not os.path.islink(root)
    assert stat.S_IMODE(os.lstat(root).st_mode) == 0o711
    assert os.path.isdir(workspace) and stat.S_IMODE(os.lstat(workspace).st_mode) == 0o711
    policy = os.path.join(root, "policy")
    assert stat_is_root_0600(policy)
    with open(policy, "r", encoding="ascii") as handle:
        text = handle.read()
    assert text == "version=1\nowner=%s\nnetwork=none\npersistence=persistent\nscope=strict\n" % OWNER
    identity = os.path.join(root, ".copper-id")
    assert stat_is_root_0600(identity)
    assert os.path.getsize(identity) == 37
    with open(identity, "rb") as handle:
        assert handle.read() == (row["id"] + "\n").encode("ascii")
    for name in ("home", "inbox", "outbox", "tmp"):
        path = os.path.join(root, name)
        st = os.lstat(path)
        assert stat.S_ISDIR(st.st_mode) and not stat.S_ISLNK(st.st_mode)
        assert st.st_uid == OWNER_UID and st.st_gid == OWNER_GID, (name, st.st_uid, st.st_gid)
        assert stat.S_IMODE(st.st_mode) == 0o700, (name, oct(st.st_mode))
    placeholder = os.path.join(root, ".copper-lease")
    assert stat_is_root_0600(placeholder) is False
    pst = os.lstat(placeholder)
    assert stat.S_ISREG(pst.st_mode) and pst.st_uid == 0 and stat.S_IMODE(pst.st_mode) == 0o644

    shown = backend.show_domain("work")
    assert shown == {
        "name": "work",
        "root": root,
        "workspace": workspace,
        "owner": OWNER,
        "network": "none",
        "persistence": "persistent",
        "live_leases": "0",
        "id": row["id"],
    }, shown
    rows = backend.list_domains()
    assert len(rows) == 1 and rows[0] == row, rows
    CTX["work_id"] = row["id"]
    CTX["work_ready"] = True


step("backend create_domain creates a validated persistent domain and show/list reflect it", test_create_work_domain)


def test_set_network():
    work_id = CTX["work_id"]
    before_events = len(backend.show_ledger(1000))
    exc = backend_error(
        "command-failed",
        lambda: backend.set_network(
            "work", "local", domain_id="00000000-0000-0000-0000-000000000000"
        ),
    )
    assert "identity mismatch" in exc.message, exc.message
    assert backend.show_domain("work")["network"] == "none"
    assert len(backend.show_ledger(1000)) == before_events
    first = backend.set_network("work", "local", domain_id=work_id)
    assert first == {"name": "work", "network": "local", "result": "ok"}, first
    same = backend.set_network("work", "local", domain_id=work_id)
    assert same == {"name": "work", "network": "local", "result": "unchanged"}, same
    moved = backend.set_network("work", "internet", domain_id=work_id)
    assert moved == {"name": "work", "network": "internet", "result": "ok"}, moved
    back = backend.set_network("work", "local", domain_id=work_id)
    assert back == {"name": "work", "network": "local", "result": "ok"}, back
    shown = backend.show_domain("work")
    assert shown["network"] == "local" and shown["id"] == work_id
    with open(os.path.join(STATE, "domains", "work", "policy"), "r", encoding="ascii") as handle:
        policy = handle.read()
    assert "network=local\n" in policy


step("backend set_network updates policy and reports ok/unchanged", test_set_network, needs=("work_ready",))


# ------------------------------------------------------------------- snapshot

def helper_landlock():
    env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    proc = subprocess.run(
        [os.path.join(LIB, "copper-veil-exec"), "--check"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        timeout=10,
    )
    out = proc.stdout.decode("utf-8", "replace")
    abi = scopes = None
    for line in out.splitlines():
        if line.startswith("landlock_abi="):
            abi = line[len("landlock_abi="):]
        elif line.startswith("landlock_scopes="):
            scopes = line[len("landlock_scopes="):]
    return proc.returncode, abi, scopes


def check_snapshot_landlock(snap):
    rc, abi, scopes = helper_landlock()
    if rc == 0 and abi and abi.isdigit():
        assert snap["landlock"]["degraded"] is False, snap["landlock"]
        assert str(snap["landlock"]["abi"]) == abi, (snap["landlock"], abi)
        assert snap["landlock"]["scopes"] == scopes, (snap["landlock"], scopes)
    else:
        assert snap["landlock"]["degraded"] is True, snap["landlock"]
        assert snap["landlock"]["abi"] is None


def test_snapshot_reflects_state():
    snap = backend.snapshot(50)
    assert snap["version"] == 1 and snap["count"] == 50
    st = snap["status"]
    assert st["state_dir"] == STATE and st["run_dir"] == RUN
    assert st["workspace"] == WSROOT and st["lib"] == LIB
    assert st["domains"] == 1 and st["leases"] == 0, st
    assert st["ledger_events"] >= 4 and st["ledger_bytes"] > 0, st
    assert st["ledger_pending"] == 0, st
    pending_dir = os.path.join(STATE, "ledger", "pending")
    pst = os.lstat(pending_dir)
    assert stat.S_ISDIR(pst.st_mode) and pst.st_uid == 0 and pst.st_gid == 0
    assert stat.S_IMODE(pst.st_mode) == 0o700 and os.listdir(pending_dir) == []
    assert len(snap["domains"]) == 1 and snap["domains"][0]["name"] == "work"
    assert snap["domains"][0]["network"] == "local"
    assert snap["domains"][0]["id"] == CTX["work_id"]
    assert snap["leases"] == []
    assert len(snap["ledger"]) == min(50, st["ledger_events"])
    assert {r["event"] for r in snap["ledger"]} >= {"domain.create", "policy.modify"}
    check_snapshot_landlock(snap)
    limited = backend.snapshot(2)
    assert limited["count"] == 2
    assert len(limited["ledger"]) == min(2, limited["status"]["ledger_events"])
    assert limited["status"]["ledger_events"] == st["ledger_events"]
    CTX["initial_snapshot_events"] = st["ledger_events"]


step("snapshot validates and reports domains, ledger and real Landlock state", test_snapshot_reflects_state, needs=("work_ready",))


# ------------------------------------------------------------------- ephemeral domain

def test_create_ephemeral_domain():
    if not TMPFS_OK:
        raise Skip("tmpfs mount unavailable in this environment")
    row = backend.create_domain("ephem", OWNER, "none", "ephemeral")
    root = os.path.join(RUN, "domains", "ephem")
    backend.validate_uuid(row["id"])
    assert row["id"] != CTX["work_id"]
    assert row == {
        "name": "ephem",
        "root": root,
        "owner": OWNER,
        "network": "none",
        "persistence": "ephemeral",
        "id": row["id"],
    }, row
    assert os.path.ismount(root), "ephemeral domain root is not a mount point"
    assert stat_is_root_0600(os.path.join(root, "policy"))
    identity = os.path.join(root, ".copper-id")
    assert stat_is_root_0600(identity) and os.path.getsize(identity) == 37
    with open(identity, "rb") as handle:
        assert handle.read() == (row["id"] + "\n").encode("ascii")
    for name in ("home", "inbox", "outbox", "tmp"):
        pst = os.lstat(os.path.join(root, name))
        assert stat.S_ISDIR(pst.st_mode) and pst.st_uid == OWNER_UID and pst.st_gid == OWNER_GID
        assert stat.S_IMODE(pst.st_mode) == 0o700
    shown = backend.show_domain("ephem")
    assert shown["persistence"] == "ephemeral" and shown["root"] == root
    assert shown["workspace"] == os.path.join(WSROOT, "ephem")
    assert shown["id"] == row["id"]
    names = sorted(r["name"] for r in backend.list_domains())
    assert names == ["ephem", "work"], names
    CTX["ephem_root"] = root
    CTX["ephem_id"] = row["id"]
    CTX["ephem_ready"] = True


step("backend create_domain mounts an ephemeral tmpfs domain with validated layout", test_create_ephemeral_domain, needs=("work_ready",))


# ------------------------------------------------------------------- lease on work

def test_grant_work_lease():
    purpose = "VEILPURPOSE-unique-marker-123 review notes"
    lease = backend.grant_lease("work", purpose, "10m", True, domain_id=CTX["work_id"])
    lease_id = lease["id"]
    assert lease["domain"] == "work" and lease["network"] == "local"
    assert lease["persistence"] == "persistent" and lease["owner"] == OWNER
    assert lease["state"] == "issued" and lease["reusable"] == "yes"
    assert lease["expires_at"].isdigit()
    CTX["work_lease"] = lease
    rows = backend.list_leases()
    assert len(rows) == 1 and rows[0]["id"] == lease_id and rows[0]["state"] == "issued"
    assert rows[0]["network"] == "local" and rows[0]["reusable"] == "yes"
    shown = backend.show_lease(lease_id)
    now = int(time.time())
    issued = int(shown["issued_at"])
    expires = int(shown["expires_at"])
    assert shown["id"] == lease_id and shown["domain"] == "work"
    assert shown["purpose"] == purpose
    assert shown["network"] == "local" and shown["persistence"] == "persistent"
    assert shown["owner"] == OWNER and shown["uid"] == str(OWNER_UID) and shown["gid"] == str(OWNER_GID)
    assert shown["state"] == "issued" and shown["reusable"] == "yes"
    assert shown["claimed_at"] == "-" and shown["unit"] == "-"
    assert shown["gate"] == os.path.join(RUN, "leases", lease_id + ".gate")
    assert expires - issued == 600 and abs(issued - now) <= 120, (issued, expires, now)
    gate = shown["gate"]
    with open(gate, "r", encoding="ascii") as handle:
        assert handle.read() == "active %s %d\n" % (lease_id, expires)
    gst = os.lstat(gate)
    assert stat.S_ISREG(gst.st_mode) and gst.st_uid == 0 and gst.st_gid == 0
    assert stat.S_IMODE(gst.st_mode) == 0o644
    lease_file = os.path.join(RUN, "leases", lease_id)
    assert stat_is_root_0600(lease_file)
    with open(lease_file, "r", encoding="ascii") as handle:
        lease_text = handle.read()
    assert "purpose=%s\n" % purpose in lease_text
    assert len(lease_text.splitlines()) == 15
    assert backend.show_domain("work")["live_leases"] == "1"
    exc = backend_error("command-failed", lambda: backend.set_network("work", "none"))
    assert "live lease" in exc.message, exc.message
    assert backend.show_domain("work")["network"] == "local"
    assert backend.lease_run_hint(lease_id) == (
        "sudo /usr/bin/copper-veil lease run %s -- <program> [args...]" % lease_id
    )


step("backend grant_lease/list_leases/show_lease reflect issued lease and live-lease lock", test_grant_work_lease, needs=("work_ready",))


# ------------------------------------------------------------------- handoff

def test_handoff_copy():
    if not CTX.get("ephem_ready"):
        raise Skip("ephemeral destination unavailable (tmpfs mount)")
    data = b"hello copper veil\n\x00\xff\x10binary-tail\n"
    src = os.path.join(STATE, "domains", "work", "outbox", "note.bin")
    with open(src, "wb") as handle:
        handle.write(data)
    os.chown(src, OWNER_UID, OWNER_GID)
    os.chmod(src, 0o600)
    digest = hashlib.sha256(data).hexdigest()
    row = backend.handoff(
        "work", "ephem", "note.bin",
        source_id=CTX["work_id"], destination_id=CTX["ephem_id"],
    )
    assert row == {
        "name": "note.bin",
        "from": "work",
        "to": "ephem",
        "size": str(len(data)),
        "sha256": digest,
    }, row
    assert os.listdir(os.path.join(STATE, "ledger", "pending")) == []
    dest = os.path.join(CTX["ephem_root"], "inbox", "note.bin")
    dst = os.lstat(dest)
    assert stat.S_ISREG(dst.st_mode) and not stat.S_ISLNK(dst.st_mode)
    assert dst.st_uid == OWNER_UID and dst.st_gid == OWNER_GID
    assert stat.S_IMODE(dst.st_mode) == 0o600
    with open(dest, "rb") as handle:
        assert handle.read() == data
    with open(src, "rb") as handle:
        assert handle.read() == data
    CTX["handoff_sha"] = digest
    CTX["handoff_size"] = len(data)


step("backend handoff copies raw bytes with ownership and hash verification", test_handoff_copy, needs=("work_ready",))


def test_handoff_denies():
    if not CTX.get("ephem_ready"):
        raise Skip("ephemeral destination unavailable (tmpfs mount)")
    dest = os.path.join(CTX["ephem_root"], "inbox", "note.bin")
    with open(dest, "rb") as handle:
        before = handle.read()
    count = len(elevate_lines())
    exc = backend_error(
        "command-failed",
        lambda: backend.handoff(
            "work", "ephem", "note.bin",
            source_id=CTX["work_id"], destination_id=CTX["ephem_id"],
        ),
    )
    assert "status 6" in exc.message, exc.message
    assert len(elevate_lines()) == count + 1, "collision refusal must still reach the CLI"
    with open(dest, "rb") as handle:
        assert handle.read() == before
    exc = backend_error(
        "command-failed",
        lambda: backend.handoff(
            "work", "ephem", "missing.bin",
            source_id=CTX["work_id"], destination_id=CTX["ephem_id"],
        ),
    )
    assert "status 5" in exc.message, exc.message
    assert not os.path.lexists(os.path.join(CTX["ephem_root"], "inbox", "missing.bin"))
    assert os.listdir(os.path.join(STATE, "ledger", "pending")) == []


step("backend handoff surfaces CLI refusals for collisions and missing files", test_handoff_denies, needs=("work_ready",))


# ------------------------------------------------------------------- ephemeral lease + vanish

def test_ephemeral_lease_and_vanish():
    if not CTX.get("ephem_ready"):
        raise Skip("ephemeral destination unavailable (tmpfs mount)")
    lease = backend.grant_lease("ephem", "ephemeral lease", "5m", False, domain_id=CTX["ephem_id"])
    lease_id = lease["id"]
    assert lease["domain"] == "ephem" and lease["state"] == "issued"
    assert lease["network"] == "none" and lease["persistence"] == "ephemeral"
    assert lease["reusable"] == "no"
    root = CTX["ephem_root"]
    exc = backend_error(
        "command-failed",
        lambda: backend.vanish_domain("ephem", domain_id=CTX["ephem_id"]),
    )
    assert "live lease" in exc.message, exc.message
    assert os.path.ismount(root) and os.path.isdir(root)
    revoked = backend.revoke_lease(lease_id)
    assert revoked == {"id": lease_id, "domain": "ephem", "state": "revoked"}, revoked
    shown = backend.show_lease(lease_id)
    assert shown["state"] == "revoked" and shown["claimed_at"] == "-" and shown["unit"] == "-"
    assert shown["reusable"] == "no" and shown["purpose"] == "ephemeral lease"
    with open(shown["gate"], "r", encoding="ascii") as handle:
        assert handle.read() == "revoked\n"
    vanished = backend.vanish_domain("ephem", domain_id=CTX["ephem_id"])
    assert vanished == {"name": "ephem", "persistence": "ephemeral"}, vanished
    assert not os.path.lexists(root), "ephemeral root survived vanish"
    assert not os.path.isdir(root) and not os.path.ismount(root)
    assert not os.path.lexists(os.path.join(WSROOT, "ephem"))
    assert os.listdir(os.path.join(STATE, "ledger", "pending")) == []
    names = [r["name"] for r in backend.list_domains()]
    assert names == ["work"], names
    states = {row["id"]: row["state"] for row in backend.list_leases()}
    assert states.get(lease_id) == "revoked", states
    CTX["ephem_lease"] = lease_id


step("ephemeral lease blocks vanish, revoke settles gate, vanish unmounts and removes domain", test_ephemeral_lease_and_vanish, needs=("work_ready",))


# ------------------------------------------------------------------- settle work and destroy

def test_revoke_and_destroy_work():
    lease = CTX["work_lease"]
    lease_id = lease["id"]
    revoked = backend.revoke_lease(lease_id)
    assert revoked == {"id": lease_id, "domain": "work", "state": "revoked"}, revoked
    again = backend.revoke_lease(lease_id)
    assert again == revoked, "revoking a terminal lease must be idempotent"
    shown = backend.show_lease(lease_id)
    assert shown["state"] == "revoked" and shown["claimed_at"] == "-" and shown["unit"] == "-"
    assert shown["reusable"] == "yes"
    with open(shown["gate"], "r", encoding="ascii") as handle:
        assert handle.read() == "revoked\n"
    assert backend.show_domain("work")["live_leases"] == "0"
    exc = backend_error(
        "command-failed",
        lambda: backend.destroy_domain(
            "work", domain_id="00000000-0000-0000-0000-000000000000"
        ),
    )
    assert "identity mismatch" in exc.message, exc.message
    assert os.path.isdir(os.path.join(STATE, "domains", "work"))
    assert os.path.isdir(os.path.join(WSROOT, "work"))
    destroyed = backend.destroy_domain("work", domain_id=CTX["work_id"])
    assert destroyed == {"name": "work", "persistence": "persistent"}, destroyed
    assert not os.path.lexists(os.path.join(STATE, "domains", "work"))
    assert not os.path.lexists(os.path.join(WSROOT, "work"))
    assert os.listdir(os.path.join(STATE, "ledger", "pending")) == []
    assert backend.list_domains() == []


step("revoking settled lease is idempotent and destroy removes persistent domain", test_revoke_and_destroy_work, needs=("work_ready",))


# ------------------------------------------------------------------- ledger and rotation

def test_ledger_events_and_no_secrets():
    rows = backend.show_ledger(1000)
    events = [row["event"] for row in rows]
    required = ["domain.create", "policy.modify", "lease.grant", "lease.revoke",
                "domain.destroy"]
    if CTX.get("ephem_ready"):
        required.extend(["handoff.copy", "handoff.deny", "domain.vanish"])
    for needed_event in required:
        assert needed_event in events, (needed_event, events)
    assert events[0] == "domain.create" and events[-1] == "domain.destroy", events
    copies = [row for row in rows if row["event"] == "handoff.copy"]
    denies = [row for row in rows if row["event"] == "handoff.deny"]
    if CTX.get("ephem_ready"):
        assert len(copies) == 1, copies
        c = copies[0]
        assert c["domain"] == "ephem" and c["name"] == "note.bin"
        assert c["size"] == str(CTX.get("handoff_size", 0))
        assert c["result"] == "ok" and c["detail"] == "from=work"
        if "handoff_sha" in CTX:
            assert c["sha256"] == CTX["handoff_sha"]
        assert len(denies) == 2, denies
        assert [d["detail"] for d in denies] == ["reason=6", "reason=5"], denies
        assert [d["name"] for d in denies] == ["note.bin", "missing.bin"], denies
        for d in denies:
            assert d["result"] == "denied"
            assert d["size"] == "-" and d["sha256"] == "-" and d["domain"] == "ephem"
    else:
        assert copies == [] and denies == [], "ephemeral rows present without tmpfs"
    for row in rows:
        if row["event"] not in ("handoff.copy", "handoff.deny"):
            assert row["name"] == "-" and row["size"] == "-" and row["sha256"] == "-"
        assert row["network"] in ("none", "local", "internet")
        assert row["persistence"] in ("persistent", "ephemeral")
    pending_dir = os.path.join(STATE, "ledger", "pending")
    assert os.listdir(pending_dir) == []
    reconciled = backend.reconcile_ledger()
    assert reconciled == {
        "pending": 0, "committed": 0, "uncommitted": 0,
        "unverifiable": 0, "appended": 0, "duplicate": 0,
    }, reconciled
    assert os.listdir(pending_dir) == []
    ledger_path = os.path.join(STATE, "ledger", "events.log")
    with open(ledger_path, "rb") as handle:
        raw = handle.read()
    assert b"VEILPURPOSE-unique-marker-123" not in raw, "lease purpose leaked into ledger"
    assert b"hello copper veil" not in raw, "file contents leaked into ledger"
    assert b"sudo" not in raw and b"lease run" not in raw.lower(), "run hint leaked into ledger"
    with open(ledger_path, "r", encoding="ascii") as handle:
        lines = handle.read().splitlines()
    assert len(lines) == len(rows) and all(line.count("\t") == 10 for line in lines)


step("ledger records lifecycle/handoff/deny rows without purpose or file contents", test_ledger_events_and_no_secrets)


def test_rotate_ledger():
    ledger_path = os.path.join(STATE, "ledger", "events.log")
    before_events = len(backend.show_ledger(1000))
    before_size = os.path.getsize(ledger_path)
    assert before_events > 0 and before_size > 0
    res = backend.rotate_ledger()
    assert res == {"rotated": True, "message": "ledger rotated"}, res
    archive = ledger_path + ".1"
    assert stat_is_root_0600(archive)
    assert os.path.getsize(archive) == before_size
    assert os.path.getsize(ledger_path) == 0 and stat_is_root_0600(ledger_path)
    assert backend.show_ledger(10) == []
    snap = backend.snapshot(50)
    assert snap["status"]["ledger_events"] == 0 and snap["status"]["ledger_bytes"] == 0
    assert snap["status"]["ledger_pending"] == 0
    assert snap["ledger"] == [] and snap["status"]["domains"] == 0
    expected_leases = 2 if CTX.get("ephem_ready") else 1
    assert snap["status"]["leases"] == expected_leases and len(snap["leases"]) == expected_leases
    assert sorted(r["state"] for r in snap["leases"]) == ["revoked"] * expected_leases
    check_snapshot_landlock(snap)
    again = backend.rotate_ledger()
    assert again == {"rotated": False, "message": "ledger is empty; nothing rotated"}, again
    assert not os.path.lexists(ledger_path + ".2"), "empty rotate must not create an archive"


step("ledger rotate archives rows and reports an empty ledger afterwards", test_rotate_ledger)


def test_clear_ledger():
    ledger_path = os.path.join(STATE, "ledger", "events.log")
    archive = ledger_path + ".1"
    assert os.path.exists(archive), "archive missing before clear test"
    res = backend.clear_ledger()
    assert res == {"message": "ledger cleared"}, res
    assert not os.path.lexists(archive), "clear left an archive behind"
    for index in (2, 3, 4, 5):
        assert not os.path.lexists(ledger_path + ".%d" % index)
    assert stat_is_root_0600(ledger_path)
    assert os.path.getsize(ledger_path) == 0
    assert backend.show_ledger(10) == []
    snap = backend.snapshot(50)
    expected_leases = 2 if CTX.get("ephem_ready") else 1
    assert snap["status"]["domains"] == 0 and snap["status"]["leases"] == expected_leases
    assert snap["status"]["ledger_events"] == 0 and snap["ledger"] == []
    assert snap["status"]["ledger_pending"] == 0
    assert os.listdir(os.path.join(STATE, "ledger", "pending")) == []
    assert len(snap["leases"]) == expected_leases


step("ledger clear removes active log and archives and recreates an empty 0600 log", test_clear_ledger)


def test_snapshot_refuses_corrupt_state():
    row = backend.create_domain("probe", OWNER, "none", "persistent")
    assert row["name"] == "probe"
    policy = os.path.join(STATE, "domains", "probe", "policy")
    os.chmod(policy, 0o644)
    try:
        exc = backend_error("command-failed", lambda: backend.snapshot(50))
        assert exc.message, "snapshot failure must be reported"
        assert "policy" in exc.message or "mode" in exc.message, exc.message
    finally:
        os.chmod(policy, 0o600)
    snap = backend.snapshot(50)
    assert snap["status"]["domains"] == 1 and snap["domains"][0]["name"] == "probe"
    destroyed = backend.destroy_domain("probe")
    assert destroyed == {"name": "probe", "persistence": "persistent"}
    assert backend.list_domains() == []
    backend.clear_ledger()


step("snapshot fails closed on corrupted policy and recovers after repair", test_snapshot_refuses_corrupt_state)


def test_elevate_log_and_wrapper():
    lines = elevate_lines()
    assert lines, "fake elevate wrapper was never invoked"
    for line in lines:
        assert line.startswith(CLI + " "), "unexpected wrapper argv: %r" % line
    for line in lines:
        tokens = line.split(" ")
        assert tokens[0] == CLI
        assert tokens[1] in (
            "create", "list", "show", "set-network", "destroy", "vanish",
            "lease", "handoff", "ledger", "snapshot", "status",
        ), "unexpected CLI command: %r" % (tokens[:2],)
    joined = "\n".join(lines)
    assert "sudo" not in joined and "lease run" not in joined
    assert any(line.startswith(CLI + " ledger reconcile") for line in lines), "ledger reconcile not exercised"
    assert any(" --id " in line for line in lines), "identity --id not exercised"
    assert any(" --from-id " in line for line in lines), "handoff --from-id not exercised"
    assert any(" --to-id " in line for line in lines), "handoff --to-id not exercised"
    # The last backend call was clear_ledger() after the corrupt-policy test.
    assert lines[-1].startswith(CLI + " ledger clear --yes"), lines[-1][:160]


step("fake elevate wrapper only ever received fixed CLI argv from the backend", test_elevate_log_and_wrapper)

VEIL_UI_INTEGRATION_PY
            INT_RESULTS="$CAP/integration.tsv"
            : > "$INT_RESULTS"
            "$PY" -I -B "$CAP/test_integration.py" "$INT_RESULTS" "$UI_DIR" \
                "$INT_WRAP" "$CLI" "$INT_STATE" "$INT_RUN" "$INT_WS" "$INT_LIB" \
                "$INT_LOG" "$TMPFS_OK" >"$OUT" 2>"$ERR"
            _rc=$?
            _n=0
            while IFS=$'\t' read -r _status _name _detail; do
                [ -n "$_status" ] || continue
                _n=$((_n + 1))
                case "$_status" in
                    ok)   ok "$_name" ;;
                    fail) bad "$_name" "${_detail:-failed}" ;;
                    skip) skipn "$_name" "${_detail:-skipped}" ;;
                    *)    bad "integration result row" "unexpected status: $_status" ;;
                esac
            done < "$INT_RESULTS"
            if [ "$_rc" -ne 0 ]; then
                bad "root CLI integration suite exited cleanly" "rc=$_rc $(head -c 200 "$ERR" | tr '\n' '|')"
            elif [ "$_n" -ne 16 ]; then
                bad "root CLI integration suite completed all 16 steps" "got $_n result rows"
            fi
            if command -v awk >/dev/null 2>&1 && [ -r /proc/self/mountinfo ]; then
                for _mp in $(awk -v b="$INT_BASE/" 'index($5,b)==1{print $5}' /proc/self/mountinfo | sort -r); do
                    umount "$_mp" 2>/dev/null || true
                done
            fi
            rm -rf -- "$INT_BASE" 2>/dev/null || true
            INT_BASE=
        fi
    fi
fi

# ------------------------------------------------------- application discovery
echo
echo "=== application discovery and executable validation ==="
if [ -z "$PY" ]; then
    skipn "Copper Veil application discovery tests" "python3 not installed"
elif "$PY" -I -B "$REPO/tests/veil-applications-test.py" >"$OUT" 2>"$ERR"; then
    ok "Copper Veil application discovery, desktop parsing and executable validation"
else
    bad "Copper Veil application discovery, desktop parsing and executable validation" "$(tail -n 12 "$ERR" | tr '\n' '|')"
fi

# -------------------------------------------------------- optional GTK 3 smoke
echo
echo "=== optional GTK 3 view smoke tests (broadwayd headless display when available) ==="
if [ -z "$PY" ]; then
    skipn "GTK 3 view smoke tests" "python3 not installed"
else
    SMOKE_IMPORT='import gi; gi.require_version("Gtk", "3.0"); from gi.repository import Gtk'
    SMOKE_DISPLAY_CHECK='import gi; gi.require_version("Gtk", "3.0"); from gi.repository import Gdk; raise SystemExit(0 if Gdk.Display.get_default() is not None else 1)'
    SMOKE_MODE=plain
    BD_DISPLAY=
    if "$PY" -I -B -c "$SMOKE_IMPORT" >"$OUT" 2>"$ERR"; then
        if "$PY" -I -B -c "$SMOKE_DISPLAY_CHECK" >/dev/null 2>&1; then
            SMOKE_MODE=current
        elif command -v broadwayd >/dev/null 2>&1; then
            BD_NUM=$(( ($$ % 250) + 40 ))
            BD_DISPLAY=":$BD_NUM"
            broadwayd "$BD_DISPLAY" >"$CAP/broadwayd.log" 2>&1 &
            BD_PID=$!
            for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
                if env -u DISPLAY -u WAYLAND_DISPLAY GDK_BACKEND=broadway BROADWAY_DISPLAY="$BD_DISPLAY" \
                        "$PY" -I -B -c "$SMOKE_DISPLAY_CHECK" >/dev/null 2>&1; then
                    SMOKE_MODE=broadway
                    break
                fi
                sleep 0.1
            done
            if [ "$SMOKE_MODE" != broadway ]; then
                kill "$BD_PID" 2>/dev/null || true
                wait "$BD_PID" 2>/dev/null || true
                BD_PID=
            fi
        fi
    fi
    cat > "$CAP/test_smoke.py" <<'VEIL_UI_SMOKE_PY'

# Headless GTK smoke tests for iso/veil/ui/view.py.
# Results: argv[1] TSV status<TAB>name<TAB>reason. UI dir: argv[2].
# Mode: argv[3] in plain, current or broadway.
# If Gtk-3.0 typelib or a usable display is unavailable every check is an
# explicit skip; no skip is reported as passing.  Import errors in backend or
# view are real failures and are never converted into skips.

import os
import sys

RESULTS_PATH = sys.argv[1]
UI_DIR = sys.argv[2]
SMOKE_MODE = sys.argv[3] if len(sys.argv) > 3 else "plain"
if SMOKE_MODE not in ("plain", "current", "broadway"):
    raise SystemExit("unknown smoke mode: %r" % (SMOKE_MODE,))

CHECKS = (
    "view App starts with seven tabs and all actions disabled",
    "view refresh success populates overview, domains, leases and ledger",
    "view available Landlock shows ACTIVE banner and enables actions",
    "view degraded Landlock shows DEGRADED banner and refusal text",
    "view refresh error clears state and shows UNAVAILABLE with actions disabled",
    "view domain confirmation gates destroy and ephemeral-only vanish",
    "view issued lease shows read-only run hint; settled lease hides it",
    "view handoff requires explicit raw-copy acknowledgement",
    "view ledger CLEAR confirmation gates clear while rotate needs loaded state",
    "view guarded and unavailable callbacks never invoke backend or spawn work",
    "view stale refresh results are ignored by generation check",
    "view reconcile action formats counts and stays gated by loaded state",
    "view detail actions skip refresh and mutations pass selected domain ids",
)


def write_row(status, name, detail=""):
    text = str(detail)
    for ch in ("\t", "\r", "\n"):
        text = text.replace(ch, " ")
    text = text[:400]
    with open(RESULTS_PATH, "a", encoding="ascii") as handle:
        if detail:
            handle.write("%s\t%s\t%s\n" % (status, name, text))
        else:
            handle.write("%s\t%s\n" % (status, name))


def skip_all(reason):
    for name in CHECKS:
        write_row("skip", name, reason)


# Make the sibling backend importable before view.py is loaded.
if UI_DIR not in sys.path:
    sys.path.insert(0, UI_DIR)

try:
    import gi

    gi.require_version("Gtk", "3.0")
    from gi.repository import Gtk
except Exception as exc:  # noqa: BLE001 - genuinely missing GTK bindings
    skip_all("GTK 3 Python bindings unavailable: %s: %s" % (type(exc).__name__, exc))
    sys.exit(0)

# A broken backend or view module is a product failure, not an environment
# skip; import both outside the binding guard so exceptions fail the suite.
import backend
import view

if Gtk.get_major_version() != 3:
    skip_all("GTK major version is not 3")
    sys.exit(0)

if SMOKE_MODE == "plain":
    skip_all("no usable GTK 3 display selected for headless smoke tests (plain mode)")
    sys.exit(0)

try:
    from gi.repository import Gdk

    display_ok = Gdk.Display.get_default() is not None
except Exception:  # noqa: BLE001
    display_ok = False
if not display_ok:
    skip_all("no usable display for GTK 3 in %s mode" % SMOKE_MODE)
    sys.exit(0)

UUID1 = "11111111-2222-3333-4444-555555555555"
UUID2 = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
UUID_WORK = "33333333-3333-3333-3333-333333333333"
UUID_SCRATCH = "44444444-4444-4444-4444-444444444444"
APP_BUTTONS = (
    "domain_create_button",
    "domain_show_button",
    "domain_setnet_button",
    "domain_destroy_button",
    "domain_vanish_button",
    "lease_grant_button",
    "lease_show_button",
    "lease_revoke_button",
    "handoff_copy_button",
    "ledger_rotate_button",
    "ledger_reconcile_button",
    "ledger_clear_button",
)


def make_snapshot(degraded=False):
    status = {
        "state_dir": "/var/lib/copper/veil",
        "run_dir": "/run/copper/veil",
        "workspace": "/run/copper-veil",
        "lib": "/usr/lib/copper/veil",
        "domains": 2,
        "leases": 2,
        "ledger_bytes": 1234,
        "ledger_events": 2,
        "ledger_pending": 1,
    }
    if degraded:
        landlock = {"degraded": True, "abi": None, "scopes": "unavailable"}
    else:
        landlock = {
            "degraded": False,
            "abi": 7,
            "scopes": "abstract-unix-socket,signal",
        }
    domains = [
        {
            "name": "work",
            "root": "/var/lib/copper/veil/domains/work",
            "owner": "alice",
            "network": "local",
            "persistence": "persistent",
            "id": UUID_WORK,
        },
        {
            "name": "scratch",
            "root": "/run/copper/veil/domains/scratch",
            "owner": "alice",
            "network": "none",
            "persistence": "ephemeral",
            "id": UUID_SCRATCH,
        },
    ]
    leases = [
        {
            "id": UUID1,
            "domain": "work",
            "state": "issued",
            "network": "local",
            "persistence": "persistent",
            "owner": "alice",
            "reusable": "yes",
            "expires_at": "1900000600",
        },
        {
            "id": UUID2,
            "domain": "scratch",
            "state": "revoked",
            "network": "none",
            "persistence": "ephemeral",
            "owner": "alice",
            "reusable": "no",
            "expires_at": "1900000100",
        },
    ]
    ledger = [
        {
            "timestamp": "1900000000",
            "event": "domain.create",
            "domain": "work",
            "lease": "-",
            "network": "local",
            "persistence": "persistent",
            "name": "-",
            "size": "-",
            "sha256": "-",
            "result": "ok",
            "detail": "owner=alice",
        },
        {
            "timestamp": "1900000001",
            "event": "lease.grant",
            "domain": "work",
            "lease": UUID1,
            "network": "local",
            "persistence": "persistent",
            "name": "-",
            "size": "-",
            "sha256": "-",
            "result": "ok",
            "detail": "duration=600 reusable=yes",
        },
    ]
    return {
        "version": 1,
        "count": 50,
        "status": status,
        "landlock": landlock,
        "domains": domains,
        "leases": leases,
        "ledger": ledger,
    }


def all_actions_insensitive(app):
    for name in APP_BUTTONS:
        button = getattr(app, name)
        if button.get_sensitive():
            raise AssertionError("%s is sensitive when it must be disabled" % name)


def select_row(tree_view, store, row_index):
    it = store.get_iter_first()
    for _ in range(row_index):
        it = store.iter_next(it)
    if it is None:
        raise AssertionError("missing row %d" % row_index)
    tree_view.get_selection().select_iter(it)


class Recorder:
    def __init__(self, exc=None):
        self.calls = []
        self.exc = exc

    def __call__(self, *args, **kwargs):
        self.calls.append(args)
        if self.exc is not None:
            raise self.exc
        return None


def run_smoke():
    app = view.App()
    try:
        tests = [
            (CHECKS[0], lambda: test_initial(app)),
            (CHECKS[1], lambda: test_refresh_active(app)),
            (CHECKS[2], lambda: test_active(app)),
            (CHECKS[3], lambda: test_degraded(app)),
            (CHECKS[4], lambda: test_error(app)),
            (CHECKS[5], lambda: test_domain_confirm(app)),
            (CHECKS[6], lambda: test_lease_hint(app)),
            (CHECKS[7], lambda: test_handoff_ack(app)),
            (CHECKS[8], lambda: test_ledger_confirm(app)),
            (CHECKS[9], lambda: test_guards(app)),
            (CHECKS[10], lambda: test_stale(app)),
            (CHECKS[11], lambda: test_reconcile_action(app)),
            (CHECKS[12], lambda: test_detail_and_identity_args(app)),
        ]
        for name, fn in tests:
            try:
                fn()
            except Exception as exc:  # noqa: BLE001
                write_row("fail", name, "%s: %s" % (type(exc).__name__, exc))
            else:
                write_row("ok", name)
    finally:
        app.window.hide()


def test_initial(app):
    assert app.notebook.get_n_pages() == 7
    tabs = [
        app.notebook.get_tab_label_text(app.notebook.get_nth_page(i))
        for i in range(7)
    ]
    assert tabs == [
        "Overview",
        "Applications",
        "Domains",
        "Leases",
        "Handoff",
        "Ledger",
        "Diagnostics / Help",
    ], tabs
    assert app.state is None
    assert app.banner_label.get_text().startswith("NOT LOADED")
    all_actions_insensitive(app)
    assert app.refresh_button.get_sensitive()
    assert app.ledger_refresh_button.get_sensitive()
    assert app.domain_store.get_n_columns() == 6
    assert app.lease_store.get_n_columns() == 8
    assert app.ledger_store.get_n_columns() == 11
    assert app.rows_spin.get_value() == float(view.ROWS_DEFAULT)


def load_ok(app, snap):
    app.generation = 3
    app._finish_refresh(3, ("ok", snap))


def test_refresh_active(app):
    snap = make_snapshot(degraded=False)
    load_ok(app, snap)
    assert app.state is snap and app.busy is False
    store = app.domain_store
    rows = [list(row) for row in store]
    assert rows == [
        ["work", "alice", "local", "persistent", "/var/lib/copper/veil/domains/work", UUID_WORK],
        ["scratch", "alice", "none", "ephemeral", "/run/copper/veil/domains/scratch", UUID_SCRATCH],
    ], rows
    assert app.domain_ids == {"work": UUID_WORK, "scratch": UUID_SCRATCH}
    lrows = [list(row) for row in app.lease_store]
    assert len(lrows) == 2 and lrows[0][0] == UUID1 and lrows[1][2] == "revoked", lrows
    grows = [list(row) for row in app.ledger_store]
    assert len(grows) == 2 and grows[0][1] == "domain.create" and grows[1][3] == UUID1, grows
    assert app.overview_values["domains"].get_text() == "2"
    assert app.overview_values["leases"].get_text() == "2"
    assert app.overview_values["ledger_events"].get_text() == "2"
    assert app.overview_values["ledger_pending"].get_text() == "1"
    assert app.status_label.get_text() == (
        "State loaded: 2 domain(s), 2 lease(s), Landlock ABI 7."
    ), app.status_label.get_text()


def test_active(app):
    snap = make_snapshot(degraded=False)
    load_ok(app, snap)
    banner = app.banner_label.get_text()
    assert "ACTIVE" in banner and "Landlock ABI 7" in banner, banner
    assert "abstract-unix-socket,signal" in banner
    assert app.window.get_title() == view.APP_TITLE
    assert app.overview_values["landlock"].get_text().startswith("ABI 7")
    for name in (
        "domain_create_button",
        "lease_grant_button",
        "ledger_rotate_button",
        "ledger_reconcile_button",
        "refresh_button",
    ):
        assert getattr(app, name).get_sensitive(), name
    for name in (
        "domain_show_button",
        "domain_setnet_button",
        "domain_destroy_button",
        "domain_vanish_button",
        "lease_show_button",
        "lease_revoke_button",
        "handoff_copy_button",
        "ledger_clear_button",
    ):
        assert not getattr(app, name).get_sensitive(), name


def test_degraded(app):
    snap = make_snapshot(degraded=True)
    load_ok(app, snap)
    banner = app.banner_label.get_text()
    assert "DEGRADED" in banner, banner
    assert "Landlock is unavailable" in banner and "refused" in banner, banner
    assert app.window.get_title() == view.APP_TITLE + " (degraded)"
    assert app.overview_values["landlock"].get_text().startswith("unavailable")
    assert "degraded Landlock" in app.status_label.get_text()
    assert "refused" in app.status_label.get_text()
    assert len(list(app.domain_store)) == 2


def test_error(app):
    assert app.state is not None and len(list(app.lease_store)) == 2
    app.generation = 4
    app._finish_refresh(4, ("error", "command-failed", "boom"))
    assert app.state is None and app.busy is False
    banner = app.banner_label.get_text()
    assert "UNAVAILABLE" in banner and "command-failed: boom" in banner, banner
    assert app.window.get_title() == view.APP_TITLE + " (state unavailable)"
    for key, label in app.overview_values.items():
        assert label.get_text() == "-", (key, label.get_text())
    assert len(list(app.domain_store)) == 0
    assert len(list(app.lease_store)) == 0
    assert len(list(app.ledger_store)) == 0
    assert app.lease_domain_combo.get_active_text() is None
    assert app.handoff_from_combo.get_active_text() is None
    assert app.handoff_to_combo.get_active_text() is None
    assert "State unavailable: command-failed: boom" in app.status_label.get_text()
    all_actions_insensitive(app)
    assert app.refresh_button.get_sensitive()
    assert app.ledger_refresh_button.get_sensitive()


def test_domain_confirm(app):
    load_ok(app, make_snapshot(degraded=False))
    select_row(app.domain_view, app.domain_store, 0)
    assert app.selected_domain == "work"
    assert app.selected_domain_id == UUID_WORK
    assert app.selected_domain_persistence == "persistent"
    assert "Selected domain: work" in app.domain_selected_label.get_text()
    assert ("id " + UUID_WORK) in app.domain_selected_label.get_text()
    assert app.domain_show_button.get_sensitive()
    assert app.domain_setnet_button.get_sensitive()
    assert not app.domain_destroy_button.get_sensitive()
    assert not app.domain_vanish_button.get_sensitive()
    app.domain_confirm_entry.set_text("work")
    assert app.domain_destroy_button.get_sensitive()
    assert not app.domain_vanish_button.get_sensitive(), "persistent domain must not vanish"
    select_row(app.domain_view, app.domain_store, 1)
    assert app.selected_domain == "scratch"
    assert app.selected_domain_id == UUID_SCRATCH
    assert app.selected_domain_persistence == "ephemeral"
    assert not app.domain_destroy_button.get_sensitive()
    assert not app.domain_vanish_button.get_sensitive()
    app.domain_confirm_entry.set_text("scratch")
    assert app.domain_destroy_button.get_sensitive()
    assert app.domain_vanish_button.get_sensitive()
    app.domain_confirm_entry.set_text("scr")
    assert not app.domain_destroy_button.get_sensitive()
    assert not app.domain_vanish_button.get_sensitive()
    app.domain_confirm_entry.set_text("")


def test_lease_hint(app):
    load_ok(app, make_snapshot(degraded=False))
    assert not app.lease_run_entry.get_editable()
    assert app.lease_run_entry.get_text() == ""
    select_row(app.lease_view, app.lease_store, 0)
    assert app.selected_lease == UUID1 and app.selected_lease_state == "issued"
    assert app.lease_run_entry.get_text() == backend.lease_run_hint(UUID1)
    assert app.lease_run_entry.get_text() == (
        "sudo /usr/bin/copper-veil lease run %s -- <program> [args...]" % UUID1
    )
    assert not app.lease_run_entry.get_editable()
    assert "root terminal" in app.lease_hint_label.get_text()
    assert app.lease_show_button.get_sensitive()
    assert app.lease_revoke_button.get_sensitive()
    select_row(app.lease_view, app.lease_store, 1)
    assert app.selected_lease == UUID2 and app.selected_lease_state == "revoked"
    assert app.lease_run_entry.get_text() == ""
    assert not app.lease_run_entry.get_editable()
    assert "no run hint" in app.lease_hint_label.get_text()
    assert app.lease_show_button.get_sensitive()
    assert app.lease_revoke_button.get_sensitive()


def test_handoff_ack(app):
    load_ok(app, make_snapshot(degraded=False))
    app.handoff_confirm.set_active(False)
    assert not app.handoff_copy_button.get_sensitive()
    app.handoff_confirm.set_active(True)
    assert app.handoff_copy_button.get_sensitive()
    app.handoff_confirm.set_active(False)
    assert not app.handoff_copy_button.get_sensitive()


def test_ledger_confirm(app):
    load_ok(app, make_snapshot(degraded=False))
    assert app.ledger_rotate_button.get_sensitive()
    assert app.ledger_reconcile_button.get_sensitive()
    assert not app.ledger_clear_button.get_sensitive()
    app.ledger_clear_entry.set_text("clear")
    assert not app.ledger_clear_button.get_sensitive()
    app.ledger_clear_entry.set_text("CLEAR")
    assert app.ledger_clear_button.get_sensitive()
    app.ledger_clear_entry.set_text("CLEAR ")
    assert not app.ledger_clear_button.get_sensitive()
    app.ledger_clear_entry.set_text("")
    load_ok(app, make_snapshot(degraded=True))
    assert app.ledger_rotate_button.get_sensitive()
    assert app.ledger_reconcile_button.get_sensitive()
    assert app.state is not None


def test_guards(app):
    load_ok(app, make_snapshot(degraded=False))
    saved_run_action = app.run_action
    recorder = Recorder()
    app.run_action = recorder
    try:
        # Wrong or empty confirmations and missing selections never call run_action.
        app.domain_confirm_entry.set_text("")
        select_row(app.domain_view, app.domain_store, 0)
        app._on_destroy_domain()
        app.domain_confirm_entry.set_text("work")
        app._on_vanish_domain()
        app.handoff_confirm.set_active(False)
        app._on_handoff_copy()
        app.ledger_clear_entry.set_text("clear")
        app._on_clear_ledger()
        app.domain_view.get_selection().unselect_all()
        app.lease_view.get_selection().unselect_all()
        app._on_show_domain()
        app._on_set_domain_network()
        app._on_show_lease()
        app._on_revoke_lease()
        assert recorder.calls == [], recorder.calls
        # Valid guards do reach run_action for ephemeral vanish, acknowledged
        # handoff, exact CLEAR, and typed destroy.
        select_row(app.domain_view, app.domain_store, 1)
        app.domain_confirm_entry.set_text("scratch")
        app._on_destroy_domain()
        app._on_vanish_domain()
        app.handoff_confirm.set_active(True)
        app._on_handoff_copy()
        app.ledger_clear_entry.set_text("CLEAR")
        app._on_clear_ledger()
        app._on_reconcile_ledger()
        labels = [call[0] for call in recorder.calls]
        assert labels == [
            "Destroying domain...",
            "Vanishing ephemeral domain...",
            "Copying handoff file...",
            "Clearing ledger...",
            "Reconciling pending journal...",
        ], labels
        recorder.calls.clear()
    finally:
        app.run_action = saved_run_action

    # While busy, run_action refuses to start work or touch backend.
    trip = Recorder(exc=AssertionError("backend should not be called"))
    saved_backend = (
        backend.create_domain,
        backend.grant_lease,
        backend.rotate_ledger,
        backend.reconcile_ledger,
    )
    backend.create_domain = trip
    backend.grant_lease = trip
    backend.rotate_ledger = trip
    backend.reconcile_ledger = trip
    try:
        app._set_busy(True, "busy")
        app.domain_name_entry.set_text("nope")
        app._on_create_domain()
        app._on_grant_lease()
        app._on_rotate_ledger()
        app._on_reconcile_ledger()
        assert trip.calls == [] and app.busy is True
        app._set_busy(False)
        # With state cleared, a valid-looking click is refused before threads.
        app.state = None
        app.busy = False
        app._on_create_domain()
        app._on_grant_lease()
        app._on_rotate_ledger()
        app._on_handoff_copy()
        app._on_clear_ledger()
        app._on_reconcile_ledger()
        assert trip.calls == [], trip.calls
        assert app.busy is False
    finally:
        (
            backend.create_domain,
            backend.grant_lease,
            backend.rotate_ledger,
            backend.reconcile_ledger,
        ) = saved_backend
        app.handoff_confirm.set_active(False)
        app.ledger_clear_entry.set_text("")


def test_stale(app):
    snap = make_snapshot(degraded=False)
    load_ok(app, snap)
    assert app.state is snap
    app.generation = 10
    assert app._finish_refresh(9, ("ok", make_snapshot(degraded=True))) is False
    assert app.state is snap, "stale success must not replace current state"
    assert "ACTIVE" in app.banner_label.get_text()
    assert app._finish_refresh(9, ("error", "command-failed", "late")) is False
    assert app.state is snap, "stale error must not clear current state"
    assert "ACTIVE" in app.banner_label.get_text()
    fresh = make_snapshot(degraded=True)
    assert app._finish_refresh(10, ("ok", fresh)) is False
    assert app.state is fresh
    assert "DEGRADED" in app.banner_label.get_text()


def test_reconcile_action(app):
    load_ok(app, make_snapshot(degraded=False))
    assert app.ledger_reconcile_button.get_sensitive()
    saved_run_action = app.run_action
    cap = Recorder()
    app.run_action = cap
    try:
        app._on_reconcile_ledger()
    finally:
        app.run_action = saved_run_action
    assert len(cap.calls) == 1, cap.calls
    label, fn, on_success, target = cap.calls[0]
    assert label == "Reconciling pending journal...", label
    assert fn is backend.reconcile_ledger
    assert target is app.ledger_result
    on_success({
        "pending": 2, "committed": 1, "uncommitted": 1,
        "unverifiable": 0, "appended": 1, "duplicate": 0,
    })
    assert app.ledger_result.get_text() == (
        "Reconcile pending=2 committed=1 uncommitted=1 "
        "unverifiable=0 appended=1 duplicate=0"
    ), app.ledger_result.get_text()


def test_detail_and_identity_args(app):
    load_ok(app, make_snapshot(degraded=False))
    select_row(app.domain_view, app.domain_store, 0)
    select_row(app.lease_view, app.lease_store, 0)
    assert app.selected_domain == "work" and app.selected_domain_id == UUID_WORK
    assert app.selected_lease == UUID1
    app.lease_purpose_entry.set_text("task")
    app.lease_duration_entry.set_text("10m")
    app.lease_reusable_check.set_active(False)
    app.handoff_name_entry.set_text("note.bin")
    app.handoff_confirm.set_active(True)
    app.domain_confirm_entry.set_text("work")
    assert app.lease_domain_combo.get_active_text() == "work"
    assert app.handoff_from_combo.get_active_text() == "work"
    assert app.handoff_to_combo.get_active_text() == "scratch"

    captured = []
    saved_run_action = app.run_action

    def capture_run_action(label, fn, on_success, target_label, refresh_after=True):
        captured.append((label, fn, on_success, target_label, refresh_after))

    app.run_action = capture_run_action
    try:
        app._on_show_domain()
        app._on_show_lease()
        app._on_set_domain_network()
        app._on_destroy_domain()
        app._on_grant_lease()
        app._on_handoff_copy()
        select_row(app.domain_view, app.domain_store, 1)
        assert app.selected_domain == "scratch"
        assert app.selected_domain_id == UUID_SCRATCH
        app.domain_confirm_entry.set_text("scratch")
        app._on_vanish_domain()
    finally:
        app.run_action = saved_run_action

    assert [(item[0], item[4]) for item in captured] == [
        ("Reading domain...", False),
        ("Reading lease...", False),
        ("Updating network policy...", True),
        ("Destroying domain...", True),
        ("Granting Privacy Lease...", True),
        ("Copying handoff file...", True),
        ("Vanishing ephemeral domain...", True),
    ], [(item[0], item[4]) for item in captured]

    names = (
        "show_domain", "show_lease", "set_network", "destroy_domain",
        "grant_lease", "handoff", "vanish_domain",
    )
    saved_backend = {name: getattr(backend, name) for name in names}
    backend_calls = []

    def fake(name):
        def recorder(*args, **kwargs):
            backend_calls.append((name, args, kwargs))
            return None
        return recorder

    try:
        for name in names:
            setattr(backend, name, fake(name))
        for item in captured:
            item[1]()
    finally:
        for name, value in saved_backend.items():
            setattr(backend, name, value)

    assert backend_calls == [
        ("show_domain", ("work",), {}),
        ("show_lease", (UUID1,), {}),
        ("set_network", ("work", "local"), {"domain_id": UUID_WORK}),
        ("destroy_domain", ("work",), {"domain_id": UUID_WORK}),
        ("grant_lease", ("work", "task", "10m", False), {"domain_id": UUID_WORK}),
        ("handoff", ("work", "scratch", "note.bin"),
         {"source_id": UUID_WORK, "destination_id": UUID_SCRATCH}),
        ("vanish_domain", ("scratch",), {"domain_id": UUID_SCRATCH}),
    ], backend_calls

    captured[0][2]({
        "name": "work",
        "root": "/var/lib/copper/veil/domains/work",
        "workspace": "/run/copper-veil/work",
        "owner": "alice",
        "network": "local",
        "persistence": "persistent",
        "live_leases": "0",
        "id": UUID_WORK,
    })
    buf = app.domain_detail.get_buffer()
    shown = buf.get_text(buf.get_start_iter(), buf.get_end_iter(), False)
    assert shown.count("\n") == 8 and ("id=%s\n" % UUID_WORK) in shown, shown

    refresh_calls = []
    saved_refresh = app.refresh
    app.refresh = lambda: refresh_calls.append(1)
    try:
        app.generation = 41
        app.busy = True
        app._finish_action(
            41, ("ok", None), lambda result: None, app.ledger_result, False
        )
        assert refresh_calls == [] and app.busy is False
        app.generation = 42
        app.busy = True
        app._finish_action(
            42, ("ok", None), lambda result: None, app.ledger_result, True
        )
        assert refresh_calls == [1] and app.busy is False
    finally:
        app.refresh = saved_refresh


run_smoke()

VEIL_UI_SMOKE_PY
    SMOKE_RESULTS="$CAP/smoke.tsv"
    : > "$SMOKE_RESULTS"
    if [ "$SMOKE_MODE" = broadway ]; then
        env -u DISPLAY -u WAYLAND_DISPLAY GDK_BACKEND=broadway BROADWAY_DISPLAY="$BD_DISPLAY" \
            "$PY" -I -B "$CAP/test_smoke.py" "$SMOKE_RESULTS" "$UI_DIR" "$SMOKE_MODE" >"$OUT" 2>"$ERR"
        _rc=$?
    elif [ "$SMOKE_MODE" = current ]; then
        "$PY" -I -B "$CAP/test_smoke.py" "$SMOKE_RESULTS" "$UI_DIR" "$SMOKE_MODE" >"$OUT" 2>"$ERR"
        _rc=$?
    else
        env -u DISPLAY -u WAYLAND_DISPLAY \
            "$PY" -I -B "$CAP/test_smoke.py" "$SMOKE_RESULTS" "$UI_DIR" "$SMOKE_MODE" >"$OUT" 2>"$ERR"
        _rc=$?
    fi
    if [ -n "${BD_PID:-}" ]; then
        kill "$BD_PID" 2>/dev/null || true
        wait "$BD_PID" 2>/dev/null || true
        BD_PID=
    fi
    _n=0
    while IFS=$'\t' read -r _status _name _detail; do
        [ -n "$_status" ] || continue
        _n=$((_n + 1))
        case "$_status" in
            ok)   ok "$_name" ;;
            fail) bad "$_name" "${_detail:-failed}" ;;
            skip) skipn "$_name" "${_detail:-skipped}" ;;
            *)    bad "GTK smoke result row" "unexpected status: $_status" ;;
        esac
    done < "$SMOKE_RESULTS"
    if [ "$_rc" -ne 0 ]; then
        bad "GTK smoke suite exited cleanly" "rc=$_rc $(head -c 200 "$ERR" | tr '\n' '|')"
    elif [ "$_n" -ne 13 ]; then
        bad "GTK smoke suite produced all 13 results" "got $_n result rows"
    fi
fi

echo
echo "=== summary ==="
echo "  passed    $pass"
echo "  skipped   $skip"
echo "  failed    $fail"
echo
if [ "$fail" -ne 0 ]; then
    echo "FAILED: a Copper Veil GUI or desktop integration check failed."
    exit 1
fi
if [ "$skip" -ne 0 ]; then
    echo "PASSED, with checks not run."
    echo "The skipped checks are named above and are not counted as passing."
    exit 0
fi
echo "PASSED, no checks skipped."
exit 0
