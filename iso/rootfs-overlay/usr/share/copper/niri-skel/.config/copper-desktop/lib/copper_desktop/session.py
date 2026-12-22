"""Niri IPC, application launching and session power helpers.

This module is the only place in the suite that talks to the compositor or
asks logind/systemd to end the session.  It keeps three rules explicit:

* IPC is always ``niri msg`` with an argv list and a short timeout; JSON
  replies are parsed defensively and never passed to a shell.
* Actions are checked against the niri 25.11 action vocabulary before they
  reach the CLI, so a mistyped hotkey or panel label fails as a clear
  :class:`SessionError` instead of doing something surprising.
* Power requests are separate from confirmation.  Callers (the panel, the
  CLI with ``--yes``) decide whether to ask; this module never prompts and
  never retries an irreversible action.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Sequence

from .core import (
    CopperError,
    display_path,
    have,
    run,
    sanitize_multiline,
    suite_root,
)

# Action names accepted by `niri msg action` in niri 25.11.  This deliberately
# lists only actions the Copper suite uses or documents; extending it is a
# one-line reviewable change rather than handing arbitrary subcommands to CLI.
NIRI_ACTIONS: dict[str, str] = {
    "quit": "Exit the Niri session",
    "power-off-monitors": "Power off all monitors via DPMS",
    "power-on-monitors": "Power on all monitors via DPMS",
    "screenshot": "Open the screenshot UI (interactive selection)",
    "screenshot-screen": "Screenshot the focused screen",
    "screenshot-window": "Screenshot the focused window",
    "close-window": "Close the focused window, or one selected with --id",
    "fullscreen-window": "Toggle fullscreen",
    "toggle-window-floating": "Toggle floating mode",
    "toggle-overview": "Toggle the workspace overview",
    "toggle-column-tabbed-display": "Toggle tabbed column display",
    "toggle-keyboard-shortcuts-inhibit": "Release or recapture the keyboard",
    "focus-column-left": "Focus the column to the left",
    "focus-column-right": "Focus the column to the right",
    "focus-window-down": "Focus the window below",
    "focus-window-up": "Focus the window above",
    "focus-workspace-down": "Switch to the workspace below",
    "focus-workspace-up": "Switch to the workspace above",
    "focus-workspace": "Switch to a specific workspace",
    "focus-workspace-previous": "Switch to the previous workspace",
    "focus-monitor-left": "Focus the monitor to the left",
    "focus-monitor-right": "Focus the monitor to the right",
    "focus-monitor-up": "Focus the monitor above",
    "focus-monitor-down": "Focus the monitor below",
    "focus-monitor-next": "Focus the next monitor",
    "focus-monitor-previous": "Focus the previous monitor",
    "move-column-left": "Move the column left",
    "move-column-right": "Move the column right",
    "move-column-to-workspace-down": "Move the column to the workspace below",
    "move-column-to-workspace-up": "Move the column to the workspace above",
    "move-column-to-workspace": "Move the column to a specific workspace",
    "move-window-down": "Move the window down",
    "move-window-up": "Move the window up",
    "center-column": "Center the focused column",
    "center-visible-columns": "Center visible columns",
    "maximize-column": "Maximize the column",
    "expand-column-to-available-width": "Expand the column to available width",
    "reset-window-height": "Reset window height",
    "set-column-width": "Set the column width (e.g. +10%)",
    "set-window-height": "Set the window height (e.g. -10%)",
    "set-workspace-name": "Name the focused workspace",
    "unset-workspace-name": "Clear the focused workspace name",
    "do-screen-transition": "Animate a screen transition",
}

# Actions that accept positional arguments, and how many.
_ACTION_ARITY: dict[str, tuple[int, int]] = {
    "focus-workspace": (1, 1),
    "move-column-to-workspace": (1, 1),
    "set-column-width": (1, 1),
    "set-window-height": (1, 1),
    "set-workspace-name": (1, 2),
    "unset-workspace-name": (0, 1),
    "quit": (0, 1),
    "close-window": (0, 2),
}

_TERMINAL_CANDIDATES = ("kitty", "foot")


class SessionError(CopperError):
    """A compositor or session operation could not be completed."""


@dataclass(frozen=True)
class WindowInfo:
    id: int | None
    title: str
    app_id: str
    workspace_id: int | None
    floating: bool
    focused: bool

    def as_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "title": self.title,
            "app_id": self.app_id,
            "workspace_id": self.workspace_id,
            "floating": self.floating,
            "focused": self.focused,
        }

    def label(self) -> str:
        if self.title and self.app_id and self.title.lower() != self.app_id.lower():
            return f"{self.app_id}: {self.title}"
        return self.title or self.app_id or "untitled window"


@dataclass(frozen=True)
class WorkspaceInfo:
    id: int | None
    idx: int | None
    name: str
    output: str
    active: bool
    focused: bool
    urgent: bool

    def as_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "idx": self.idx,
            "name": self.name,
            "output": self.output,
            "active": self.active,
            "focused": self.focused,
            "urgent": self.urgent,
        }


@dataclass
class SessionStatus:
    available: bool
    detail: str = ""
    version: str = ""
    outputs: list[str] = field(default_factory=list)
    workspaces: list[WorkspaceInfo] = field(default_factory=list)
    windows: int = 0
    focused: WindowInfo | None = None

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "detail": self.detail,
            "version": self.version,
            "outputs": list(self.outputs),
            "workspaces": [workspace.as_dict() for workspace in self.workspaces],
            "windows": self.windows,
            "focused": self.focused.as_dict() if self.focused else None,
        }


def suite_bin(name: str) -> Path:
    """Return the absolute path of a suite launcher next to the package."""

    return suite_root() / "bin" / name


def _json_from(result: Any) -> Any:
    text = (result.stdout or "").strip()
    if not text:
        return None
    try:
        return json.loads(text)
    except ValueError:
        return None


def niri_json(arguments: Sequence[str], *, timeout: float = 2.5) -> Any:
    """Run ``niri msg --json <arguments>`` and decode the reply."""

    if not have("niri"):
        return None
    argv = ["niri", "msg", "--json", *[str(item) for item in arguments]]
    result = run(argv, timeout=timeout)
    if not result.ok:
        return None
    return _json_from(result)


def niri_available() -> bool:
    if not have("niri"):
        return False
    reply = niri_json(["version"], timeout=2.0)
    return reply is not None


def parse_workspaces(payload: Any) -> list[WorkspaceInfo]:
    if not isinstance(payload, list):
        return []
    items: list[WorkspaceInfo] = []
    for raw in payload:
        if not isinstance(raw, dict):
            continue
        raw_id = raw.get("id")
        raw_idx = raw.get("idx")
        items.append(
            WorkspaceInfo(
                id=raw_id if isinstance(raw_id, int) and not isinstance(raw_id, bool) else None,
                idx=raw_idx if isinstance(raw_idx, int) and not isinstance(raw_idx, bool) else None,
                name=sanitize_multiline(raw.get("name") or "", limit=48),
                output=sanitize_multiline(raw.get("output") or "", limit=48),
                active=bool(raw.get("is_active")),
                focused=bool(raw.get("is_focused")),
                urgent=bool(raw.get("is_urgent")),
            )
        )
    items.sort(key=lambda item: (item.idx if item.idx is not None else 1_000_000, item.name, item.output))
    return items


def parse_window(raw: Any) -> WindowInfo | None:
    if not isinstance(raw, dict):
        return None
    raw_id = raw.get("id")
    workspace_id = raw.get("workspace_id")
    return WindowInfo(
        id=raw_id if isinstance(raw_id, int) and not isinstance(raw_id, bool) else None,
        title=sanitize_multiline(raw.get("title") or "", limit=100),
        app_id=sanitize_multiline(raw.get("app_id") or "", limit=64),
        workspace_id=workspace_id
        if isinstance(workspace_id, int) and not isinstance(workspace_id, bool)
        else None,
        floating=bool(raw.get("is_floating")),
        focused=bool(raw.get("is_focused")),
    )


def parse_outputs(payload: Any) -> list[str]:
    names: list[str] = []
    if isinstance(payload, dict):
        for key in sorted(payload):
            names.append(sanitize_multiline(str(key), limit=48))
    elif isinstance(payload, list):
        for item in payload:
            if isinstance(item, dict) and item.get("name"):
                names.append(sanitize_multiline(str(item["name"]), limit=48))
            elif isinstance(item, str):
                names.append(sanitize_multiline(item, limit=48))
    return [name for name in names if name]


def parse_version(payload: Any) -> str:
    if isinstance(payload, dict):
        for key in ("version", "main", "session"):
            value = payload.get(key)
            if isinstance(value, str) and value.strip():
                return sanitize_multiline(value, limit=40)
            if isinstance(value, dict):
                nested = value.get("version") or value.get("commit")
                if isinstance(nested, str) and nested.strip():
                    return sanitize_multiline(nested, limit=40)
    if isinstance(payload, str):
        return sanitize_multiline(payload, limit=40)
    return ""


def session_status(*, include_windows: bool = True) -> SessionStatus:
    """Collect a snapshot of the running Niri session, or mark it unavailable."""

    if not have("niri"):
        return SessionStatus(False, "niri is not installed")
    version_reply = niri_json(["version"], timeout=2.0)
    if version_reply is None:
        return SessionStatus(False, "niri IPC did not answer (not in a Niri session, or NIRI_SOCKET is unset)")
    version = parse_version(version_reply)
    outputs = parse_outputs(niri_json(["outputs"], timeout=2.5))
    workspaces = parse_workspaces(niri_json(["workspaces"], timeout=2.5))
    focused = parse_window(niri_json(["focused-window"], timeout=2.5))
    windows_count = 0
    if include_windows:
        windows_payload = niri_json(["windows"], timeout=2.5)
        if isinstance(windows_payload, list):
            windows_count = len(windows_payload)
    detail = "connected"
    if not workspaces:
        detail = "connected; the compositor reports no workspaces yet"
    return SessionStatus(True, detail, version, outputs, workspaces, windows_count, focused)


def format_session_status(status: SessionStatus) -> str:
    if not status.available:
        return f"Niri session: unavailable ({status.detail or 'no IPC'})"
    lines = [
        f"Niri session: {status.version or 'running'} — {status.detail}",
        f"  Outputs ({len(status.outputs)}): {', '.join(status.outputs) if status.outputs else 'none reported'}",
        f"  Windows: {status.windows}",
    ]
    if status.workspaces:
        lines.append("  Workspaces:")
        for workspace in status.workspaces:
            marker = "*" if workspace.focused else " "
            label = f"{workspace.idx}" if workspace.idx is not None else "?"
            if workspace.name:
                label += f" ({workspace.name})"
            flags: list[str] = []
            if workspace.active:
                flags.append("active")
            if workspace.urgent:
                flags.append("urgent")
            suffix = f"  [{', '.join(flags)}]" if flags else ""
            lines.append(f"   {marker} {label:<18} {workspace.output}{suffix}")
    else:
        lines.append("  Workspaces: none reported")
    if status.focused is not None:
        lines.append(f"  Focused: {status.focused.label()}")
    else:
        lines.append("  Focused: (nothing)")
    return "\n".join(lines)


def workspace_brief(status: SessionStatus) -> str:
    """A compact one-line session summary for notifications and scripts."""

    if not status.available:
        return "niri unavailable"
    parts = [f"{len(status.outputs)} output(s)"]
    focused_ws = next((item for item in status.workspaces if item.focused), None)
    if focused_ws is not None:
        label = focused_ws.name or f"workspace {focused_ws.idx}"
        parts.append(label)
    if status.focused is not None:
        parts.append(status.focused.title or status.focused.app_id or "window")
    return " · ".join(parts)


def _validate_action_arguments(name: str, arguments: Sequence[str]) -> list[str]:
    cleaned = [str(item) for item in arguments]
    allowed = _ACTION_ARITY.get(name, (0, 0))
    if not (allowed[0] <= len(cleaned) <= allowed[1]):
        if allowed[0] == allowed[1]:
            expected = str(allowed[0])
        else:
            expected = f"{allowed[0]}..{allowed[1]}"
        raise SessionError(
            f"niri action {name!r} expects {expected} argument(s), got {len(cleaned)}",
            code="invalid-action-args",
        )
    for item in cleaned:
        if not item or any(ord(ch) < 32 or ord(ch) == 127 for ch in item) or len(item) > 80:
            raise SessionError(
                f"invalid argument {item!r} for niri action {name!r}",
                code="invalid-action-args",
            )
    if name == "close-window" and cleaned:
        target = cleaned[1] if len(cleaned) == 2 else ""
        if (
            len(cleaned) != 2
            or cleaned[0] != "--id"
            or not (1 <= len(target) <= 12)
            or not target.isdigit()
            or int(target) <= 0
        ):
            raise SessionError(
                "close-window only accepts no arguments or --id <positive window id>",
                code="invalid-action-args",
            )
    return cleaned


def niri_action(name: str, arguments: Sequence[str] = ()) -> dict[str, Any]:
    """Ask the running compositor to perform a validated action."""

    key = name.strip().lower()
    if key not in NIRI_ACTIONS:
        raise SessionError(
            f"unknown niri action {name!r}; run 'copper-hub session actions' for the list",
            code="unknown-action",
        )
    if not have("niri"):
        raise SessionError("niri is not installed", code="missing-niri")
    args = _validate_action_arguments(key, arguments)
    if key == "quit" and args and args[0] not in ("--skip-confirmation",):
        raise SessionError("quit only accepts --skip-confirmation", code="invalid-action-args")
    result = run(["niri", "msg", "action", key, *args], timeout=3.0)
    if not result.ok:
        raise SessionError(
            f"niri action {key!r} failed: {result.first_line}",
            code="action-failed",
        )
    return {
        "action": key,
        "arguments": args,
        "detail": sanitize_multiline(result.first_line, limit=160),
        "description": NIRI_ACTIONS[key],
    }


def format_action_list() -> str:
    rows = ["action                       arguments     description"]
    for name in sorted(NIRI_ACTIONS):
        arity = _ACTION_ARITY.get(name, (0, 0))
        if arity == (0, 0):
            args = "none"
        elif arity[0] == arity[1]:
            args = f"{arity[0]}"
        else:
            args = f"{arity[0]}..{arity[1]}"
        rows.append(f"{name:<28} {args:<13} {NIRI_ACTIONS[name]}")
    return "\n".join(rows)


def action_catalog() -> list[dict[str, Any]]:
    """Return the validated Niri action vocabulary as JSON-ready rows."""

    rows: list[dict[str, Any]] = []
    for name in sorted(NIRI_ACTIONS):
        low, high = _ACTION_ARITY.get(name, (0, 0))
        rows.append(
            {
                "name": name,
                "description": NIRI_ACTIONS[name],
                "min_args": low,
                "max_args": high,
            }
        )
    return rows


# ---------------------------------------------------------------------------
# Detached spawning
# ---------------------------------------------------------------------------


def spawn_detached(argv: Sequence[str], *, cwd: Path | None = None) -> int:
    """Start a detached GUI program and return its PID.

    Output goes to /dev/null and the child gets its own session so niri
    quitting does not leave a terminal tied to this process group.  A binary
    that exits non-zero in the first 120 ms is reported immediately.
    """

    args = [str(item) for item in argv]
    if not args or not args[0]:
        raise SessionError("cannot spawn an empty command", code="spawn-failed")
    if any("\x00" in item for item in args):
        raise SessionError("spawn command contains a NUL byte", code="spawn-failed")
    try:
        process = subprocess.Popen(
            args,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
            cwd=None if cwd is None else str(cwd),
        )
    except FileNotFoundError as exc:
        raise SessionError(f"{args[0]} is not installed", code="missing-program") from exc
    except PermissionError as exc:
        raise SessionError(f"{args[0]} is not executable: {exc}", code="spawn-failed") from exc
    except OSError as exc:
        raise SessionError(f"could not start {args[0]}: {exc}", code="spawn-failed") from exc
    import time

    time.sleep(0.12)
    status = process.poll()
    if status is not None and status != 0:
        raise SessionError(f"{Path(args[0]).name} exited immediately with status {status}", code="spawn-failed")
    return process.pid


def terminal_binary() -> str | None:
    for candidate in _TERMINAL_CANDIDATES:
        path = shutil.which(candidate)
        if path:
            return path
    return None


def open_terminal(extra_argv: Sequence[str] = ()) -> dict[str, Any]:
    """Open kitty (or foot) with an optional command inside it."""

    terminal = terminal_binary()
    if terminal is None:
        raise SessionError("no terminal is installed (tried kitty and foot)", code="missing-terminal")
    name = Path(terminal).name
    args = [terminal]
    if extra_argv:
        if name == "foot":
            # foot's command follows options directly, no -e is required.
            args.extend(str(item) for item in extra_argv)
        else:
            args.extend(str(item) for item in extra_argv)
    pid = spawn_detached(args)
    return {"pid": pid, "terminal": name, "argv": args}


def open_launcher() -> dict[str, Any]:
    fuzzel = shutil.which("fuzzel")
    if not fuzzel:
        raise SessionError("fuzzel is not installed", code="missing-launcher")
    pid = spawn_detached([fuzzel])
    return {"pid": pid, "program": "fuzzel"}


def open_suite_terminal(tool: str, arguments: Sequence[str] = ()) -> dict[str, Any]:
    """Open a copper-hub subcommand inside a terminal."""

    launcher = suite_bin("copper-hub")
    if not launcher.is_file():
        raise SessionError(f"suite launcher is missing: {launcher}", code="missing-suite")
    return open_terminal([str(launcher), tool, *[str(item) for item in arguments]])


def open_panel() -> dict[str, Any]:
    return open_suite_terminal("panel")


def open_calculator() -> dict[str, Any]:
    return open_suite_terminal("calc")


def open_calendar() -> dict[str, Any]:
    return open_suite_terminal("calendar", ["--interactive"])


def open_hotkeys() -> dict[str, Any]:
    return open_suite_terminal("hotkeys", ["--pager"])


def open_doctor() -> dict[str, Any]:
    return open_suite_terminal("doctor")


def open_desktop_settings() -> dict[str, Any]:
    return open_suite_terminal("panel", ["--start", "settings"])


def list_windows() -> list[WindowInfo]:
    """Return the compositor's windows, or an empty list without Niri IPC."""

    payload = niri_json(["windows"], timeout=2.5)
    if not isinstance(payload, list):
        return []
    windows: list[WindowInfo] = []
    for raw in payload:
        parsed = parse_window(raw)
        if parsed is not None:
            windows.append(parsed)
    return windows


