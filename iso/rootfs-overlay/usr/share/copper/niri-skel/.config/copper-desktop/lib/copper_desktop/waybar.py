"""Custom Waybar module producers for Copper Desktop.

Waybar runs a custom module's ``exec`` command on its interval (or whenever
it prints a line if no interval is configured) and expects one JSON object on
stdout with fields such as ``text``, ``tooltip``, ``class``, ``alt`` and
``percentage``.  Each producer here builds that object from the same safe
backend modules the rest of the suite uses, so the bar never runs a shell
pipeline or parses unchecked command output itself.

The CLI entry point is ``bin/copper-waybar``::

    copper-waybar audio
    copper-waybar notifications
    copper-waybar media
    copper-waybar power
    copper-waybar idle
    copper-waybar clipboard
    copper-waybar vitals
    copper-waybar brightness
    copper-waybar battery
    copper-waybar network
    copper-waybar bluetooth
    copper-waybar list

A failing producer still prints a valid JSON object describing what is
unavailable, so one missing optional daemon never blanks the whole bar.
"""

from __future__ import annotations

import json
from dataclasses import dataclass
from typing import Any, Callable

from .core import CopperError, display_width, sanitize_block, sanitize_multiline, truncate
from .settings import Settings, load_settings

WAYBAR_MODULES = (
    "audio",
    "notifications",
    "media",
    "power",
    "idle",
    "clipboard",
    "vitals",
    "brightness",
    "battery",
    "network",
    "bluetooth",
)


@dataclass(frozen=True)
class ModuleInfo:
    name: str
    title: str
    description: str
    default_interval: int
    click_action: str
    alternate_click_action: str = ""
    scroll_up_action: str = ""
    scroll_down_action: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "title": self.title,
            "description": self.description,
            "interval": self.default_interval,
            "click": self.click_action,
            "alternate_click": self.alternate_click_action,
            "scroll_up": self.scroll_up_action,
            "scroll_down": self.scroll_down_action,
        }


CATALOG: tuple[ModuleInfo, ...] = (
    ModuleInfo(
        "audio",
        "Audio volume",
        "Default sink volume and mute state; scroll or click through Copper actions",
        2,
        "audio-mute",
        alternate_click_action="panel audio",
        scroll_up_action="volume-up",
        scroll_down_action="volume-down",
    ),
    ModuleInfo(
        "notifications",
        "Notifications",
        "SwayNotificationCenter count, Do Not Disturb and inhibit state",
        3,
        "notification-center",
        alternate_click_action="dnd-toggle",
    ),
    ModuleInfo(
        "media",
        "Media player",
        "Now-playing title and artist from the active MPRIS player",
        5,
        "media-toggle",
        alternate_click_action="panel dashboard",
        scroll_up_action="media-prev",
        scroll_down_action="media-next",
    ),
    ModuleInfo(
        "power",
        "Power profile",
        "Current power-profiles-daemon profile",
        15,
        "power-cycle",
        alternate_click_action="panel power",
    ),
    ModuleInfo(
        "idle",
        "Idle inhibitor",
        "Whether Copper's timed or indefinite idle inhibitor is active",
        10,
        "idle-toggle",
        alternate_click_action="panel power",
    ),
    ModuleInfo(
        "clipboard",
        "Clipboard history",
        "Latest clipboard history entry recorded by cliphist",
        10,
        "panel settings",
    ),
    ModuleInfo(
        "vitals",
        "System vitals",
        "One-minute load average and CPU temperature",
        10,
        "panel about",
    ),
    ModuleInfo(
        "brightness",
        "Screen brightness",
        "Backlight percentage from brightnessctl",
        10,
        "brightness-up",
        alternate_click_action="panel power",
        scroll_up_action="brightness-up",
        scroll_down_action="brightness-down",
    ),
    ModuleInfo(
        "battery",
        "Battery",
        "Battery capacity, charging state and power draw",
        30,
        "panel power",
    ),
    ModuleInfo(
        "network",
        "Network",
        "Active NetworkManager connection; click for quick settings, right-click toggles Wi-Fi",
        5,
        "quick-settings",
        alternate_click_action="wifi-toggle",
    ),
    ModuleInfo(
        "bluetooth",
        "Bluetooth",
        "Bluetooth controller state and the connected device, if any",
        15,
        "bluetooth-toggle",
        alternate_click_action="panel bluetooth",
    ),
)

