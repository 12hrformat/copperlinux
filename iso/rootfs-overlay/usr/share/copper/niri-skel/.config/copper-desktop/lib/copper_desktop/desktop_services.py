"""Desktop services: notifications, media, clipboard history and idle inhibit.

Each function degrades to an explicit ``available=False`` state or a clear
``CopperError`` when the optional daemon or tool is not present in the image.
No service is ever signalled by a pattern; the idle inhibitor tracks its own
PID and verifies the command line before stopping it.
"""

from __future__ import annotations

import json
import os
import signal
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .core import (
    CopperError,
    atomic_write_text,
    ensure_dir,
    have,
    pid_alive,
    process_args,
    read_json,
    run,
    sanitize_block,
    sanitize_multiline,
    xdg_state_home,
)

# ---------------------------------------------------------------------------
# Notifications (SwayNotificationCenter)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class NotificationState:
    available: bool
    count: int = 0
    dnd: bool = False
    inhibited: bool = False
    summary: dict[str, Any] | None = None
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "count": self.count,
            "dnd": self.dnd,
            "inhibited": self.inhibited,
            "summary": self.summary,
            "detail": self.detail,
        }


def _parse_swaync_bool(text: str) -> bool:
    return text.strip().lower() in ("true", "yes", "on", "1", "enabled", "dnd")


def _swaync_run(flag: str, *, timeout: float = 2.0) -> Any:
    return run(["swaync-client", flag], timeout=timeout)


def swaync_available() -> bool:
    return have("swaync-client")


def notification_state() -> NotificationState:
    if not swaync_available():
        return NotificationState(False, detail="swaync-client is not installed")
    count_result = _swaync_run("-c")
    dnd_result = _swaync_run("-D")
    if not count_result.ok or not dnd_result.ok:
        detail = (count_result if not count_result.ok else dnd_result).first_line
        return NotificationState(False, detail=detail or "SwayNotificationCenter did not answer")
    try:
        count = max(0, int(count_result.stdout.strip().splitlines()[0]))
    except (ValueError, IndexError):
        count = 0
    dnd = _parse_swaync_bool(dnd_result.stdout)
    inhibited = False
    inhib_result = _swaync_run("-I")
    if inhib_result.ok:
        inhibited = _parse_swaync_bool(inhib_result.stdout)

    summary: dict[str, Any] | None = None
    swb = _swaync_run("-swb")
    if swb.ok:
        try:
            payload = json.loads(swb.stdout.strip() or "{}")
        except ValueError:
            payload = None
        if isinstance(payload, dict) and isinstance(payload.get("text"), str):
            summary = {
                "text": sanitize_multiline(payload.get("text", ""), limit=48),
                "tooltip": sanitize_block(payload.get("tooltip", ""), limit=400),
                "class": sanitize_multiline(payload.get("class", ""), limit=64),
                "alt": sanitize_multiline(payload.get("alt", ""), limit=64),
            }
    if summary is None:
        if dnd:
            text = "dnd"
            css = "dnd"
        elif count == 0:
            text = "quiet"
            css = "empty"
        else:
            text = f"bell {count}"
            css = "has-notifications"
        summary = {
            "text": text,
            "class": css,
            "tooltip": f"{count} notification(s){' · Do Not Disturb' if dnd else ''}\nClick to toggle the notification centre",
        }
    return NotificationState(True, count, dnd, inhibited, summary)


def toggle_dnd(*, notify: bool = False) -> dict[str, Any]:
    if not swaync_available():
        raise CopperError("swaync-client is not installed", code="notifications-unavailable")
    result = _swaync_run("-d")
    if not result.ok:
        raise CopperError(f"could not toggle Do Not Disturb: {result.first_line}", code="dnd-failed")
    dnd = _parse_swaync_bool(result.stdout) if result.stdout.strip() else not notification_state().dnd
    if notify:
        from .core import notify as send_notification

        send_notification("Do Not Disturb on" if dnd else "Do Not Disturb off", icon="notifications-disabled-symbolic" if dnd else "preferences-system-notifications-symbolic")
    return {"dnd": dnd}