def toggle_quick_settings() -> dict[str, Any]:
    """Close the open quick-settings window, or launch it when absent."""

    from .quick_settings import APP_ID

    existing = [
        window
        for window in list_windows()
        if window.app_id == APP_ID and window.id is not None and window.id > 0
    ]
    if existing:
        target = next((window for window in existing if window.focused), existing[0])
        result = niri_action("close-window", ["--id", str(target.id)])
        return {
            "action": "quick-settings",
            "state": "closed",
            "window": target.as_dict(),
            "detail": result.get("detail", ""),
        }
    launcher = suite_bin("copper-quick-settings")
    if not launcher.is_file():
        raise SessionError(
            f"suite launcher is missing: {launcher}", code="missing-suite"
        )
    argv = [str(launcher)]
    pid = spawn_detached(argv)
    return {
        "action": "quick-settings",
        "state": "opened",
        "pid": pid,
        "argv": argv,
    }


# ---------------------------------------------------------------------------
# Power and lock
# ---------------------------------------------------------------------------


def _system_power(verb: str) -> dict[str, Any]:
    candidates: list[list[str]] = []
    if have("systemctl"):
        candidates.append(["systemctl", verb])
    if have("loginctl"):
        candidates.append(["loginctl", verb])
    if not candidates:
        raise SessionError(
            f"neither systemctl nor loginctl is installed for {verb}",
            code="missing-power-tool",
        )
    errors: list[str] = []
    for argv in candidates:
        result = run(argv, timeout=12.0)
        if result.ok:
            return {"action": verb, "via": argv[0], "detail": sanitize_multiline(result.first_line, limit=160)}
        errors.append(f"{argv[0]} {verb}: {result.first_line}")
    raise SessionError(f"{verb} failed: {'; '.join(errors)}", code="power-failed")


