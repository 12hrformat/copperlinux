"""Copper Control Centre: a curses panel over the session's modules.

The panel is a single-process, keyboard-driven dashboard.  It has no daemon
of its own and writes nothing until an action is activated; status is probed
when a tab is opened or refreshed.  Every page is represented as data
(:class:`Page` and :class:`Row`) before it is drawn, which gives three
benefits:

* ``copper-hub panel --snapshot`` can render every page as plain text for
  tests, screenshots, accessibility tools and non-interactive terminals;
* curses drawing code only deals with bounded strings and never calls a
  backend itself;
* actions go through :func:`execute_action`, the same dispatcher the CLI and
  hotkeys use, so a panel button cannot bypass validation.

Keyboard controls
-----------------
``q`` quit · ``Tab``/``l``/``→`` next tab · ``Shift-Tab``/``h``/``←`` previous
``1``–``9`` jump to tab · ``↑``/``↓`` or ``j``/``k`` move selection
``PgUp``/``PgDn``/``Home``/``End`` scroll · ``Enter`` activate the selected
action · ``+``/``-`` step the selected numeric setting · ``r`` refresh
``?`` toggle help · ``y``/``n`` answer a confirmation prompt.
"""

from __future__ import annotations

try:
    import curses
except ImportError:  # pragma: no cover - text snapshots work without curses
    curses = None  # type: ignore[assignment]
import os
import platform
import sys
import textwrap
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable

from . import __version__ as SUITE_VERSION
from .core import (
    APP_NAME,
    CopperError,
    display_path,
    display_width,
    have,
    pad,
    sanitize_block,
    sanitize_multiline,
    suite_config_dir,
    suite_root,
    truncate,
    xdg_config_home,
    xdg_state_home,
)
from .settings import FIELDS, Settings, load_settings

TAB_ORDER = (
    "dashboard",
    "themes",
    "wallpapers",
    "audio",
    "network",
    "bluetooth",
    "power",
    "settings",
    "about",
)
TAB_TITLES = {
    "dashboard": "Dashboard",
    "themes": "Themes",
    "wallpapers": "Wallpapers",
    "audio": "Audio",
    "network": "Network",
    "bluetooth": "Bluetooth",
    "power": "Power",
    "settings": "Settings",
    "about": "About",
}


@dataclass(frozen=True)
class Row:
    kind: str  # info | action | heading
    label: str
    value: str = ""
    detail: str = ""
    action: dict[str, Any] | None = None
    tone: str = ""  # "" | ok | warn | error | muted

    @property
    def selectable(self) -> bool:
        return self.kind == "action" and self.action is not None


@dataclass
class Page:
    tab: str
    title: str
    subtitle: str = ""
    rows: list[Row] = field(default_factory=list)
    footer: str = ""


@dataclass(frozen=True)
class ActionResult:
    message: str
    ok: bool = True
    needs_confirm: bool = False
    refresh: bool = True
    jump_tab: str | None = None
    confirm_prompt: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "message": self.message,
            "ok": self.ok,
            "needs_confirm": self.needs_confirm,
            "refresh": self.refresh,
            "jump_tab": self.jump_tab,
        }


# ---------------------------------------------------------------------------
# Page builders
# ---------------------------------------------------------------------------

_CACHE_KEYS: dict[str, Any] = {}


def _safe_status_text(function: Callable[[], str], fallback: str) -> tuple[str, str]:
    """Return ``(status, tone)`` for a possibly failing status probe."""

    try:
        return function(), ""
    except CopperError as exc:
        return exc.message, "warn"
    except Exception as exc:  # a broken optional daemon must not break the page
        return sanitize_multiline(f"{type(exc).__name__}: {exc}"), "warn"


def _page_dashboard(settings: Settings) -> Page:
    from .audio import audio_state
    from .bluetooth import bluetooth_state
    from .desktop_services import idle_status, media_state, notification_state
    from .hardware import battery_state, brightness_state, power_profile_state, system_vitals
    from .network import network_state
    from .session import session_status, workspace_brief
    from .themes import current_theme_id, theme_accessibility, get_theme
    from .wallpaper import current_wallpaper

    page = Page("dashboard", "Dashboard", "Everything at a glance; Enter runs the highlighted quick action.")
    page.rows.append(Row("heading", "Quick actions"))
    quick = [
        ("Switch theme", "theme-next", "Cycle to the next desktop theme"),
        ("Switch wallpaper", "wallpaper-next", "Cycle to the next wallpaper"),
        ("Do Not Disturb", "dnd-toggle", "Toggle SwayNC Do Not Disturb"),
        ("Idle inhibitor", "idle-toggle", "Inhibit idle for the default duration or release it"),
        ("Power profile", "power-cycle", "Cycle power-saver / balanced / performance"),
        ("Reload notifications", "notifications-reload", "Ask SwayNC to reload its CSS"),
        ("Take screenshot", "screenshot", "Open Niri's screenshot UI"),
        ("Run doctor", "doctor", "Open the doctor in a terminal window"),
    ]
    for label, action_name, detail in quick:
        page.rows.append(Row("action", label, action_name, detail, {"type": "action", "name": action_name}))

    page.rows.append(Row("heading", "Session"))
    status = session_status()
    page.rows.append(Row("info", "Niri", "running" if status.available else "unavailable", workspace_brief(status), tone="" if status.available else "muted"))
    if status.available:
        page.rows.append(Row("info", "Compositor", status.version or "unknown", status.detail))
        page.rows.append(Row("info", "Outputs", str(len(status.outputs)), ", ".join(status.outputs)))
        focused = next((item for item in status.workspaces if item.focused), None)
        page.rows.append(Row("info", "Workspace", (focused.name or f"#{focused.idx}") if focused else "none", focused.output if focused else ""))
        page.rows.append(Row("info", "Focused window", status.focused.label() if status.focused else "(nothing)", ""))

    page.rows.append(Row("heading", "Look and feel"))
    theme_id = current_theme_id(settings)
    try:
        theme = get_theme(theme_id)
        contrast = theme_accessibility(theme)
        tone = "warn" if contrast["problems"] else "ok"
        page.rows.append(Row("info", "Theme", theme.name, theme.description, tone=tone))
    except CopperError as exc:
        page.rows.append(Row("info", "Theme", theme_id, exc.message, tone="warn"))
    wallpaper = current_wallpaper(settings)
    page.rows.append(
        Row(
            "info",
            "Wallpaper",
            wallpaper.name if wallpaper else "default",
            display_path(wallpaper.path) if wallpaper else "startniri's default image",
        )
    )

    page.rows.append(Row("heading", "Status"))
    try:
        audio = audio_state()
        page.rows.append(
            Row(
                "info",
                "Audio",
                f"{audio.volume_percent}%{' muted' if audio.muted else ''}" if audio.available else "unavailable",
                audio.detail or (f"via {audio.backend}" if audio.available else ""),
                tone="" if audio.available else "muted",
            )
        )
    except CopperError as exc:
        page.rows.append(Row("info", "Audio", "unavailable", exc.message, tone="muted"))
    try:
        notifications = notification_state()
        if notifications.available:
            value = f"{notifications.count} waiting" + (" · DND" if notifications.dnd else "")
            detail = "Do Not Disturb is on" if notifications.dnd else "Click on the bar bell for the centre"
            page.rows.append(Row("info", "Notifications", value, detail, tone="warn" if notifications.dnd else ""))
        else:
            page.rows.append(Row("info", "Notifications", "unavailable", notifications.detail, tone="muted"))
    except CopperError as exc:
        page.rows.append(Row("info", "Notifications", "unavailable", exc.message, tone="muted"))
    media = media_state()
    page.rows.append(
        Row(
            "info",
            "Media",
            media.title if media.available and media.title else "nothing playing",
            (f"{media.artist} — {media.status}" if media.artist else media.status) if media.available else media.detail,
            tone="" if media.available and media.playing else "muted",
        )
    )
    net = network_state()
    page.rows.append(
        Row(
            "info",
            "Network",
            (net.connection or net.interface) if net.connected else ("offline" if net.available else "unavailable"),
            f"{net.kind} · {'connected' if net.connected else 'not connected'}" if net.available else net.detail,
            tone="ok" if net.connected else ("warn" if net.available else "muted"),
        )
    )
    bt = bluetooth_state()
    if bt.available:
        connected = [device.name for device in bt.devices if device.connected]
        value = ("on: " + ", ".join(connected)) if connected else ("on" if bt.powered else "off")
        page.rows.append(Row("info", "Bluetooth", value[:44], bt.detail or f"{len(bt.devices)} paired device(s)", tone="" if bt.powered else "muted"))
    else:
        page.rows.append(Row("info", "Bluetooth", "unavailable", bt.detail, tone="muted"))
    battery = battery_state()
    if battery.available and battery.present and battery.capacity is not None:
        page.rows.append(Row("info", "Battery", f"{battery.capacity}%", f"{battery.status} · AC {'online' if battery.ac_online else 'offline'}" if battery.ac_online is not None else battery.status))
    else:
        page.rows.append(Row("info", "Battery", "AC", battery.detail or "no battery"))
    brightness = brightness_state()
    page.rows.append(
        Row(
            "info",
            "Brightness",
            f"{brightness.percent}%" if brightness.available else "n/a",
            brightness.device if brightness.available else brightness.detail,
            tone="" if brightness.available else "muted",
        )
    )
    profile = power_profile_state()
    page.rows.append(Row("info", "Power profile", profile.current if profile.available else "n/a", profile.detail or "power-profiles-daemon", tone="" if profile.available else "muted"))
    idle = idle_status()
    if idle.available:
        page.rows.append(Row("info", "Idle inhibitor", "active" if idle.active else "off", f"{idle.minutes_remaining} min left" if idle.active and idle.minutes_remaining is not None else "toggle with the quick action above"))
    else:
        page.rows.append(Row("info", "Idle inhibitor", "unavailable", idle.detail, tone="muted"))
    vitals = system_vitals()
    load = vitals.get("load") or [0.0, 0.0, 0.0]
    page.rows.append(
        Row(
            "info",
            "System",
            f"load {load[0]:.2f} · mem {vitals.get('memory_percent', 0)}%",
            f"{vitals.get('hostname') or 'host'} · disk / {vitals.get('disk_percent', 0)}% used",
        )
    )
    page.footer = f"{len(page.rows)} rows · r refreshes every probe"
    return page


