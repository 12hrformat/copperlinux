#!/usr/bin/python3
"""Copper Veil desktop GUI entry point.

Invoked by /usr/bin/copper-veil-ui as:

    /usr/bin/python3 -I -B /usr/lib/copper/veil/ui/main.py [--check|--help]

The launcher and this file are unprivileged.  Privileged operations go
through /usr/bin/pkexec to the root-only /usr/bin/copper-veil CLI.
"""

import os
import platform
import sys

HERE = os.path.dirname(os.path.realpath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

PKEXEC = "/usr/bin/pkexec"
COPPER_VEIL = "/usr/bin/copper-veil"

USAGE = """usage: copper-veil-ui [--check] [--help]

With no arguments, opens the Copper Veil desktop GUI.  The GUI is an
unprivileged front end for the root-only copper-veil CLI; every action
prompts for administrative authentication through pkexec.

  --check   print prerequisite diagnostics as key=value lines and exit
  --help    show this message and exit
"""


def _executable(path):
    return os.path.isfile(path) and os.access(path, os.X_OK)


def probe():
    """Return ordered prerequisite diagnostics as a list of (key, value)."""
    info = {
        "python": platform.python_version(),
        "backend": "error",
        "gtk": "unavailable",
        "display": "absent",
        "pkexec": "present" if _executable(PKEXEC) else "missing",
        "copper_veil": "present" if _executable(COPPER_VEIL) else "missing",
        "result": "unavailable",
    }
    try:
        import backend  # noqa: F401
    except Exception:
        return info
    info["backend"] = "ok"

    if os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"):
        info["display"] = "present"

    try:
        import gi

        gi.require_version("Gtk", "3.0")
        from gi.repository import Gtk

        info["gtk"] = "%d.%d.%d" % (
            Gtk.get_major_version(),
            Gtk.get_minor_version(),
            Gtk.get_micro_version(),
        )
    except Exception:
        info["gtk"] = "unavailable"

    if (
        info["backend"] == "ok"
        and info["gtk"] != "unavailable"
        and info["display"] == "present"
        and info["pkexec"] == "present"
        and info["copper_veil"] == "present"
    ):
        info["result"] = "ready"
    return info


def print_probe(info, stream):
    order = (
        "python",
        "backend",
        "gtk",
        "display",
        "pkexec",
        "copper_veil",
        "result",
    )
    for key in order:
        stream.write("%s=%s\n" % (key, info.get(key, "unknown")))


def run_gui():
    info = probe()
    if info["result"] != "ready":
        sys.stderr.write("copper-veil-ui: desktop prerequisites are missing\n")
        print_probe(info, sys.stderr)
        sys.stderr.write(
            "copper-veil-ui: the root CLI is still available in a terminal: "
            "sudo /usr/bin/copper-veil help\n"
        )
        return 1
    try:
        import view
    except Exception:
        sys.stderr.write("copper-veil-ui: cannot load the GTK view module\n")
        return 1
    return view.run()


def main(argv):
    if argv in (["--help"], ["-h"]):
        sys.stdout.write(USAGE)
        return 0
    if argv == ["--check"]:
        info = probe()
        print_probe(info, sys.stdout)
        return 0 if info["result"] == "ready" else 1
    if argv:
        sys.stderr.write("copper-veil-ui: unknown argument: %s\n" % argv[0])
        sys.stderr.write(USAGE)
        return 2
    return run_gui()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