def power_off() -> dict[str, Any]:
    return _system_power("poweroff")


def reboot() -> dict[str, Any]:
    return _system_power("reboot")


def suspend() -> dict[str, Any]:
    return _system_power("suspend")


def logout(*, skip_confirmation: bool = True) -> dict[str, Any]:
    args = ["--skip-confirmation"] if skip_confirmation else []
    result = niri_action("quit", args)
    return {"action": "logout", "via": "niri", **result}


def lock_screen() -> dict[str, Any]:
    swaylock = shutil.which("swaylock")
    if swaylock:
        pid = spawn_detached([swaylock])
        return {"action": "lock", "via": "swaylock", "pid": pid}
    if have("loginctl"):
        result = run(["loginctl", "lock-session"], timeout=5.0)
        if result.ok:
            return {"action": "lock", "via": "loginctl-lock-session", "detail": sanitize_multiline(result.first_line, limit=160)}
        detail = result.first_line
    else:
        detail = "loginctl is not installed"
    raise SessionError(
        f"no screen locker is available (install swaylock or configure logind): {detail}",
        code="lock-unavailable",
    )


def power_menu_entries() -> list[dict[str, Any]]:
    """Entries the panel and CLI use for the power menu."""

    return [
        {
            "id": "lock",
            "label": "Lock screen",
            "description": "Lock the session with swaylock or logind",
            "confirm": False,
            "danger": False,
        },
        {
            "id": "suspend",
            "label": "Suspend",
            "description": "Suspend the machine to RAM",
            "confirm": True,
            "danger": False,
        },
        {
            "id": "logout",
            "label": "Log out",
            "description": "Quit the Niri session (closes all windows)",
            "confirm": True,
            "danger": True,
        },
        {
            "id": "reboot",
            "label": "Reboot",
            "description": "Restart the machine",
            "confirm": True,
            "danger": True,
        },
        {
            "id": "poweroff",
            "label": "Power off",
            "description": "Shut the machine down",
            "confirm": True,
            "danger": True,
        },
    ]


