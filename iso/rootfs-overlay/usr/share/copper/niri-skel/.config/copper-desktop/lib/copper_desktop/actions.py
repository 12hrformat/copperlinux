"""Hotkey and panel action dispatcher for Copper Desktop.

Niri binds, Waybar clicks and the control panel all need to perform the same
small set of desktop actions.  Keeping the mapping in one table means a bind
cannot drift into calling an unvalidated shell string, and every action gets
the same error handling and optional failure notification.

Each handler returns a JSON-friendly result dictionary.  ``run_action`` wraps
it into ``{"ok": True, "action": ..., "result": ...}`` or, when a
:class:`CopperError` is raised, ``{"ok": False, "action": ..., "error": ...,
"code": ...}`` and a critical notification if notifications are available.
The CLI turns ``ok=False`` into exit status 1; panel buttons show the error
line in their status area instead of exiting.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Callable

from .core import CopperError, display_path, notify, sanitize_multiline
from .settings import Settings, load_settings

Handler = Callable[[Settings], dict[str, Any]]


@dataclass(frozen=True)
class ActionSpec:
    name: str
    description: str
    category: str
    handler: Handler

    def as_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "description": self.description,
            "category": self.category,
        }


def _action_panel(settings: Settings) -> dict[str, Any]:
    from .session import open_panel

    return open_panel()


def _action_quick_settings(settings: Settings) -> dict[str, Any]:
    from .session import toggle_quick_settings

    return toggle_quick_settings()


def _action_theme_next(settings: Settings) -> dict[str, Any]:
    from .themes import cycle_theme

    return cycle_theme(1, settings=settings)


def _action_theme_prev(settings: Settings) -> dict[str, Any]:
    from .themes import cycle_theme

    return cycle_theme(-1, settings=settings)


def _action_wallpaper_next(settings: Settings) -> dict[str, Any]:
    from .wallpaper import cycle_wallpaper

    return cycle_wallpaper(1, settings=settings, notify_user=True)


def _action_wallpaper_prev(settings: Settings) -> dict[str, Any]:
    from .wallpaper import cycle_wallpaper

    return cycle_wallpaper(-1, settings=settings, notify_user=True)


def _action_notification_center(settings: Settings) -> dict[str, Any]:
    from .desktop_services import toggle_notification_center

    return toggle_notification_center()


def _action_dnd_toggle(settings: Settings) -> dict[str, Any]:
    from .desktop_services import toggle_dnd

    return toggle_dnd(notify=True)


def _action_idle_toggle(settings: Settings) -> dict[str, Any]:
    from .desktop_services import toggle_idle_inhibitor

    minutes = int(settings.get("idle.default_minutes") or 0)
    return toggle_idle_inhibitor(minutes, notify=True)


def _action_power_cycle(settings: Settings) -> dict[str, Any]:
    from .hardware import cycle_power_profile

    result = cycle_power_profile()
    notify("Power profile", str(result.get("current") or "changed"), icon="battery-good-symbolic")
    return result


def _action_calc(settings: Settings) -> dict[str, Any]:
    from .session import open_calculator

    return open_calculator()


def _action_calendar(settings: Settings) -> dict[str, Any]:
    from .session import open_calendar

    return open_calendar()


def _action_hotkeys(settings: Settings) -> dict[str, Any]:
    from .session import open_hotkeys

    return open_hotkeys()


def _action_doctor(settings: Settings) -> dict[str, Any]:
    from .session import open_doctor

    return open_doctor()


def _action_volume_up(settings: Settings) -> dict[str, Any]:
    from .audio import volume_up

    step = float(settings.get("waybar.audio_step") or 5)
    return volume_up(step, notify=True)


def _action_volume_down(settings: Settings) -> dict[str, Any]:
    from .audio import volume_down

    step = float(settings.get("waybar.audio_step") or 5)
    return volume_down(step, notify=True)


def _action_audio_mute(settings: Settings) -> dict[str, Any]:
    from .audio import toggle_mute

    return toggle_mute(notify=True)


def _action_mic_mute(settings: Settings) -> dict[str, Any]:
    from .audio import toggle_mic_mute

    return toggle_mic_mute(notify=True)


def _action_brightness_up(settings: Settings) -> dict[str, Any]:
    from .hardware import brightness_up

    step = float(settings.get("waybar.brightness_step") or 5)
    return brightness_up(step, notify=True)


def _action_brightness_down(settings: Settings) -> dict[str, Any]:
    from .hardware import brightness_down

    step = float(settings.get("waybar.brightness_step") or 5)
    return brightness_down(step, notify=True)


def _media_action(name: str) -> Handler:
    def handler(settings: Settings) -> dict[str, Any]:
        from .desktop_services import media_action

        return media_action(name, notify=True)

    return handler


def _action_wifi_scan(settings: Settings) -> dict[str, Any]:
    from .network import format_wifi_list, scan_wifi

    networks = scan_wifi(rescan=True)
    strongest = networks[0] if networks else None
    if strongest is not None:
        body = f"{len(networks)} network(s) visible; strongest: {strongest.ssid} ({strongest.signal}%)"
    else:
        body = "No Wi-Fi networks were found."
    notify("Wi-Fi scan", body, icon="network-wireless-symbolic")
    return {
        "networks": [network.as_dict() for network in networks[:40]],
        "count": len(networks),
        "table": format_wifi_list(networks),
    }


def _action_wifi_toggle(settings: Settings) -> dict[str, Any]:
    from .network import network_state, set_wifi_enabled

    state = network_state()
    if not state.available:
        raise CopperError(state.detail or "NetworkManager is not available", code="network-unavailable")
    target = not bool(state.wifi_enabled) if state.wifi_enabled is not None else True
    result = set_wifi_enabled(target)
    notify("Wi-Fi on" if target else "Wi-Fi off", icon="network-wireless-symbolic")
    return result


def _action_bluetooth_toggle(settings: Settings) -> dict[str, Any]:
    from .bluetooth import bluetooth_state, set_bluetooth_power

    state = bluetooth_state()
    if not state.available:
        raise CopperError(state.detail or "Bluetooth is not available", code="bluetooth-unavailable")
    target = not state.powered
    result = set_bluetooth_power(target)
    notify("Bluetooth on" if target else "Bluetooth off", icon="bluetooth-symbolic")
    return result


def _action_session(settings: Settings) -> dict[str, Any]:
    from .session import format_session_status, session_status, workspace_brief

    status = session_status()
    summary = workspace_brief(status)
    detail = format_session_status(status)
    notify("Niri session", detail, icon="video-display-symbolic")
    return {"summary": summary, "status": status.as_dict(), "text": detail}


def _action_screenshot(settings: Settings) -> dict[str, Any]:
    from .session import screenshot

    return screenshot("screenshot")


def _action_lock(settings: Settings) -> dict[str, Any]:
    from .session import lock_screen

    result = lock_screen()
    return result


def _action_notifications_reload(settings: Settings) -> dict[str, Any]:
    from .desktop_services import reload_notifications

    return reload_notifications(css=True, notify=False)


ACTION_LIST: tuple[ActionSpec, ...] = (
    ActionSpec("panel", "Open the Copper control centre", "desktop", _action_panel),
    ActionSpec("quick-settings", "Toggle the Copper quick-settings panel", "desktop", _action_quick_settings),
    ActionSpec("theme-next", "Apply the next theme", "appearance", _action_theme_next),
    ActionSpec("theme-prev", "Apply the previous theme", "appearance", _action_theme_prev),
    ActionSpec("wallpaper-next", "Switch to the next wallpaper", "appearance", _action_wallpaper_next),
    ActionSpec("wallpaper-prev", "Switch to the previous wallpaper", "appearance", _action_wallpaper_prev),
    ActionSpec("notification-center", "Toggle the notification centre", "desktop", _action_notification_center),
    ActionSpec("dnd-toggle", "Toggle Do Not Disturb", "desktop", _action_dnd_toggle),
    ActionSpec("notifications-reload", "Reload SwayNC CSS", "desktop", _action_notifications_reload),
    ActionSpec("idle-toggle", "Toggle the idle inhibitor", "power", _action_idle_toggle),
    ActionSpec("power-cycle", "Cycle the power profile", "power", _action_power_cycle),
    ActionSpec("calc", "Open the calculator in a terminal", "desktop", _action_calc),
    ActionSpec("calendar", "Open the calendar agenda in a terminal", "desktop", _action_calendar),
    ActionSpec("hotkeys", "Open the hotkey cheat sheet in a terminal", "desktop", _action_hotkeys),
    ActionSpec("doctor", "Run the desktop doctor in a terminal", "desktop", _action_doctor),
    ActionSpec("volume-up", "Raise the output volume", "media", _action_volume_up),
    ActionSpec("volume-down", "Lower the output volume", "media", _action_volume_down),
    ActionSpec("audio-mute", "Mute or unmute the output", "media", _action_audio_mute),
    ActionSpec("mic-mute", "Mute or unmute the microphone", "media", _action_mic_mute),
    ActionSpec("brightness-up", "Raise the screen brightness", "display", _action_brightness_up),
    ActionSpec("brightness-down", "Lower the screen brightness", "display", _action_brightness_down),
    ActionSpec("media-toggle", "Play or pause the active player", "media", _media_action("play-pause")),
    ActionSpec("media-next", "Skip to the next track", "media", _media_action("next")),
    ActionSpec("media-prev", "Return to the previous track", "media", _media_action("previous")),
    ActionSpec("media-stop", "Stop the active player", "media", _media_action("stop")),
    ActionSpec("wifi-scan", "Scan for Wi-Fi networks and notify the result", "network", _action_wifi_scan),
    ActionSpec("wifi-toggle", "Turn the Wi-Fi radio on or off", "network", _action_wifi_toggle),
    ActionSpec("bluetooth-toggle", "Turn the Bluetooth controller on or off", "network", _action_bluetooth_toggle),
    ActionSpec("session", "Show Niri session status", "desktop", _action_session),
    ActionSpec("screenshot", "Open Niri's screenshot UI", "desktop", _action_screenshot),
    ActionSpec("lock", "Lock the session", "power", _action_lock),
)

ACTIONS: dict[str, ActionSpec] = {spec.name: spec for spec in ACTION_LIST}
CATEGORY_ORDER = ("desktop", "appearance", "media", "display", "network", "power")


def action_names() -> list[str]:
    return sorted(ACTIONS)


def action_spec(name: str) -> ActionSpec:
    key = name.strip().lower()
    if key not in ACTIONS:
        known = ", ".join(action_names())
        raise CopperError(f"unknown action {name!r}; known actions: {known}", code="unknown-action")
    return ACTIONS[key]


def format_action_table() -> str:
    grouped: dict[str, list[ActionSpec]] = {}
    for spec in ACTION_LIST:
        grouped.setdefault(spec.category, []).append(spec)
    lines: list[str] = []
    for category in CATEGORY_ORDER:
        items = grouped.get(category)
        if not items:
            continue
        lines.append(f"{category}:")
        for spec in items:
            lines.append(f"  {spec.name:<20} {spec.description}")
    return "\n".join(lines)


def run_action(
    name: str,
    *,
    settings: Settings | None = None,
    notify_failure: bool = True,
) -> dict[str, Any]:
    """Execute one action and return a structured success/failure record."""

    active = settings if settings is not None else load_settings()
    try:
        spec = action_spec(name)
    except CopperError as exc:
        return {"ok": False, "action": name, "error": exc.message, "code": exc.code}
    try:
        result = spec.handler(active)
    except CopperError as exc:
        message = sanitize_multiline(exc.message, limit=200)
        if notify_failure:
            notify(f"Action failed: {spec.name}", message, urgency="critical", icon="dialog-error-symbolic")
        return {"ok": False, "action": spec.name, "error": message, "code": exc.code}
    except Exception as exc:  # keep a hotkey from crashing the whole dispatcher
        message = sanitize_multiline(f"unexpected {type(exc).__name__}: {exc}", limit=200)
        if notify_failure:
            notify(f"Action failed: {spec.name}", message, urgency="critical", icon="dialog-error-symbolic")
        return {"ok": False, "action": spec.name, "error": message, "code": "unexpected-error"}
    return {
        "ok": True,
        "action": spec.name,
        "description": spec.description,
        "category": spec.category,
        "result": result,
    }


def is_available(name: str) -> bool:
    return name.strip().lower() in ACTIONS


def action_help(name: str) -> str:
    spec = action_spec(name)
    return f"{spec.name} ({spec.category}): {spec.description}"