_CATALOG_BY_NAME: dict[str, ModuleInfo] = {info.name: info for info in CATALOG}

# Waybar's JSON protocol treats these as optional extras; keeping every
# producer to this shape means CSS rules and tests can rely on them.
_REQUIRED_DEFAULTS: dict[str, Any] = {"text": "", "tooltip": "", "class": "", "alt": ""}


def module_catalog() -> list[dict[str, Any]]:
    return [info.as_dict() for info in CATALOG]


def module_info(name: str) -> ModuleInfo:
    key = name.strip().lower()
    if key not in _CATALOG_BY_NAME:
        known = ", ".join(WAYBAR_MODULES)
        raise CopperError(f"unknown Waybar module {name!r}; known modules: {known}", code="unknown-module")
    return _CATALOG_BY_NAME[key]


def _ensure_shape(payload: dict[str, Any], *, name: str) -> dict[str, Any]:
    result: dict[str, Any] = dict(_REQUIRED_DEFAULTS)
    for key, value in payload.items():
        if key in ("text", "tooltip", "class", "alt"):
            result[key] = sanitize_block(value, limit=1024) if key == "tooltip" else sanitize_multiline(value, limit=256)
        elif key in ("percentage", "value"):
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                result[key] = value
        else:
            result[key] = value
    if not result.get("text"):
        # An empty text hides the module in Waybar, which is valid while
        # something optional is absent; keep the class so tooltip-only
        # modules can still be styled if shown.
        result["text"] = ""
    result["name"] = name
    # Drop keys Waybar doesn't use for a custom module except harmless metadata.
    allowed = {"text", "tooltip", "class", "alt", "percentage", "name"}
    return {key: result[key] for key in allowed if key in result and result[key] != "" or key in ("text", "tooltip", "class", "alt", "name")}


def _error_payload(name: str, exc: CopperError) -> dict[str, Any]:
    message = sanitize_multiline(exc.message, limit=160)
    return {
        "text": "",
        "tooltip": f"{name}: {message}",
        "class": "unavailable",
        "alt": "unavailable",
        "name": name,
    }


def _audio(settings: Settings) -> dict[str, Any]:
    from .audio import audio_summary

    payload = audio_summary(show_percent=bool(settings.get("waybar.show_percent")))
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
        "percentage": payload.get("percentage", 0),
    }


def _notifications(settings: Settings) -> dict[str, Any]:
    from .desktop_services import notification_summary

    payload = notification_summary()
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


def _media(settings: Settings) -> dict[str, Any]:
    from .desktop_services import media_summary

    payload = media_summary()
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


def _power(settings: Settings) -> dict[str, Any]:
    from .hardware import power_profile_summary

    payload = power_profile_summary()
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


def _idle(settings: Settings) -> dict[str, Any]:
    from .desktop_services import idle_summary

    payload = idle_summary()
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


def _clipboard(settings: Settings) -> dict[str, Any]:
    from .desktop_services import clipboard_summary

    payload = clipboard_summary()
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


def _vitals(settings: Settings) -> dict[str, Any]:
    from .hardware import vitals_summary

    payload = vitals_summary()
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


def _brightness(settings: Settings) -> dict[str, Any]:
    from .hardware import brightness_state

    state = brightness_state()
    if not state.available:
        return {
            "text": "",
            "tooltip": f"Brightness: {state.detail or 'unavailable'}",
            "class": "unavailable",
            "alt": "unavailable",
        }
    text = f"sun {state.percent}%" if settings.get("panel.compact") else f"{state.percent}%"
    return {
        "text": text,
        "tooltip": f"Brightness {state.percent}% · {state.device}\nScroll to adjust · click for more",
        "class": "critical" if state.percent <= 5 else ("low" if state.percent <= 20 else "normal"),
        "alt": f"brightness {state.percent}%",
        "percentage": state.percent,
    }