def _page_themes(settings: Settings) -> Page:
    from .themes import (
        current_theme_id,
        discover_themes,
        sorted_themes,
        theme_accessibility,
        verify_shipped_themes,
    )

    page = Page("themes", "Themes", "Enter applies a theme to Niri, Waybar and notifications.")
    current = current_theme_id(settings)
    themes, warnings = discover_themes()
    ordered = sorted_themes(themes)
    for warning in warnings[:4]:
        page.rows.append(Row("info", "warning", "", warning, tone="warn"))
    try:
        verified = verify_shipped_themes()
        page.rows.append(Row("info", "Shipped", f"{verified['count']} valid", "Strict layout-only KDL validation passed", tone="ok"))
    except CopperError as exc:
        page.rows.append(Row("info", "Shipped", "invalid", exc.message, tone="error"))
    page.rows.append(Row("heading", "Available themes"))
    for theme in ordered:
        marker = "current" if theme.id == current else ""
        contrast = theme_accessibility(theme)
        tone = "warn" if contrast["problems"] else ""
        source = "user override" if theme.source.startswith("user:") else "shipped"
        detail = f"{theme.description}  [{theme.variant} · {source} · accent {theme.accent}]"
        if contrast["problems"]:
            detail += "  contrast: " + "; ".join(contrast["problems"])
        page.rows.append(
            Row(
                "action",
                f"{theme.name} ({theme.id})",
                marker,
                detail,
                {"type": "theme", "id": theme.id},
                tone=tone,
            )
        )
    page.footer = "Applying a theme rewrites ~/.config/niri/copper-theme.kdl and generated colours"
    return page


def _page_wallpapers(settings: Settings) -> Page:
    from .wallpaper import (
        WALLPAPER_MODES,
        current_wallpaper,
        format_wallpaper_list,
        list_wallpapers,
    )

    page = Page("wallpapers", "Wallpapers", "Enter sets the live swaybg background and remembers it.")
    wallpapers = list_wallpapers()
    current = current_wallpaper(settings)
    mode = str(settings.get("wallpaper.mode") or "fill")
    current_mode_index = WALLPAPER_MODES.index(mode) if mode in WALLPAPER_MODES else 0
    page.rows.append(
        Row(
            "action",
            "Scaling mode",
            mode,
            "Cycle fill / fit / stretch / center / tile (applies on the next wallpaper change)",
            {"type": "wallpaper-mode", "delta": 1},
        )
    )
    page.rows.append(
        Row(
            "action",
            "Next wallpaper",
            "",
            "Apply the next image in the list",
            {"type": "wallpaper-next"},
        )
    )
    page.rows.append(Row("heading", f"Wallpapers ({len(wallpapers)})"))
    if not wallpapers:
        page.rows.append(
            Row(
                "info",
                "No wallpapers",
                "",
                "Add PNG/JPEG/WebP images to ~/Pictures/Wallpapers or ~/Pictures",
                tone="warn",
            )
        )
    for index, item in enumerate(wallpapers, start=1):
        is_current = False
        if current is not None:
            try:
                is_current = current.path.resolve() == item.path.resolve()
            except OSError:
                is_current = current.path == item.path
        detail = f"{display_path(item.path)} · {item.size / 1024:.0f} KiB"
        page.rows.append(
            Row(
                "action",
                f"{index:>2}. {item.name}",
                "current" if is_current else "",
                detail,
                {"type": "wallpaper", "spec": str(item.path)},
            )
        )
    page.footer = f"Wallpaper mode is {mode} (choice {current_mode_index + 1} of {len(WALLPAPER_MODES)}) · {format_wallpaper_list([])}" if not wallpapers else f"Wallpaper mode: {mode} · {len(wallpapers)} image(s)"
    return page