def set_dnd(enabled: bool, *, notify: bool = False) -> dict[str, Any]:
    if not swaync_available():
        raise CopperError("swaync-client is not installed", code="notifications-unavailable")
    state = notification_state()
    if state.available and state.dnd == bool(enabled):
        return {"dnd": state.dnd}
    flag = "-dn" if enabled else "-df"
    result = _swaync_run(flag)
    if not result.ok:
        raise CopperError(
            f"could not turn Do Not Disturb {'on' if enabled else 'off'}: {result.first_line}",
            code="dnd-failed",
        )
    if notify:
        from .core import notify as send_notification

        send_notification("Do Not Disturb on" if enabled else "Do Not Disturb off")
    return {"dnd": bool(enabled)}


def toggle_notification_center() -> dict[str, Any]:
    if not swaync_available():
        raise CopperError("swaync-client is not installed", code="notifications-unavailable")
    result = _swaync_run("-t")
    if not result.ok:
        raise CopperError(f"could not toggle the notification centre: {result.first_line}", code="notifications-failed")
    return {"toggled": True}


def close_all_notifications() -> dict[str, Any]:
    if not swaync_available():
        raise CopperError("swaync-client is not installed", code="notifications-unavailable")
    result = _swaync_run("-C")
    if not result.ok:
        raise CopperError(f"could not close notifications: {result.first_line}", code="notifications-failed")
    return {"closed": True}


def reload_notifications(*, css: bool = True, notify: bool = False) -> dict[str, Any]:
    if not swaync_available():
        raise CopperError("swaync-client is not installed", code="notifications-unavailable")
    flag = "-rs" if css else "-R"
    result = _swaync_run(flag)
    if not result.ok:
        raise CopperError(f"could not reload SwayNC: {result.first_line}", code="notifications-failed")
    if notify:
        from .core import notify as send_notification

        send_notification("Notifications reloaded", "CSS" if css else "Configuration")
    return {"reloaded": "css" if css else "config"}


def notification_summary() -> dict[str, Any]:
    state = notification_state()
    if not state.available:
        return {
            "text": "notify off",
            "tooltip": state.detail or "SwayNotificationCenter is not available",
            "class": "unavailable",
        }
    summary = dict(state.summary or {"text": "quiet", "tooltip": "", "class": "empty"})
    tooltip = summary.get("tooltip") or f"{state.count} notification(s)"
    if state.count:
        tooltip = f"{tooltip}\n{state.count} waiting"
    summary["tooltip"] = tooltip
    return summary


# ---------------------------------------------------------------------------
# Media (playerctl)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class MediaState:
    available: bool
    playing: bool = False
    status: str = "Stopped"
    title: str = ""
    artist: str = ""
    album: str = ""
    player: str = ""
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "playing": self.playing,
            "status": self.status,
            "title": self.title,
            "artist": self.artist,
            "album": self.album,
            "player": self.player,
            "detail": self.detail,
        }


_MEDIA_ACTIONS = {
    "play": "play",
    "pause": "pause",
    "toggle": "play-pause",
    "play-pause": "play-pause",
    "next": "next",
    "previous": "previous",
    "prev": "previous",
    "stop": "stop",
}


def media_state() -> MediaState:
    if not have("playerctl"):
        return MediaState(False, detail="playerctl is not installed")
    status = run(["playerctl", "status"], timeout=2.0)
    if not status.ok:
        return MediaState(False, detail="no MPRIS media player is running")
    label = sanitize_multiline(status.stdout, limit=24) or "Stopped"
    meta = run(
        ["playerctl", "metadata", "--format", "{{artist}}\t{{title}}\t{{album}}\t{{playerName}}"],
        timeout=2.0,
    )
    artist = title = album = player = ""
    if meta.ok:
        fields = meta.stdout.rstrip("\n").split("\t")
        while len(fields) < 4:
            fields.append("")
        artist = sanitize_multiline(fields[0], limit=80)
        title = sanitize_multiline(fields[1], limit=120)
        album = sanitize_multiline(fields[2], limit=80)
        player = sanitize_multiline(fields[3], limit=40)
    return MediaState(
        True,
        playing=label.lower() == "playing",
        status=label,
        title=title,
        artist=artist,
        album=album,
        player=player,
    )