def _battery(settings: Settings) -> dict[str, Any]:
    from .hardware import battery_summary

    payload = battery_summary()
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


def _network(settings: Settings) -> dict[str, Any]:
    from .network import network_summary

    interface = str(settings.get("waybar.network_interface") or "").strip() or None
    payload = network_summary(interface)
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


def _bluetooth(settings: Settings) -> dict[str, Any]:
    from .bluetooth import bluetooth_summary

    payload = bluetooth_summary()
    return {
        "text": payload["text"],
        "tooltip": payload["tooltip"],
        "class": payload["class"],
        "alt": payload["class"],
    }


_PRODUCERS: dict[str, Callable[[Settings], dict[str, Any]]] = {
    "audio": _audio,
    "notifications": _notifications,
    "media": _media,
    "power": _power,
    "idle": _idle,
    "clipboard": _clipboard,
    "vitals": _vitals,
    "brightness": _brightness,
    "battery": _battery,
    "network": _network,
    "bluetooth": _bluetooth,
}


def render_module(name: str, *, settings: Settings | None = None) -> dict[str, Any]:
    """Return the JSON-ready Waybar payload for one custom module."""

    info = module_info(name)
    active = settings if settings is not None else load_settings()
    producer = _PRODUCERS[info.name]
    try:
        payload = producer(active)
    except CopperError as exc:
        payload = _error_payload(info.name, exc)
    except Exception as exc:  # defensive: a bar module must still emit JSON
        payload = _error_payload(info.name, CopperError(f"unexpected {type(exc).__name__}: {exc}"))
    return _ensure_shape(payload, name=info.name)


def render_all(*, settings: Settings | None = None) -> dict[str, dict[str, Any]]:
    active = settings if settings is not None else load_settings()
    return {name: render_module(name, settings=active) for name in WAYBAR_MODULES}


def module_json(name: str, *, settings: Settings | None = None) -> str:
    """Serialise one module in the compact single-line form Waybar reads."""

    payload = render_module(name, settings=settings)
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"


def module_text(payload: dict[str, Any]) -> str:
    """Human-readable one-line rendering used by tests and ``--text``."""

    text = str(payload.get("text") or "").strip()
    css_class = str(payload.get("class") or "").strip()
    tooltip = str(payload.get("tooltip") or "").strip().splitlines()
    first_tip = tooltip[0] if tooltip else ""
    if text and first_tip:
        return f"{text}  [{css_class}]  {first_tip}"
    if text:
        return f"{text}  [{css_class}]"
    return f"(hidden)  [{css_class}]  {first_tip}"


def format_catalog() -> str:
    rows = ["module         interval  click          description"]
    for info in CATALOG:
        rows.append(
            f"{info.name:<14} {info.default_interval:>7}s  {info.click_action:<14} {info.description}"
        )
    return "\n".join(rows)


def config_module_specs(*, settings: Settings | None = None) -> dict[str, dict[str, Any]]:
    """Return suggested ``custom/<module>`` config fragments for Waybar.

    The shipped ``config.jsonc`` is maintained by hand, but this helper gives
    documentation and tests a single authoritative description of the exec,
    interval and click wiring for each module.
    """

    active = settings if settings is not None else load_settings()
    bin_dir = "~/.config/copper-desktop/bin"
    specs: dict[str, dict[str, Any]] = {}
    for info in CATALOG:
        entry: dict[str, Any] = {
            "exec": f"{bin_dir}/copper-waybar {info.name}",
            "interval": info.default_interval,
            "restart-interval": 5,
            "return-type": "json",
            "on-click": f"{bin_dir}/copper-hub action {info.click_action}",
        }
        if info.alternate_click_action:
            entry["on-click-right"] = f"{bin_dir}/copper-hub action {info.alternate_click_action}"
        if info.scroll_up_action:
            entry["on-scroll-up"] = f"{bin_dir}/copper-hub action {info.scroll_up_action}"
        if info.scroll_down_action:
            entry["on-scroll-down"] = f"{bin_dir}/copper-hub action {info.scroll_down_action}"
        specs[f"custom/{info.name}"] = entry
    return specs