def _page_audio(settings: Settings) -> Page:
    from .audio import audio_state, audio_summary

    page = Page("audio", "Audio", "Volume controls use PipeWire (wpctl) or PulseAudio (pactl).")
    state = audio_state()
    summary = audio_summary(show_percent=True)
    step = int(settings.get("waybar.audio_step") or 5)
    page.rows.append(Row("info", "Backend", state.backend if state.available else "unavailable", state.detail or f"via {state.backend}", tone="" if state.available else "warn"))
    page.rows.append(Row("info", "Output", f"{state.volume_percent}%" if state.available else "n/a", "muted" if state.muted else ("live" if state.available else ""), tone="warn" if state.muted else ""))
    page.rows.append(Row("info", "Bar text", summary["text"], summary["tooltip"].replace("\n", " · ")))
    page.rows.append(Row("heading", "Controls"))
    page.rows.append(Row("action", "Raise volume", f"+{step}%", "Increase the default sink volume", {"type": "action", "name": "volume-up"}))
    page.rows.append(Row("action", "Lower volume", f"-{step}%", "Decrease the default sink volume", {"type": "action", "name": "volume-down"}))
    page.rows.append(Row("action", "Toggle mute", "mute", "Mute or unmute the default sink", {"type": "action", "name": "audio-mute"}))
    page.rows.append(Row("action", "Toggle microphone mute", "mic", "Mute or unmute the default source", {"type": "action", "name": "mic-mute"}))
    page.rows.append(Row("info", "Step", f"{step}%", "Change waybar.audio_step with copper-hub settings set"))
    page.footer = "Scroll on the Waybar audio module also uses the configured step"
    return page


def _page_network(settings: Settings) -> Page:
    from .network import network_state

    page = Page("network", "Network", "NetworkManager devices, Wi-Fi radio and connections.")
    state = network_state()
    if not state.available:
        page.rows.append(Row("info", "NetworkManager", "unavailable", state.detail, tone="warn"))
        return page
    wifi_label = "unknown" if state.wifi_enabled is None else ("on" if state.wifi_enabled else "off")
    page.rows.append(Row("info", "Connected", "yes" if state.connected else "no", f"{state.kind or 'link'} {state.interface} · {state.connection}".strip(), tone="ok" if state.connected else "warn"))
    page.rows.append(Row("info", "Wi-Fi radio", wifi_label, "nmcli radio wifi", tone="" if state.wifi_enabled else "muted"))
    page.rows.append(Row("heading", "Devices"))
    if not state.devices:
        page.rows.append(Row("info", "Devices", "none", state.detail or "NetworkManager reported no devices"))
    for device in state.devices:
        page.rows.append(Row("info", device.device, f"{device.kind} · {device.state}", device.connection if device.connection and device.connection != "--" else ""))
    page.rows.append(Row("heading", "Controls"))
    page.rows.append(Row("action", "Toggle Wi-Fi radio", wifi_label, "Turn the Wi-Fi radio on or off", {"type": "action", "name": "wifi-toggle"}))
    page.rows.append(Row("action", "Scan for Wi-Fi", "scan", "Run nmcli with --rescan yes and summarise the strongest networks", {"type": "wifi-scan"}))
    last_scan = _CACHE_KEYS.get("wifi_scan")
    if isinstance(last_scan, list) and last_scan:
        page.rows.append(Row("heading", "Last scan"))
        for item in last_scan[:12]:
            if not isinstance(item, dict):
                continue
            marker = "in use" if item.get("in_use") else ""
            page.rows.append(
                Row(
                    "info",
                    str(item.get("ssid", "?")),
                    f"{item.get('signal', 0)}% · {item.get('security', 'open')}",
                    marker,
                )
            )
    page.rows.append(Row("info", "Interactive connect", "CLI", "Use copper-hub network scan / connect; passwords are sent on stdin", tone="muted"))
    page.footer = f"{len(state.devices)} device(s) · nmcli terse output parsed with escapes"
    return page


def _page_bluetooth(settings: Settings) -> Page:
    from .bluetooth import bluetooth_state

    page = Page("bluetooth", "Bluetooth", "BlueZ controller and paired devices.")
    state = bluetooth_state()
    if not state.available:
        page.rows.append(Row("info", "Bluetooth", "unavailable", state.detail, tone="warn"))
        return page
    page.rows.append(Row("info", "Controller", "on" if state.powered else "off", state.alias or state.address or "no controller detail", tone="ok" if state.powered else "muted"))
    page.rows.append(Row("info", "Discoverable", "yes" if state.discoverable else "no", f"discovering: {'yes' if state.discovering else 'no'}"))
    page.rows.append(Row("heading", "Devices"))
    if not state.devices:
        page.rows.append(Row("info", "Paired devices", "none", "Pair a device with bluetoothctl or the desktop settings"))
    for device in state.devices:
        flags: list[str] = []
        if device.connected:
            flags.append("connected")
        if device.trusted:
            flags.append("trusted")
        if device.battery is not None:
            flags.append(f"battery {device.battery}%")
        if device.connected:
            action = {"type": "bluetooth-disconnect", "address": device.address}
            hint = "Enter disconnects"
        else:
            action = {"type": "bluetooth-connect", "address": device.address}
            hint = "Enter connects"
        page.rows.append(
            Row(
                "action",
                device.name,
                " · ".join(flags) or "idle",
                f"{device.address} · {hint}",
                action,
                tone="ok" if device.connected else "",
            )
        )
    page.rows.append(Row("heading", "Controls"))
    page.rows.append(Row("action", "Toggle Bluetooth power", "on" if state.powered else "off", "Turn the controller on or off", {"type": "action", "name": "bluetooth-toggle"}))
    page.rows.append(Row("action", "Scan for devices", "6s", "Run a bounded bluetoothctl scan and cache the discovered devices", {"type": "bluetooth-scan"}))
    last_scan = _CACHE_KEYS.get("bluetooth_scan")
    if isinstance(last_scan, list) and last_scan:
        page.rows.append(Row("heading", "Last scan"))
        for item in last_scan[:12]:
            if not isinstance(item, dict):
                continue
            page.rows.append(Row("info", str(item.get("name", "?")), str(item.get("address", "")), "paired" if item.get("paired") else "discovered"))
    page.footer = f"{len(state.devices)} paired device(s) · MAC addresses are validated before use"
    return page