def media_action(action: str, *, notify: bool = False) -> dict[str, Any]:
    normalized = action.strip().lower()
    if normalized not in _MEDIA_ACTIONS:
        raise CopperError(
            "media action must be one of: " + ", ".join(sorted(_MEDIA_ACTIONS)),
            code="invalid-media-action",
        )
    if not have("playerctl"):
        raise CopperError("playerctl is not installed", code="media-unavailable")
    result = run(["playerctl", _MEDIA_ACTIONS[normalized]], timeout=3.0)
    if not result.ok:
        raise CopperError(f"media {normalized} failed: {result.first_line}", code="media-failed")
    state = media_state()
    if notify:
        from .core import notify as send_notification

        if state.available and state.title:
            label = f"{state.artist} — {state.title}" if state.artist else state.title
            send_notification(f"Media: {state.status}", label, icon="media-playback-start-symbolic" if state.playing else "media-playback-pause-symbolic")
        else:
            send_notification("Media", normalized)
    return {"action": normalized, "state": state.as_dict()}


def media_summary(*, max_length: int = 38) -> dict[str, Any]:
    state = media_state()
    if not state.available or not state.title:
        return {
            "text": "",
            "tooltip": state.detail or "No media player",
            "class": "stopped",
            "state": state.as_dict(),
        }
    label = f"{state.artist} — {state.title}" if state.artist else state.title
    glyph = "▶" if state.playing else "⏸"
    text = f"{glyph} {label}"
    if len(text) > max_length:
        text = text[: max(1, max_length - 1)].rstrip() + "…"
    tooltip_lines = [state.title]
    if state.artist:
        tooltip_lines.append(state.artist)
    if state.album:
        tooltip_lines.append(state.album)
    tooltip_lines.append(f"{state.status} · {state.player or 'player'}")
    tooltip_lines.append("Click to play/pause · scroll to change track")
    return {
        "text": text,
        "tooltip": "\n".join(tooltip_lines),
        "class": "playing" if state.playing else "paused",
        "state": state.as_dict(),
    }


# ---------------------------------------------------------------------------
# Clipboard history (wl-clipboard + cliphist)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class ClipboardEntry:
    entry_id: int
    preview: str

    def as_dict(self) -> dict[str, Any]:
        return {"id": self.entry_id, "preview": self.preview}


def clipboard_available() -> bool:
    return have("cliphist") and have("wl-copy") and have("wl-paste")


def clipboard_history(limit: int = 20) -> list[ClipboardEntry]:
    if not have("cliphist"):
        raise CopperError("cliphist is not installed", code="clipboard-unavailable")
    bounded = max(1, min(int(limit), 200))
    result = run(["cliphist", "list"], timeout=4.0)
    if not result.ok:
        raise CopperError(f"could not read clipboard history: {result.first_line}", code="clipboard-failed")
    entries: list[ClipboardEntry] = []
    for line in result.stdout.splitlines()[:bounded]:
        if "\t" not in line:
            continue
        raw_id, preview = line.split("\t", 1)
        if not raw_id.strip().isdigit():
            continue
        entries.append(
            ClipboardEntry(
                entry_id=int(raw_id.strip()),
                preview=sanitize_multiline(preview, limit=120),
            )
        )
    return entries


def clipboard_copy(text: str) -> dict[str, Any]:
    if not have("wl-copy"):
        raise CopperError("wl-copy (wl-clipboard) is not installed", code="clipboard-unavailable")
    if not isinstance(text, str):
        raise CopperError("clipboard text must be a string", code="invalid-clipboard")
    if "\x00" in text:
        raise CopperError("clipboard text contains a NUL byte", code="invalid-clipboard")
    if len(text.encode("utf-8", "replace")) > 256 * 1024:
        raise CopperError("clipboard text is larger than 256 KiB", code="clipboard-too-large")
    result = run(["wl-copy"], timeout=4.0, input_text=text)
    if not result.ok:
        raise CopperError(f"could not copy to clipboard: {result.first_line}", code="clipboard-failed")
    return {"copied": True, "bytes": len(text.encode("utf-8"))}


def clipboard_read() -> dict[str, Any]:
    if not have("wl-paste"):
        raise CopperError("wl-paste (wl-clipboard) is not installed", code="clipboard-unavailable")
    result = run(["wl-paste", "--no-newline"], timeout=3.0)
    if not result.ok:
        raise CopperError(f"clipboard is empty or unavailable: {result.first_line}", code="clipboard-empty")
    if len(result.stdout.encode("utf-8", "replace")) > 256 * 1024:
        raise CopperError("clipboard content is larger than 256 KiB", code="clipboard-too-large")
    return {"text": result.stdout}