def run_power_entry(entry_id: str) -> dict[str, Any]:
    """Execute one of :func:`power_menu_entries` by id."""

    key = entry_id.strip().lower()
    if key == "lock":
        return lock_screen()
    if key == "suspend":
        return suspend()
    if key in ("logout", "quit"):
        return logout()
    if key == "reboot":
        return reboot()
    if key in ("poweroff", "power-off", "shutdown"):
        return power_off()
    known = ", ".join(entry["id"] for entry in power_menu_entries())
    raise SessionError(f"unknown power action {entry_id!r}; expected one of: {known}", code="unknown-power-action")


def screenshot(kind: str = "screenshot") -> dict[str, Any]:
    key = kind.strip().lower()
    if key not in ("screenshot", "screenshot-screen", "screenshot-window"):
        raise SessionError(
            f"unknown screenshot kind {kind!r}; use screenshot, screenshot-screen or screenshot-window",
            code="invalid-screenshot-kind",
        )
    result = niri_action(key)
    return {"kind": key, "via": "niri", **result}


def display_info() -> dict[str, Any]:
    """Return monitor/output information without requiring a live session."""

    payload = niri_json(["outputs"], timeout=2.5)
    names = parse_outputs(payload)
    outputs: list[dict[str, Any]] = []
    if isinstance(payload, dict):
        for name in sorted(payload):
            raw = payload[name]
            if not isinstance(raw, dict):
                outputs.append({"name": name})
                continue
            logical = raw.get("logical") if isinstance(raw.get("logical"), dict) else {}
            modes = raw.get("modes") if isinstance(raw.get("modes"), list) else []
            current_mode = None
            for mode in modes:
                if isinstance(mode, dict) and mode.get("is_preferred"):
                    current_mode = mode
                    break
            outputs.append(
                {
                    "name": sanitize_multiline(str(name), limit=48),
                    "make": sanitize_multiline(str(raw.get("make") or ""), limit=48),
                    "model": sanitize_multiline(str(raw.get("model") or ""), limit=48),
                    "serial": sanitize_multiline(str(raw.get("serial") or ""), limit=48),
                    "logical_width": logical.get("width"),
                    "logical_height": logical.get("height"),
                    "scale": raw.get("scale"),
                    "preferred_mode": current_mode,
                }
            )
    return {
        "available": payload is not None,
        "names": names,
        "outputs": outputs,
        "environment": {
            "WAYLAND_DISPLAY": os.environ.get("WAYLAND_DISPLAY", ""),
            "NIRI_SOCKET": os.environ.get("NIRI_SOCKET", ""),
            "XDG_SESSION_TYPE": os.environ.get("XDG_SESSION_TYPE", ""),
        },
    }