def _page_power(settings: Settings) -> Page:
    from .desktop_services import idle_status
    from .hardware import battery_state, brightness_state, power_profile_state, system_vitals
    from .session import power_menu_entries

    page = Page("power", "Power", "Battery, brightness, performance profiles, idle inhibition and session exit.")
    battery = battery_state()
    if battery.available and battery.present:
        page.rows.append(Row("info", "Battery", f"{battery.capacity}%" if battery.capacity is not None else "n/a", f"{battery.status} · AC {'online' if battery.ac_online else 'offline'}" if battery.ac_online is not None else battery.status))
        if battery.power_now:
            page.rows.append(Row("info", "Power draw", f"{battery.power_now:.2f} W", f"cycles: {battery.cycles if battery.cycles is not None else 'unknown'}"))
    else:
        page.rows.append(Row("info", "Battery", "AC", battery.detail or "no battery present"))
    brightness = brightness_state()
    page.rows.append(Row("info", "Brightness", f"{brightness.percent}%" if brightness.available else "n/a", brightness.device if brightness.available else brightness.detail, tone="" if brightness.available else "muted"))
    step = int(settings.get("waybar.brightness_step") or 5)
    page.rows.append(Row("action", "Brightness up", f"+{step}%", "Raise the backlight", {"type": "action", "name": "brightness-up"}))
    page.rows.append(Row("action", "Brightness down", f"-{step}%", "Lower the backlight", {"type": "action", "name": "brightness-down"}))
    profile = power_profile_state()
    page.rows.append(Row("heading", "Performance"))
    if profile.available:
        page.rows.append(Row("info", "Current profile", profile.current, "available: " + ", ".join(profile.profiles)))
        page.rows.append(Row("action", "Cycle power profile", "next", "Switch to the next profile offered by power-profiles-daemon", {"type": "action", "name": "power-cycle"}))
        for candidate in profile.profiles:
            if candidate == profile.current:
                continue
            page.rows.append(Row("action", f"Set {candidate}", "set", f"Switch the system power profile to {candidate}", {"type": "power-profile", "profile": candidate}))
    else:
        page.rows.append(Row("info", "Power profiles", "unavailable", profile.detail, tone="muted"))
    page.rows.append(Row("heading", "Idle inhibitor"))
    idle = idle_status()
    if idle.available:
        value = "active" if idle.active else "off"
        detail = f"{idle.minutes_remaining} min remaining" if idle.active and idle.minutes_remaining is not None else ("systemd-inhibit blocks idle and sleep" if not idle.active else "active until toggled off")
        page.rows.append(Row("info", "Idle inhibitor", value, detail, tone="ok" if idle.active else ""))
        default_minutes = int(settings.get("idle.default_minutes") or 30)
        page.rows.append(Row("action", "Toggle inhibitor", f"{default_minutes} min" if not idle.active else "off", "Start a timed inhibitor or stop the active one", {"type": "action", "name": "idle-toggle"}))
        page.rows.append(Row("action", "Inhibit until turned off", "indefinite", "Start an inhibitor with no timeout", {"type": "idle", "op": "on", "minutes": 0}))
        if idle.active:
            page.rows.append(Row("action", "Stop idle inhibitor", "off", "Terminate Copper's verified systemd-inhibit child", {"type": "idle", "op": "off"}))
    else:
        page.rows.append(Row("info", "Idle inhibitor", "unavailable", idle.detail, tone="muted"))
    vitals = system_vitals()
    page.rows.append(Row("heading", "System vitals"))
    page.rows.append(Row("info", "Load", " ".join(f"{value:.2f}" for value in (vitals.get("load") or [0, 0, 0])), f"memory {vitals.get('memory_percent', 0)}% · disk / {vitals.get('disk_percent', 0)}%"))
    page.rows.append(Row("info", "Temperature", f"{vitals['temperature_c']} °C" if vitals.get("temperature_c") is not None else "n/a", f"uptime {int(vitals.get('uptime_seconds', 0)) // 60} min"))
    page.rows.append(Row("heading", "Session"))
    for entry in power_menu_entries():
        danger = bool(entry.get("danger"))
        hint = entry["description"]
        if entry.get("confirm") and settings.get("panel.confirm_power"):
            hint += " · asks for confirmation"
        page.rows.append(
            Row(
                "action",
                str(entry["label"]),
                "power",
                hint,
                {"type": "power", "id": entry["id"]},
                tone="error" if danger else "",
            )
        )
    page.footer = "Power changes ask for y/n confirmation unless panel.confirm_power is off"
    return page


def _setting_step(key: str) -> int:
    if key == "clipboard.history_limit":
        return 10
    if key == "waybar.audio_step":
        return 1
    if key == "waybar.brightness_step":
        return 1
    if key in ("panel.refresh_seconds", "idle.default_minutes", "notifications.timeout_seconds"):
        return 1
    return 1


def _page_settings(settings: Settings) -> Page:
    page = Page("settings", "Settings", "Enter toggles or cycles a setting; + and - step numbers; r resets the highlighted setting.")
    page.rows.append(
        Row(
            "info",
            "File",
            display_path(settings.path),
            "Saved atomically; unknown keys are rejected",
            tone="warn" if settings.load_error else "",
        )
    )
    if settings.load_error:
        page.rows.append(Row("info", "load warning", "", settings.load_error, tone="warn"))
    sections = sorted({key.split(".", 1)[0] for key in FIELDS})
    for section in sections:
        page.rows.append(Row("heading", section.title()))
        for key in sorted(FIELDS):
            if not key.startswith(section + "."):
                continue
            field = FIELDS[key]
            value = settings.values.get(key, field.default)
            if isinstance(value, bool):
                shown = "yes" if value else "no"
                action = {"type": "setting-toggle", "key": key}
                hint = "Enter toggles · default " + ("yes" if field.default else "no")
            elif field.choices:
                shown = str(value)
                action = {"type": "setting-cycle", "key": key}
                hint = "Enter cycles: " + " / ".join(field.choices)
            elif field.kind == "int":
                shown = str(value)
                action = {"type": "setting-step", "key": key, "delta": _setting_step(key)}
                hint = f"Enter adds {_setting_step(key)} · range {field.minimum}..{field.maximum}"
            else:
                shown = str(value) if str(value) else "(empty)"
                action = {"type": "setting-edit", "key": key}
                hint = "Edit with: copper-hub settings set " + key + " <value>"
            overridden = value != field.default
            detail = field.description + " · " + hint
            if overridden:
                detail += " · default: " + (("yes" if field.default else "no") if isinstance(field.default, bool) else str(field.default) or "(empty)")
            page.rows.append(
                Row(
                    "action",
                    key,
                    shown,
                    detail,
                    action,
                    tone="ok" if overridden else "",
                )
            )
    page.rows.append(Row("heading", "Reset"))
    page.rows.append(Row("action", "Reset all settings to defaults", "", "Only settings.json changes; themes and wallpapers stay as files", {"type": "settings-reset-all"}))
    page.footer = f"{len(FIELDS)} known settings"
    return page


def _page_about(settings: Settings) -> Page:
    from .doctor import collect_checks
    from .themes import current_theme_id, verify_shipped_themes

    page = Page("about", "About", f"{APP_NAME} {SUITE_VERSION}")
    page.rows.append(Row("info", "Suite version", SUITE_VERSION, "Python standard library only"))
    page.rows.append(Row("info", "Python", platform.python_version(), sys.executable))
    page.rows.append(Row("info", "Platform", platform.platform(), platform.machine()))
    page.rows.append(Row("info", "HOME", display_path(Path(os.environ.get("HOME") or "~")), ""))
    page.rows.append(Row("info", "Config", display_path(xdg_config_home()), ""))
    page.rows.append(Row("info", "State", display_path(xdg_state_home()), ""))
    page.rows.append(Row("info", "Suite root", display_path(suite_root()), ""))
    page.rows.append(Row("info", "Suite config dir", display_path(suite_config_dir()), ""))
    page.rows.append(Row("info", "Active theme", current_theme_id(settings), ""))
    try:
        verified = verify_shipped_themes()
        page.rows.append(Row("info", "Shipped themes", str(verified["count"]), ", ".join(verified["themes"]), tone="ok"))
    except CopperError as exc:
        page.rows.append(Row("info", "Shipped themes", "invalid", exc.message, tone="error"))
    for tool in ("niri", "waybar", "swaybg", "swaync", "fuzzel", "kitty", "foot"):
        page.rows.append(Row("info", f"Tool {tool}", "present" if have(tool) else "missing", "", tone="" if have(tool) else "muted"))
    try:
        report = collect_checks(profile="quiz", include_services=False, settings=settings)
        counts = {status: report.count(status) for status in ("ok", "warn", "fail", "skip")}
        page.rows.append(
            Row(
                "info",
                "Doctor snapshot",
                f"{counts['ok']} ok · {counts['warn']} warn · {counts['fail']} fail",
                f"{counts['skip']} skipped (not counted as passing)",
                tone="error" if counts["fail"] else ("warn" if counts["warn"] else "ok"),
            )
        )
        for check in report.failing()[:6]:
            page.rows.append(Row("info", check.name, "fail", check.detail, tone="error"))
        for check in report.warnings()[:6]:
            page.rows.append(Row("info", check.name, "warn", check.detail, tone="warn"))
    except CopperError as exc:
        page.rows.append(Row("info", "Doctor snapshot", "unavailable", exc.message, tone="warn"))
    page.rows.append(Row("action", "Run full doctor in a terminal", "", "Opens copper-hub doctor in kitty/foot", {"type": "action", "name": "doctor"}))
    page.footer = "Control Centre · End of about page"
    return page