def clipboard_restore(entry_id: int) -> dict[str, Any]:
    if not have("cliphist") or not have("wl-copy"):
        raise CopperError("clipboard history tools are not installed", code="clipboard-unavailable")
    if isinstance(entry_id, bool) or not isinstance(entry_id, int) or entry_id < 0:
        raise CopperError("clipboard entry id must be a non-negative integer", code="invalid-clipboard-id")
    decoded = run(["cliphist", "decode", str(entry_id)], timeout=4.0)
    if not decoded.ok:
        raise CopperError(f"clipboard entry {entry_id} could not be decoded: {decoded.first_line}", code="clipboard-failed")
    if len(decoded.stdout.encode("utf-8", "replace")) > 256 * 1024:
        raise CopperError("clipboard entry is larger than 256 KiB", code="clipboard-too-large")
    return clipboard_copy(decoded.stdout)


def clipboard_wipe() -> dict[str, Any]:
    if not have("cliphist"):
        raise CopperError("cliphist is not installed", code="clipboard-unavailable")
    result = run(["cliphist", "wipe"], timeout=5.0)
    if not result.ok:
        raise CopperError(f"could not clear clipboard history: {result.first_line}", code="clipboard-failed")
    return {"cleared": True}


def clipboard_summary() -> dict[str, Any]:
    if not have("cliphist"):
        return {"text": "clip off", "tooltip": "cliphist is not installed", "class": "unavailable"}
    try:
        entries = clipboard_history(1)
    except CopperError as exc:
        return {"text": "clip ?", "tooltip": exc.message, "class": "unavailable"}
    if not entries:
        return {"text": "clip 0", "tooltip": "Clipboard history is empty", "class": "empty"}
    return {
        "text": f"clip {entries[0].entry_id}",
        "tooltip": f"Latest clipboard entry:\n{entries[0].preview}",
        "class": "has-history",
    }


# ---------------------------------------------------------------------------
# Idle inhibitor
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class IdleState:
    available: bool
    active: bool
    pid: int | None = None
    until: float | None = None
    minutes_remaining: int | None = None
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "active": self.active,
            "pid": self.pid,
            "until": self.until,
            "minutes_remaining": self.minutes_remaining,
            "detail": self.detail,
        }


def idle_state_path() -> Path:
    return xdg_state_home() / "copper-desktop" / "idle-inhibit.json"


def _read_idle_record() -> dict[str, Any]:
    payload = read_json(idle_state_path(), default={})
    return payload if isinstance(payload, dict) else {}


def _clear_idle_record() -> None:
    try:
        idle_state_path().unlink()
    except OSError:
        pass


def _is_our_inhibitor(pid: int) -> bool:
    args = process_args(pid)
    if not args:
        return False
    joined = " ".join(args)
    return any(Path(arg).name == "systemd-inhibit" for arg in args[:2]) and "Copper Desktop" in joined


