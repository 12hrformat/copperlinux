#!/bin/sh
# LiquidMetal smoke/regression gate. No root or network is required.
# GTK UI tests run when PyGObject, a D-Bus session and Xvfb are available;
# Ingot's install transaction is exercised separately by ingot-gate.sh.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }

if sh -n iso/rootfs-overlay/usr/bin/liquidmetal; then
    ok "launcher shell syntax"
else
    bad "launcher shell syntax"
fi

if python3 - <<'PY'
from pathlib import Path
for name in (
    "iso/rootfs-overlay/usr/lib/copper/liquidmetal/backend.py",
    "iso/rootfs-overlay/usr/lib/copper/liquidmetal/app.py",
):
    source = Path(name).read_text(encoding="utf-8")
    compile(source, name, "exec")
PY
then
    ok "Python modules compile without creating bytecode"
else
    bad "Python modules compile"
fi

if PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s tests -p test_liquidmetal.py; then
    ok "LiquidMetal backend unit tests"
else
    bad "LiquidMetal backend unit tests"
fi

if grep -q '^Name=LiquidMetal$' iso/rootfs-overlay/usr/share/applications/liquidmetal.desktop \
   && grep -q '^Exec=liquidmetal$' iso/rootfs-overlay/usr/share/applications/liquidmetal.desktop \
   && grep -q '^Icon=liquidmetal$' iso/rootfs-overlay/usr/share/applications/liquidmetal.desktop; then
    ok "desktop entry identity and launcher"
else
    bad "desktop entry identity and launcher"
fi

if python3 - <<'PY'
import xml.etree.ElementTree as ET
ET.parse("iso/rootfs-overlay/usr/share/icons/hicolor/scalable/apps/liquidmetal.svg")
PY
then
    ok "application icon is valid SVG"
else
    bad "application icon is valid SVG"
fi

if grep -q 'usr/bin/liquidmetal' iso/build.sh \
   && grep -q 'usr/lib/copper/liquidmetal/app.py' iso/build.sh \
   && grep -q 'usr/lib/copper/liquidmetal/backend.py' iso/build.sh \
   && grep -q 'liquidmetal.desktop' iso/build.sh \
   && grep -q 'liquidmetal.svg' iso/build.sh; then
    ok "LiquidMetal is integrated into rootfs and GUI staging"
else
    bad "LiquidMetal rootfs and GUI build integration"
fi

if grep -q 'python3-gi gir1.2-gtk-3.0' iso/build.sh \
   && grep -q 'Gtk-3.0.typelib' iso/build.sh; then
    ok "GTK 3 runtime is part of the existing image"
else
    bad "GTK 3 runtime is part of the existing image"
fi

gtk_available=0
if python3 - <<'PY' >/dev/null 2>&1
import gi
gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
PY
then
    gtk_available=1
fi

if [ "$gtk_available" -eq 1 ]; then
    if PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import sys
sys.path.insert(0, "iso/rootfs-overlay/usr/lib/copper/liquidmetal")
import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk
import app
provider = Gtk.CssProvider()
provider.load_from_data(app.CSS)
PY
    then
        ok "GTK 3 parses the LiquidMetal stylesheet"
    else
        bad "GTK 3 parses the LiquidMetal stylesheet"
    fi
else
    printf '  skip GTK 3 stylesheet parser (PyGObject or GTK 3 typelibs are unavailable)\n'
fi

if [ "$gtk_available" -eq 1 ] && command -v dbus-run-session >/dev/null 2>&1 && command -v xvfb-run >/dev/null 2>&1; then
    if env -u XDG_RUNTIME_DIR dbus-run-session -- xvfb-run -a env PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s tests -p test_liquidmetal_ui.py; then
        ok "GTK window, catalog paging, filters, update state and dialog lifecycle"
    else
        bad "GTK window, catalog paging, filters, update state and dialog lifecycle"
    fi
else
    printf '  skip GTK UI integration tests (requires GTK 3 typelibs, D-Bus session and Xvfb)\n'
fi

if grep -q 'liquidmetal-gate.sh' tests/branch-gate.sh \
   && grep -q 'tests/liquidmetal-gate.sh' .github/workflows/build-iso.yml \
   && grep -q 'test_liquidmetal.py' .github/workflows/build-iso.yml \
   && grep -q 'test_liquidmetal_ui.py' tests/liquidmetal-gate.sh \
   && grep -q 'tests/liquidmetal-gate.sh' .github/workflows/liquidmetal-compat.yml; then
    ok "LiquidMetal regression checks are wired into CI"
else
    bad "LiquidMetal regression checks are wired into CI"
fi

if [ "$fail" -eq 0 ]; then
    printf 'LiquidMetal gate: %s checks passed\n' "$pass"
    exit 0
fi
printf 'LiquidMetal gate: %s passed, %s failed\n' "$pass" "$fail" >&2
exit 1