PAGE_BUILDERS: dict[str, Callable[[Settings], Page]] = {
    "dashboard": _page_dashboard,
    "themes": _page_themes,
    "wallpapers": _page_wallpapers,
    "audio": _page_audio,
    "network": _page_network,
    "bluetooth": _page_bluetooth,
    "power": _page_power,
    "settings": _page_settings,
    "about": _page_about,
}


def build_page(tab: str, settings: Settings | None = None) -> Page:
    key = (tab or "dashboard").strip().lower()
    if key not in PAGE_BUILDERS:
        raise CopperError(
            f"unknown panel tab {tab!r}; known tabs: {', '.join(TAB_ORDER)}",
            code="unknown-tab",
        )
    active = settings if settings is not None else load_settings()
    return PAGE_BUILDERS[key](active)


# ---------------------------------------------------------------------------
# Action execution
# ---------------------------------------------------------------------------

_CONFIRM_POWER = {"suspend", "logout", "reboot", "poweroff"}


def _setting_coerce_for_step(field: Any, current: Any, delta: int) -> Any:
    value = int(current) + int(delta)
    if field.minimum is not None:
        value = max(field.minimum, value)
    if field.maximum is not None:
        value = min(field.maximum, value)
    return value


def execute_action(
    action: dict[str, Any],
    *,
    settings: Settings | None = None,
    confirmed: bool = False,
) -> ActionResult:
    """Perform one panel action with validation, confirmation and messages."""

    active = settings if settings is not None else load_settings()
    kind = str(action.get("type") or "")
    try:
        if kind == "action":
            from .actions import run_action

            name = str(action.get("name") or "")
            if name in ("poweroff", "reboot", "suspend", "logout") and active.get("panel.confirm_power") and not confirmed:
                return ActionResult(
                    f"Confirm {name}? Press y to continue or n to cancel.",
                    ok=True,
                    needs_confirm=True,
                    confirm_prompt=name,
                )
            outcome = run_action(name, settings=active)
            if not outcome.get("ok"):
                return ActionResult(f"{name}: {outcome.get('error', 'failed')}", ok=False)
            if name in ("theme-next", "theme-prev"):
                result = outcome.get("result") or {}
                theme = result.get("theme") if isinstance(result, dict) else {}
                label = theme.get("name") if isinstance(theme, dict) else None
                return ActionResult(f"Theme applied: {label or 'next'}")
            if name in ("wallpaper-next", "wallpaper-prev"):
                result = outcome.get("result") or {}
                wallpaper = result.get("wallpaper") if isinstance(result, dict) else {}
                label = wallpaper.get("name") if isinstance(wallpaper, dict) else None
                return ActionResult(f"Wallpaper set: {label or 'next'}")
            if name == "wifi-toggle":
                result = outcome.get("result") or {}
                return ActionResult("Wi-Fi turned " + ("on" if result.get("wifi_enabled") else "off"))
            if name == "bluetooth-toggle":
                result = outcome.get("result") or {}
                return ActionResult("Bluetooth turned " + ("on" if result.get("powered") else "off"))
            if name == "screenshot":
                return ActionResult("Screenshot UI opened", refresh=False)
            if name in ("calc", "calendar", "hotkeys", "doctor", "panel"):
                return ActionResult(f"Opened {name} in a terminal", refresh=False)
            return ActionResult(f"Action completed: {name}")

        if kind == "theme":
            from .themes import apply_theme

            theme_id = str(action.get("id") or "")
            result = apply_theme(theme_id, settings=active)
            name = (result.get("theme") or {}).get("name", theme_id)
            warnings = result.get("warnings") or []
            suffix = f" ({len(warnings)} warning(s))" if warnings else ""
            return ActionResult(f"Theme applied: {name}{suffix}")

        if kind == "wallpaper":
            from .wallpaper import apply_wallpaper

            spec = str(action.get("spec") or "")
            result = apply_wallpaper(spec, settings=active, notify_user=True)
            name = (result.get("wallpaper") or {}).get("name", spec)
            return ActionResult(f"Wallpaper set: {name}")

        if kind == "wallpaper-mode":
            from .wallpaper import WALLPAPER_MODES

            current = str(active.get("wallpaper.mode") or "fill")
            index = WALLPAPER_MODES.index(current) if current in WALLPAPER_MODES else 0
            new_mode = WALLPAPER_MODES[(index + int(action.get("delta") or 1)) % len(WALLPAPER_MODES)]
            active.set("wallpaper.mode", new_mode)
            active.save()
            return ActionResult(f"Wallpaper mode: {new_mode} (applies on the next wallpaper change)")

        if kind == "wallpaper-next":
            from .wallpaper import cycle_wallpaper

            result = cycle_wallpaper(1, settings=active, notify_user=True)
            name = (result.get("wallpaper") or {}).get("name", "next")
            return ActionResult(f"Wallpaper set: {name}")

        if kind == "power-profile":
            from .hardware import set_power_profile

            profile = str(action.get("profile") or "")
            set_power_profile(profile)
            return ActionResult(f"Power profile: {profile}")

        if kind == "idle":
            from .desktop_services import start_idle_inhibitor, stop_idle_inhibitor

            operation = str(action.get("op") or "off")
            if operation == "on":
                minutes = int(action.get("minutes") or 0)
                start_idle_inhibitor(minutes)
                return ActionResult("Idle inhibitor on" + (f" for {minutes} min" if minutes else " until turned off"))
            if operation == "off":
                stop_idle_inhibitor()
                return ActionResult("Idle inhibitor off")
            return ActionResult(f"Unknown idle operation {operation!r}", ok=False)

        if kind == "wifi-scan":
            from .network import scan_wifi

            found = scan_wifi(rescan=True)
            _CACHE_KEYS["wifi_scan"] = [item.as_dict() for item in found[:20]]
            if found:
                return ActionResult(f"Wi-Fi scan: {len(found)} network(s); strongest {found[0].ssid} ({found[0].signal}%)")
            return ActionResult("Wi-Fi scan: no networks found")

        if kind == "bluetooth-scan":
            from .bluetooth import scan_bluetooth

            found = scan_bluetooth(6)
            _CACHE_KEYS["bluetooth_scan"] = [item.as_dict() for item in found[:20]]
            if found:
                return ActionResult(f"Bluetooth scan: {len(found)} device(s) found")
            return ActionResult("Bluetooth scan: no devices found")

        if kind == "bluetooth-connect":
            from .bluetooth import connect_bluetooth

            address = str(action.get("address") or "")
            connect_bluetooth(address)
            return ActionResult(f"Bluetooth connected: {address}")

        if kind == "bluetooth-disconnect":
            from .bluetooth import disconnect_bluetooth

            address = str(action.get("address") or "")
            disconnect_bluetooth(address)
            return ActionResult(f"Bluetooth disconnected: {address}")

        if kind == "power":
            from .session import power_menu_entries, run_power_entry

            entry_id = str(action.get("id") or "")
            entry = next((item for item in power_menu_entries() if item["id"] == entry_id), None)
            if entry is None:
                return ActionResult(f"Unknown power entry {entry_id!r}", ok=False)
            requires_confirm = bool(entry.get("confirm")) and bool(active.get("panel.confirm_power"))
            if requires_confirm and not confirmed:
                return ActionResult(
                    f"Confirm {entry['label']}: {entry['description']}. Press y to continue or n to cancel.",
                    ok=True,
                    needs_confirm=True,
                    confirm_prompt=entry_id,
                )
            result = run_power_entry(entry_id)
            if entry_id == "lock":
                return ActionResult("Screen lock requested", refresh=False)
            return ActionResult(f"{entry['label']} requested via {result.get('via', 'session')}", refresh=False)

        if kind in ("setting-toggle", "setting-cycle", "setting-step", "setting-reset", "setting-edit"):
            key = str(action.get("key") or "")
            field = FIELDS.get(key)
            if field is None:
                return ActionResult(f"Unknown setting {key!r}", ok=False)
            if kind == "setting-toggle":
                if field.kind != "bool":
                    return ActionResult(f"{key} is not a boolean setting", ok=False)
                new_value = not bool(active.get(key))
                active.set(key, new_value)
                active.save()
                return ActionResult(f"{key} = {'yes' if new_value else 'no'}")
            if kind == "setting-cycle":
                if not field.choices:
                    return ActionResult(f"{key} is not a choice setting", ok=False)
                current = str(active.get(key) or field.default)
                index = field.choices.index(current) if current in field.choices else 0
                new_value = field.choices[(index + 1) % len(field.choices)]
                active.set(key, new_value)
                active.save()
                return ActionResult(f"{key} = {new_value}")
            if kind == "setting-step":
                if field.kind != "int":
                    return ActionResult(f"{key} is not a numeric setting", ok=False)
                delta = int(action.get("delta") or _setting_step(key))
                current = int(active.get(key) or field.default)
                new_value = _setting_coerce_for_step(field, current, delta)
                active.set(key, new_value)
                active.save()
                return ActionResult(f"{key} = {new_value}")
            if kind == "setting-reset":
                if active.get(key) == field.default:
                    return ActionResult(f"{key} is already at its default", refresh=False)
                active.reset(key)
                active.save()
                return ActionResult(f"{key} reset to default")
            return ActionResult(f"Edit {key} with: copper-hub settings set {key} <value>", refresh=False)

        if kind == "settings-reset-all":
            if not confirmed:
                return ActionResult(
                    "Reset every setting to its default? Press y to continue or n to cancel.",
                    ok=True,
                    needs_confirm=True,
                    confirm_prompt="settings-reset-all",
                )
            active.reset(None)
            active.save()
            return ActionResult("All settings reset to defaults")

        return ActionResult(f"Unknown action type {kind!r}", ok=False)
    except CopperError as exc:
        return ActionResult(sanitize_multiline(exc.message, limit=200), ok=False)