def idle_status() -> IdleState:
    if not have("systemd-inhibit"):
        # Still report an active stale record as inactive, but name the tool.
        return IdleState(False, False, detail="systemd-inhibit is not installed")
    record = _read_idle_record()
    if not record:
        return IdleState(True, False)
    raw_pid = record.get("pid")
    if not isinstance(raw_pid, int) or raw_pid <= 1:
        _clear_idle_record()
        return IdleState(True, False)
    if not pid_alive(raw_pid) or not _is_our_inhibitor(raw_pid):
        _clear_idle_record()
        return IdleState(True, False)
    until = record.get("until")
    if isinstance(until, (int, float)) and until > 0 and time.time() >= float(until):
        # The sleep child should have exited at `until`; allow a moment for the
        # inhibitor wrapper to reap, then stop only our verified process.
        try:
            os.kill(raw_pid, signal.SIGTERM)
        except OSError:
            pass
        _clear_idle_record()
        return IdleState(True, False)
    remaining: int | None = None
    if isinstance(until, (int, float)) and until > 0:
        remaining = max(0, int((float(until) - time.time() + 59) // 60))
    return IdleState(True, True, raw_pid, float(until) if isinstance(until, (int, float)) else None, remaining)


def start_idle_inhibitor(minutes: int = 0) -> dict[str, Any]:
    if not have("systemd-inhibit"):
        raise CopperError("systemd-inhibit is not installed", code="idle-unavailable")
    current = idle_status()
    if current.active:
        return {"active": True, "already_active": True, "state": current.as_dict()}
    value = int(minutes)
    if value < 0 or value > 1440:
        raise CopperError("idle duration must be between 0 and 1440 minutes", code="invalid-idle-duration")
    seconds = value * 60 if value > 0 else 2_147_483_647
    until = time.time() + value * 60 if value > 0 else None
    argv = [
        "systemd-inhibit",
        "--what=idle:sleep",
        "--who=Copper Desktop",
        "--why=Copper Desktop idle inhibitor",
        "--mode=block",
        "sleep",
        str(seconds),
    ]
    try:
        process = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
        )
    except FileNotFoundError as exc:
        raise CopperError("systemd-inhibit is not installed", code="idle-unavailable") from exc
    except OSError as exc:
        raise CopperError(f"could not start the idle inhibitor: {exc}", code="idle-failed") from exc
    time.sleep(0.05)
    if process.poll() is not None and process.returncode != 0:
        raise CopperError(
            f"systemd-inhibit exited immediately with status {process.returncode}",
            code="idle-failed",
        )
    ensure_dir(idle_state_path().parent, 0o700)
    record = {
        "pid": process.pid,
        "until": until,
        "started": time.time(),
        "minutes": value,
    }
    atomic_write_text(idle_state_path(), json.dumps(record, indent=2, sort_keys=True) + "\n", mode=0o600)
    return {"active": True, "started": True, "state": idle_status().as_dict()}


def stop_idle_inhibitor() -> dict[str, Any]:
    record = _read_idle_record()
    pid = record.get("pid")
    stopped = False
    if isinstance(pid, int) and pid > 1 and pid_alive(pid) and _is_our_inhibitor(pid):
        try:
            os.kill(pid, signal.SIGTERM)
            stopped = True
        except OSError:
            stopped = False
    _clear_idle_record()
    return {"active": False, "stopped": stopped, "state": idle_status().as_dict()}


def toggle_idle_inhibitor(minutes: int = 0, *, notify: bool = False) -> dict[str, Any]:
    state = idle_status()
    if not state.available:
        raise CopperError(state.detail or "idle inhibition is unavailable", code="idle-unavailable")
    if state.active:
        result = stop_idle_inhibitor()
        result["message"] = "Idle inhibitor off"
    else:
        result = start_idle_inhibitor(minutes)
        result["message"] = (
            f"Idle inhibitor on for {int(minutes)} min" if int(minutes) > 0 else "Idle inhibitor on"
        )
    if notify:
        from .core import notify as send_notification

        send_notification("Idle inhibitor", result["message"], icon="appointment-soon-symbolic")
    return result


def idle_summary() -> dict[str, Any]:
    state = idle_status()
    if not state.available:
        return {"text": "idle ?", "tooltip": state.detail or "Idle inhibitor unavailable", "class": "unavailable"}
    if not state.active:
        return {"text": "idle auto", "tooltip": "Idle inhibition is off\nClick to inhibit idle", "class": "inactive"}
    if state.minutes_remaining is not None:
        text = f"awake {state.minutes_remaining}m"
        tip = f"Idle inhibition active — about {state.minutes_remaining} minute(s) left"
    else:
        text = "awake"
        tip = "Idle inhibition active until toggled off"
    return {"text": text, "tooltip": tip, "class": "active"}


def format_clipboard_history(entries: list[ClipboardEntry]) -> str:
    if not entries:
        return "Clipboard history is empty."
    return "\n".join(f"{entry.entry_id:>6}  {entry.preview}" for entry in entries)


def format_media_state(state: MediaState) -> str:
    if not state.available or not state.title:
        return f"Media: {state.detail or 'nothing playing'}"
    who = f" — {state.artist}" if state.artist else ""
    album = f" ({state.album})" if state.album else ""
    return f"Media: {state.title}{who}{album} [{state.status}]"