# ---------------------------------------------------------------------------
# Plain-text snapshot rendering
# ---------------------------------------------------------------------------

_STATUS_GLYPH = {"ok": "✓", "warn": "!", "error": "✗", "muted": "·"}


def _wrap_detail(text: str, width: int) -> list[str]:
    if not text:
        return []
    cleaned = sanitize_block(text, limit=1200)
    lines: list[str] = []
    for paragraph in cleaned.splitlines():
        if not paragraph.strip():
            continue
        wrapped = textwrap.wrap(
            paragraph.strip(),
            width=max(20, width),
            break_long_words=True,
            break_on_hyphens=False,
        ) or [""]
        lines.extend(wrapped)
    return lines[:8]


def render_page_text(
    page: Page,
    *,
    width: int = 100,
    color: bool = False,
    selected: int = -1,
    show_tabs: bool = True,
    detail: bool = True,
) -> str:
    """Render a panel page as plain text (no curses dependency)."""

    width = max(56, min(int(width), 160))
    label_width = min(30, max(18, max((display_width(row.label) for row in page.rows), default=18) + 1))
    value_width = min(22, max(10, max((display_width(row.value) for row in page.rows), default=10)))
    out: list[str] = []
    if show_tabs:
        tabs = []
        for index, tab in enumerate(TAB_ORDER, start=1):
            title = TAB_TITLES[tab]
            tabs.append(f"[{index} {title}]" if tab == page.tab else f" {index} {title} ")
        out.append(truncate(" ".join(tabs), width))
    title_line = f"{page.title}"
    if page.subtitle:
        title_line += f" — {page.subtitle}"
    out.append(truncate(title_line, width))
    out.append("─" * width)
    selectable_index = 0
    for row in page.rows:
        if row.kind == "heading":
            out.append("")
            out.append(truncate(f"── {row.label} " + "─" * max(0, width - display_width(row.label) - 4), width))
            continue
        glyph = _STATUS_GLYPH.get(row.tone, " ")
        if row.kind == "action":
            marker = ">" if selectable_index == selected else " "
        else:
            marker = " "
        row_index_note = ""
        if row.kind == "action":
            row_index_note = ""
        label = pad(row.label, label_width)
        value = pad(row.value, value_width).rstrip() if row.value else ""
        if row.kind == "action" and row.action:
            action_type = row.action.get("type", "")
            marker = ">" if selectable_index == selected else "•"
        line = f" {marker} {glyph} {label}"
        if value:
            line += f"  {value}"
        if color and row.tone in ("ok", "warn", "error"):
            code = {"ok": "32", "warn": "33", "error": "31"}[row.tone]
            line = f"\x1b[{code}m{line}\x1b[0m"
        out.append(line.rstrip()[: max(width, 80)] if display_width(line) <= width else truncate(line, width))
        if detail and row.detail:
            available = max(24, width - 6)
            for wrapped in _wrap_detail(row.detail, available):
                out.append(f"       {wrapped}")
        if row.kind == "action":
            selectable_index += 1
    if page.footer:
        out.append("─" * width)
        out.append(truncate(page.footer, width))
    return "\n".join(out)


def snapshot(
    tab: str = "dashboard",
    *,
    all_tabs: bool = False,
    width: int = 100,
    color: bool = False,
    detail: bool = True,
    settings: Settings | None = None,
) -> str:
    """Render one tab, or every tab separated by blank lines, as text."""

    active = settings if settings is not None else load_settings()
    tabs = TAB_ORDER if all_tabs else (tab,)
    rendered: list[str] = []
    for name in tabs:
        page = build_page(name, active)
        rendered.append(
            render_page_text(
                page,
                width=width,
                color=color,
                show_tabs=all_tabs or True,
                detail=detail,
            )
        )
    return "\n\n".join(rendered)


# ---------------------------------------------------------------------------
# Curses application
# ---------------------------------------------------------------------------


class PanelApp:
    """Stateful keyboard loop over :func:`build_page` and :func:`execute_action`."""

    def __init__(
        self,
        settings: Settings | None = None,
        *,
        start_tab: str = "dashboard",
        refresh_seconds: int | None = None,
    ) -> None:
        if start_tab not in TAB_ORDER:
            raise CopperError(
                f"unknown panel tab {start_tab!r}; known tabs: {', '.join(TAB_ORDER)}",
                code="unknown-tab",
            )
        self.settings = settings if settings is not None else load_settings()
        self.tab = start_tab
        self.page: Page = build_page(self.tab, self.settings)
        self.selected = 0
        self.scroll = 0
        self.message = ""
        self.message_ok = True
        self.show_help = False
        self.pending_action: dict[str, Any] | None = None
        self.pending_prompt = ""
        self.refresh_seconds = refresh_seconds or int(self.settings.get("panel.refresh_seconds") or 5)
        self._last_refresh = 0.0

    # ---- data helpers ----------------------------------------------------
    def selectable_indices(self) -> list[int]:
        return [index for index, row in enumerate(self.page.rows) if row.selectable]

    def selected_row(self) -> Row | None:
        indices = self.selectable_indices()
        if not indices:
            return None
        self.selected = max(0, min(self.selected, len(indices) - 1))
        return self.page.rows[indices[self.selected]]

    def refresh(self) -> None:
        if self.tab == "settings":
            # Reload from disk so + / - edits made by another tool show up.
            self.settings.load()
        self.page = build_page(self.tab, self.settings)
        count = len(self.selectable_indices())
        if count:
            self.selected = max(0, min(self.selected, count - 1))
        else:
            self.selected = 0

    def switch_tab(self, tab: str) -> None:
        if tab not in TAB_ORDER:
            return
        self.tab = tab
        self.selected = 0
        self.scroll = 0
        self.pending_action = None
        self.pending_prompt = ""
        self.refresh()

    def step_tab(self, delta: int) -> None:
        index = TAB_ORDER.index(self.tab)
        self.switch_tab(TAB_ORDER[(index + delta) % len(TAB_ORDER)])

    def move_selection(self, delta: int) -> None:
        indices = self.selectable_indices()
        if not indices:
            return
        self.selected = max(0, min(len(indices) - 1, self.selected + delta))

    def activate_current(self) -> None:
        row = self.selected_row()
        if row is None or row.action is None:
            self.message = "Nothing to activate on this row"
            self.message_ok = True
            return
        action = row.action
        if action.get("type") == "setting-edit":
            key = str(action.get("key") or "")
            self.message = f"Edit {key} from a terminal: copper-hub settings set {key} <value>"
            self.message_ok = True
            return
        if self.settings.get("panel.confirm_power") and self._action_needs_confirm(action):
            result = execute_action(action, settings=self.settings, confirmed=False)
            if result.needs_confirm:
                self.pending_action = action
                self.pending_prompt = result.message
                self.message = result.message
                self.message_ok = True
                return
        result = execute_action(action, settings=self.settings, confirmed=True)
        self._apply_result(result)

    def _action_needs_confirm(self, action: dict[str, Any]) -> bool:
        kind = action.get("type")
        if kind == "settings-reset-all":
            return True
        if kind == "power":
            return str(action.get("id")) in _CONFIRM_POWER
        if kind == "action":
            return str(action.get("name")) in _CONFIRM_POWER
        return False

    def _apply_result(self, result: ActionResult) -> None:
        self.message = result.message
        self.message_ok = result.ok
        if result.jump_tab and result.jump_tab in TAB_ORDER:
            self.switch_tab(result.jump_tab)
            return
        if result.refresh:
            self.refresh()

    def answer_confirmation(self, yes: bool) -> None:
        if self.pending_action is None:
            return
        action = self.pending_action
        self.pending_action = None
        self.pending_prompt = ""
        if not yes:
            self.message = "Cancelled"
            self.message_ok = True
            return
        result = execute_action(action, settings=self.settings, confirmed=True)
        self._apply_result(result)

    def adjust_numeric(self, delta: int) -> None:
        row = self.selected_row()
        if row is None or not row.action or row.action.get("type") != "setting-step":
            self.message = "Select a numeric setting to adjust with + or -"
            self.message_ok = True
            return
        action = dict(row.action)
        step = abs(int(action.get("delta") or 1))
        action["delta"] = step if delta > 0 else -step
        result = execute_action(action, settings=self.settings, confirmed=True)
        self._apply_result(result)

    def reset_selected_setting(self) -> None:
        if self.tab != "settings":
            self.refresh()
            return
        row = self.selected_row()
        if row is None or not row.action or "key" not in row.action:
            self.refresh()
            return
        key = str(row.action["key"])
        result = execute_action({"type": "setting-reset", "key": key}, settings=self.settings)
        self._apply_result(result)

    # ---- curses drawing --------------------------------------------------
    def _init_curses(self, stdscr: Any) -> dict[str, int]:
        styles = {"accent": 0, "selected": 0, "ok": 0, "warn": 0, "error": 0, "muted": 0}
        try:
            curses.curs_set(0)
        except curses.error:
            pass
        try:
            stdscr.keypad(True)
            stdscr.timeout(500)
        except curses.error:
            pass
        try:
            if curses.has_colors():
                curses.start_color()
                try:
                    curses.use_default_colors()
                    background = -1
                except curses.error:
                    background = curses.COLOR_BLACK
                curses.init_pair(1, curses.COLOR_CYAN, background)
                curses.init_pair(2, curses.COLOR_BLACK, curses.COLOR_CYAN)
                curses.init_pair(3, curses.COLOR_GREEN, background)
                curses.init_pair(4, curses.COLOR_YELLOW, background)
                curses.init_pair(5, curses.COLOR_RED, background)
                curses.init_pair(6, curses.COLOR_WHITE, background)
                styles = {
                    "accent": curses.color_pair(1) | curses.A_BOLD,
                    "selected": curses.color_pair(2) | curses.A_BOLD,
                    "ok": curses.color_pair(3),
                    "warn": curses.color_pair(4),
                    "error": curses.color_pair(5) | curses.A_BOLD,
                    "muted": curses.color_pair(6) | curses.A_DIM,
                }
        except curses.error:
            pass
        styles["reverse"] = curses.A_REVERSE
        styles["bold"] = curses.A_BOLD
        styles["dim"] = curses.A_DIM
        return styles

    def _add(self, stdscr: Any, y: int, x: int, text: str, width: int, attr: int = 0) -> None:
        if y < 0 or x < 0 or width <= 0:
            return
        clipped = truncate(text, width)
        try:
            stdscr.addstr(y, x, clipped, attr)
        except curses.error:
            # Writing the bottom-right cell raises after placing the text;
            # ignore exactly that, and any out-of-bounds cell on a race resize.
            pass

    def _draw(self, stdscr: Any, styles: dict[str, int]) -> None:
        height, width = stdscr.getmaxyx()
        try:
            stdscr.erase()
        except curses.error:
            return
        if height < 8 or width < 40:
            self._add(stdscr, 0, 0, "Copper Control Centre: terminal too small", width - 1, styles["error"])
            self._add(stdscr, 1, 0, "Resize to at least 40x8 or press q", width - 1)
            stdscr.refresh()
            return
        # Header / tab bar
        title = f" {APP_NAME} {SUITE_VERSION} — {self.page.title} "
        self._add(stdscr, 0, 0, title, width - 1, styles["accent"])
        tab_parts: list[str] = []
        for index, tab in enumerate(TAB_ORDER, start=1):
            label = f"{index} {TAB_TITLES[tab]}"
            tab_parts.append(f"[{label}]" if tab == self.tab else f" {label} ")
        self._add(stdscr, 1, 0, " ".join(tab_parts), width - 1)
        if self.page.subtitle:
            self._add(stdscr, 2, 0, self.page.subtitle, width - 1, styles["dim"])

        # Build visual lines so scrolling works in display rows, not data rows.
        content_top = 3
        content_bottom = height - 3
        usable_height = max(1, content_bottom - content_top)
        selectable_lookup: dict[int, int] = {}
        counter = 0
        for index, row in enumerate(self.page.rows):
            if row.selectable:
                selectable_lookup[index] = counter
                counter += 1
        visual: list[tuple[str, int, bool]] = []
        label_width = min(28, max(16, max((display_width(row.label) for row in self.page.rows), default=16) + 1))
        detail_width = max(24, width - 8)
        for index, row in enumerate(self.page.rows):
            if row.kind == "heading":
                visual.append(("", 0, False))
                visual.append((f"── {row.label} " + "─" * max(0, width - display_width(row.label) - 6), styles["bold"], False))
                continue
            is_selected = row.selectable and selectable_lookup.get(index, -1) == self.selected
            if row.kind == "action":
                marker = ">" if is_selected else "•"
            else:
                marker = _STATUS_GLYPH.get(row.tone, " ")
            label = pad(row.label, label_width)
            value = pad(row.value, min(22, max(10, width // 4))).rstrip()
            line = f" {marker} {label}"
            if value:
                line += f"  {value}"
            attr = 0
            if row.tone in ("ok", "warn", "error"):
                attr = styles.get(row.tone, 0)
            if is_selected:
                attr = styles["selected"]
                line = pad(line, width - 1)
            visual.append((line, attr, is_selected))
            if row.detail and not self.settings.get("panel.compact"):
                wrapped = _wrap_detail(row.detail, detail_width)
                for wrapped_line in wrapped[: (2 if width < 80 else 4)]:
                    visual.append((f"       {wrapped_line}", styles.get("dim", 0) if not is_selected else 0, False))

        # Keep selected row visible.
        selected_visual = 0
        for line_index, (_, _, is_selected) in enumerate(visual):
            if is_selected:
                selected_visual = line_index
                break
        if selected_visual < self.scroll:
            self.scroll = selected_visual
        elif selected_visual >= self.scroll + usable_height:
            self.scroll = max(0, selected_visual - usable_height + 1)
        max_scroll = max(0, len(visual) - usable_height)
        self.scroll = max(0, min(self.scroll, max_scroll))

        for offset in range(usable_height):
            source = self.scroll + offset
            if source >= len(visual):
                break
            text, attr, _ = visual[source]
            self._add(stdscr, content_top + offset, 0, text, width - 1, attr)

        # Status / message line
        status_y = height - 3
        if self.pending_action is not None:
            self._add(stdscr, status_y, 0, "CONFIRM: " + self.pending_prompt, width - 1, styles["warn"])
            self._add(stdscr, status_y + 1, 0, "Press y to confirm or n / Esc to cancel", width - 1, styles["warn"])
        else:
            message_attr = styles["ok"] if self.message_ok else styles["error"]
            self._add(stdscr, status_y, 0, self.message, width - 1, message_attr)
            if self.show_help:
                help_line = "q quit · Tab/Shift-Tab or h/l switch · 1-9 jump · j/k/↑↓ move · Enter run · +/- step · r refresh · ? help"
            else:
                help_line = "q quit · Tab switch · ↑↓ move · Enter run · r refresh · ? help"
            self._add(stdscr, status_y + 1, 0, help_line, width - 1, styles["dim"])
        footer_y = height - 1
        position = f"row {self.selected + 1}/{max(1, len(self.selectable_indices()))} · scroll {self.scroll + 1}"
        footer = self.page.footer or ""
        if footer:
            self._add(stdscr, footer_y, 0, f"{footer}  ·  {position}", width - 1, styles["dim"])
        else:
            self._add(stdscr, footer_y, 0, position, width - 1, styles["dim"])
        try:
            stdscr.refresh()
        except curses.error:
            pass

    # ---- event loop ------------------------------------------------------
    def handle_key(self, key: Any) -> bool:
        """Process one key; return False to quit."""

        if isinstance(key, str):
            if key in ("q", "Q"):
                return False
            if key in ("\t", "l", "L"):
                self.step_tab(1)
                return True
            if key in ("h", "H", "KEY_BTAB"):
                self.step_tab(-1)
                return True
            if key in ("j", "J"):
                self.move_selection(1)
                return True
            if key in ("k", "K"):
                self.move_selection(-1)
                return True
            if key in ("\n", "\r", " "):
                self.activate_current()
                return True
            if key == "+":
                self.adjust_numeric(1)
                return True
            if key == "-":
                self.adjust_numeric(-1)
                return True
            if key in ("r", "R"):
                self.refresh()
                self.message = "Refreshed"
                self.message_ok = True
                return True
            if key == "?":
                self.show_help = not self.show_help
                return True
            if key in ("y", "Y"):
                self.answer_confirmation(True)
                return True
            if key in ("n", "N", "\x1b"):
                self.answer_confirmation(False)
                return True
            if key.isdigit() and key != "0":
                index = int(key) - 1
                if 0 <= index < len(TAB_ORDER):
                    self.switch_tab(TAB_ORDER[index])
                return True
            return True
        if key in (curses.KEY_UP,):
            self.move_selection(-1)
        elif key in (curses.KEY_DOWN,):
            self.move_selection(1)
        elif key in (curses.KEY_LEFT,):
            self.step_tab(-1)
        elif key in (curses.KEY_RIGHT,):
            self.step_tab(1)
        elif key in (curses.KEY_BTAB,):
            self.step_tab(-1)
        elif key in (curses.KEY_ENTER, 10, 13):
            self.activate_current()
        elif key in (curses.KEY_NPAGE,):
            self.move_selection(5)
        elif key in (curses.KEY_PPAGE,):
            self.move_selection(-5)
        elif key in (curses.KEY_HOME,):
            self.selected = 0
        elif key in (curses.KEY_END,):
            self.selected = max(0, len(self.selectable_indices()) - 1)
        elif key in (curses.KEY_RESIZE,):
            self.refresh()
        elif key == getattr(curses, "KEY_DC", -1):
            self.reset_selected_setting()
        return True

    def run(self, stdscr: Any) -> None:
        styles = self._init_curses(stdscr)
        while True:
            self._draw(stdscr, styles)
            try:
                key = stdscr.get_wch()
            except curses.error:
                continue
            except KeyboardInterrupt:
                return
            if isinstance(key, str) and key == "\x03":
                return
            if not self.handle_key(key):
                return


def run_panel(
    stdscr: Any,
    *,
    settings: Settings | None = None,
    start_tab: str = "dashboard",
) -> None:
    """Curses entry point wrapper used by ``copper-hub panel``."""

    app = PanelApp(settings=settings, start_tab=start_tab)
    app.run(stdscr)
