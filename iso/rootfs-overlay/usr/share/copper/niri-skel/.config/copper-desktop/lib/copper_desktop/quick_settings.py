"""Headless model for the Copper quick-settings panel.

The GTK view (``quick_settings_gtk``) owns only widgets and threading; all
state collection and backend calls live here so the panel can be tested under
a throwaway HOME without a display server.  Every backend wrapper is defensive:
one missing daemon produces an unavailable tile instead of aborting the whole
snapshot.

Wi-Fi passwords never enter argv or this module's state.  The view reads the
entry field, clears it immediately and passes the secret to
:func:`connect_network`, which forwards it to ``network.connect_wifi`` (and
therefore to ``nmcli --ask`` on stdin).
"""

from __future__ import annotations

import re
from dataclasses import dataclass, replace
from typing import Any

from . import audio, bluetooth, desktop_services, hardware, network, themes
from .core import CopperError, clamp, sanitize_multiline, truncate
from .settings import Settings, load_settings

APP_ID = "copper-quick-settings"
TITLE = "Quick Settings"
WINDOW_WIDTH = 392
WINDOW_HEIGHT = 548

_HEX_RE = re.compile(r"^#[0-9a-fA-F]{6}$")
_FALLBACK_ROLES: dict[str, str] = {
    "copper_accent": "#7aa2f7",
    "copper_bg": "#1a1b26",
    "copper_fg": "#c0caf5",
    "copper_surface": "#24283b",
    "copper_muted": "#6b76a8",
    "copper_success": "#9ece6a",
    "copper_warning": "#e0af68",
    "copper_danger": "#f7768e",
    "copper_urgent": "#f7768e",
    "copper_border": "#6b76a8",
}
_POWER_LABELS = {
    "power-saver": "Power saver",
    "balanced": "Balanced",
    "performance": "Performance",
}


def _clean(value: Any, limit: int = 96) -> str:
    return sanitize_multiline("" if value is None else str(value), limit=limit)


def failure_detail(exc: BaseException) -> str:
    if isinstance(exc, CopperError):
        message = exc.message
    else:
        message = f"{type(exc).__name__}: {exc}"
    return _clean(message, 160) or type(exc).__name__


def _configured_interface(settings: Settings | None) -> str | None:
    if settings is None:
        return None
    raw = str(settings.get("waybar.network_interface") or "").strip()
    return raw or None


# ---------------------------------------------------------------------------
# Snapshot dataclasses
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class WifiEntry:
    ssid: str
    signal: int
    security: str
    in_use: bool
    rate: str = ""
    channel: str = ""

    @property
    def secured(self) -> bool:
        return self.security.strip().lower() not in ("", "open", "--")

    def as_dict(self) -> dict[str, Any]:
        return {
            "ssid": self.ssid,
            "signal": self.signal,
            "security": self.security or "open",
            "in_use": self.in_use,
            "rate": self.rate,
            "channel": self.channel,
            "secured": self.secured,
        }

    @classmethod
    def from_network(cls, item: Any) -> "WifiEntry":
        security = _clean(getattr(item, "security", "open"), 48) or "open"
        if security in ("--", ""):
            security = "open"
        try:
            signal = int(clamp(int(getattr(item, "signal", 0)), 0, 100))
        except (TypeError, ValueError):
            signal = 0
        return cls(
            ssid=_clean(getattr(item, "ssid", ""), 128),
            signal=signal,
            security=security,
            in_use=bool(getattr(item, "in_use", False)),
            rate=_clean(getattr(item, "rate", ""), 24),
            channel=_clean(getattr(item, "channel", ""), 12),
        )


@dataclass(frozen=True)
class NetworkQuickState:
    available: bool
    wifi_present: bool = False
    wifi_enabled: bool | None = None
    connected: bool = False
    kind: str = ""
    interface: str = ""
    connection: str = ""
    detail: str = ""

    @property
    def title(self) -> str:
        return "Wi-Fi"

    @property
    def active(self) -> bool:
        return bool(self.available and self.wifi_present and self.wifi_enabled is not False)

    @property
    def wifi_usable(self) -> bool:
        return bool(self.available and self.wifi_present and self.wifi_enabled is not False)

    @property
    def status(self) -> str:
        if not self.available:
            return "Unavailable"
        if self.wifi_present:
            if self.wifi_enabled is False:
                return "Off"
            if self.connected and self.kind == "wifi":
                return truncate(self.connection or self.interface or "Connected", 18)
            if self.connected:
                return "Ethernet connected"
            return "Not connected"
        if self.connected:
            label = self.connection or self.kind or "network"
            return truncate(f"{label} connected", 18)
        return "No adapter"

    @property
    def icon(self) -> str:
        if not self.available:
            return "network-offline-symbolic"
        if self.wifi_present and self.wifi_enabled is False:
            return "network-wireless-offline-symbolic"
        if self.connected and self.kind == "wifi":
            return "network-wireless-signal-excellent-symbolic"
        if self.wifi_present:
            return "network-wireless-symbolic"
        return "network-offline-symbolic"

    @property
    def summary(self) -> str:
        if not self.available:
            return self.detail or "NetworkManager unavailable"
        if self.connected and self.kind == "wifi":
            return f"Connected to {self.connection or 'Wi-Fi'} on {self.interface or 'Wi-Fi'}"
        if self.connected:
            label = self.connection or self.interface or "network"
            return f"Connected via {self.kind or 'network'} ({label})"
        if self.wifi_enabled is False:
            return "Wi-Fi radio is off"
        if self.wifi_present:
            return "Wi-Fi is on; not connected"
        return "No Wi-Fi adapter detected"

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "wifi_present": self.wifi_present,
            "wifi_enabled": self.wifi_enabled,
            "connected": self.connected,
            "kind": self.kind,
            "interface": self.interface,
            "connection": self.connection,
            "detail": self.detail,
            "title": self.title,
            "status": self.status,
            "active": self.active,
            "icon": self.icon,
        }


@dataclass(frozen=True)
class BluetoothQuickState:
    available: bool
    powered: bool = False
    connected: bool = False
    connected_name: str = ""
    device_count: int = 0
    detail: str = ""

    @property
    def title(self) -> str:
        return "Bluetooth"

    @property
    def active(self) -> bool:
        return bool(self.available and self.powered)

    @property
    def status(self) -> str:
        if not self.available:
            return "Unavailable"
        if not self.powered:
            return "Off"
        if self.connected:
            return truncate(self.connected_name or "Connected", 18)
        if self.device_count:
            return f"On · {self.device_count} paired"
        return "On"

    @property
    def icon(self) -> str:
        return "bluetooth-active-symbolic" if self.active else "bluetooth-symbolic"

    @property
    def summary(self) -> str:
        if not self.available:
            return self.detail or "Bluetooth unavailable"
        if not self.powered:
            return "Bluetooth is off"
        if self.connected:
            return f"Connected to {self.connected_name or 'a Bluetooth device'}"
        return f"Bluetooth is on · {self.device_count} paired device(s)"

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "powered": self.powered,
            "connected": self.connected,
            "connected_name": self.connected_name,
            "device_count": self.device_count,
            "detail": self.detail,
            "title": self.title,
            "status": self.status,
            "active": self.active,
            "icon": self.icon,
        }


@dataclass(frozen=True)
class NotificationsQuickState:
    available: bool
    dnd: bool = False
    count: int = 0
    inhibited: bool = False
    detail: str = ""

    @property
    def title(self) -> str:
        return "Do Not Disturb"

    @property
    def active(self) -> bool:
        return bool(self.available and self.dnd)

    @property
    def status(self) -> str:
        if not self.available:
            return "Unavailable"
        return "On" if self.dnd else "Off"

    @property
    def icon(self) -> str:
        if self.active:
            return "notifications-disabled-symbolic"
        return "preferences-system-notifications-symbolic"

    @property
    def summary(self) -> str:
        if not self.available:
            return self.detail or "Notifications unavailable"
        waiting = f"{self.count} waiting"
        if self.dnd:
            return f"Do Not Disturb is on · {waiting}"
        return f"Do Not Disturb is off · {waiting}"

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "dnd": self.dnd,
            "count": self.count,
            "inhibited": self.inhibited,
            "detail": self.detail,
            "title": self.title,
            "status": self.status,
            "active": self.active,
            "icon": self.icon,
        }


@dataclass(frozen=True)
class IdleQuickState:
    available: bool
    active: bool = False
    minutes_remaining: int | None = None
    detail: str = ""

    @property
    def title(self) -> str:
        return "Keep awake"

    @property
    def enabled(self) -> bool:
        return bool(self.available and self.active)

    @property
    def status(self) -> str:
        if not self.available:
            return "Unavailable"
        if not self.active:
            return "Off"
        if self.minutes_remaining is not None and self.minutes_remaining > 0:
            return f"{self.minutes_remaining} min left"
        return "On"

    @property
    def icon(self) -> str:
        return "appointment-soon-symbolic"

    @property
    def summary(self) -> str:
        if not self.available:
            return self.detail or "Idle inhibition unavailable"
        if not self.active:
            return "Idle inhibition is off"
        if self.minutes_remaining is not None and self.minutes_remaining > 0:
            return f"Idle inhibitor is on for about {self.minutes_remaining} min"
        return "Idle inhibitor is on"

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "active": self.enabled,
            "minutes_remaining": self.minutes_remaining,
            "detail": self.detail,
            "title": self.title,
            "status": self.status,
            "icon": self.icon,
        }


@dataclass(frozen=True)
class PowerQuickState:
    available: bool
    current: str = ""
    profiles: tuple[str, ...] = ()
    detail: str = ""

    @property
    def title(self) -> str:
        return "Power mode"

    @property
    def status(self) -> str:
        if not self.available:
            return "Unavailable"
        return _POWER_LABELS.get(self.current, self.current or "Unknown")

    @property
    def icon(self) -> str:
        if self.available and self.current in _POWER_LABELS:
            return f"power-profile-{self.current}-symbolic"
        return "system-run-symbolic"

    @property
    def summary(self) -> str:
        if not self.available:
            return self.detail or "Power profiles unavailable"
        offered = ", ".join(self.profiles) if self.profiles else "none reported"
        return f"Power mode: {self.status} · {offered}"

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "current": self.current,
            "profiles": list(self.profiles),
            "detail": self.detail,
            "title": self.title,
            "status": self.status,
            "icon": self.icon,
        }


@dataclass(frozen=True)
class BrightnessQuickState:
    available: bool
    percent: int = 0
    detail: str = ""

    @property
    def title(self) -> str:
        return "Brightness"

    @property
    def status(self) -> str:
        return f"{self.percent}%" if self.available else "Unavailable"

    @property
    def icon(self) -> str:
        return "display-brightness-symbolic"

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "percent": self.percent,
            "detail": self.detail,
            "title": self.title,
            "status": self.status,
            "icon": self.icon,
        }


@dataclass(frozen=True)
class VolumeQuickState:
    available: bool
    percent: int = 0
    muted: bool = False
    detail: str = ""

    @property
    def title(self) -> str:
        return "Volume"

    @property
    def status(self) -> str:
        if not self.available:
            return "Unavailable"
        return "Muted" if self.muted else f"{self.percent}%"

    @property
    def icon(self) -> str:
        if not self.available or self.muted or self.percent == 0:
            return "audio-volume-muted-symbolic"
        return "audio-volume-high-symbolic"

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "percent": self.percent,
            "muted": self.muted,
            "detail": self.detail,
            "title": self.title,
            "status": self.status,
            "icon": self.icon,
        }


@dataclass(frozen=True)
class BatteryQuickState:
    available: bool
    present: bool = False
    capacity: int | None = None
    charge_status: str = ""
    ac_online: bool | None = None
    power_now: float | None = None
    detail: str = ""

    @property
    def title(self) -> str:
        return "Battery"

    @property
    def status(self) -> str:
        if not self.available:
            return "Unavailable"
        if not self.present or self.capacity is None:
            return "AC power"
        charge = self.charge_status or "unknown"
        return f"{self.capacity}% · {charge}"

    @property
    def icon(self) -> str:
        return "battery-good-symbolic" if self.present else "battery-symbolic"

    @property
    def tone(self) -> str:
        if not self.available or not self.present or self.capacity is None:
            return "normal"
        if self.capacity <= 10 and self.charge_status != "charging":
            return "critical"
        if self.capacity <= 20 and self.charge_status != "charging":
            return "warning"
        if self.charge_status in ("charging", "full"):
            return "charging"
        return "normal"

    @property
    def summary(self) -> str:
        if not self.available:
            return self.detail or "Battery status unavailable"
        if not self.present or self.capacity is None:
            return self.detail or "No battery (AC power)"
        lines = [f"Battery {self.status}"]
        if self.power_now:
            lines.append(f"Power draw {self.power_now:.2f} W")
        if self.ac_online is not None:
            lines.append(f"AC adapter: {'online' if self.ac_online else 'offline'}")
        return " · ".join(lines)

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "present": self.present,
            "capacity": self.capacity,
            "status": self.charge_status,
            "ac_online": self.ac_online,
            "power_now": self.power_now,
            "detail": self.detail,
            "title": self.title,
            "label": self.status,
            "icon": self.icon,
            "tone": self.tone,
        }


@dataclass(frozen=True)
class QuickSettingsSnapshot:
    theme_id: str
    network: NetworkQuickState
    bluetooth: BluetoothQuickState
    notifications: NotificationsQuickState
    idle: IdleQuickState
    power: PowerQuickState
    brightness: BrightnessQuickState
    volume: VolumeQuickState
    battery: BatteryQuickState
    networks: tuple[WifiEntry, ...] = ()
    scan_error: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "app_id": APP_ID,
            "theme": self.theme_id,
            "network": self.network.as_dict(),
            "bluetooth": self.bluetooth.as_dict(),
            "notifications": self.notifications.as_dict(),
            "idle": self.idle.as_dict(),
            "power": self.power.as_dict(),
            "brightness": self.brightness.as_dict(),
            "volume": self.volume.as_dict(),
            "battery": self.battery.as_dict(),
            "networks": [entry.as_dict() for entry in self.networks],
            "scan_error": self.scan_error,
        }


# ---------------------------------------------------------------------------
# Collection
# ---------------------------------------------------------------------------


def _collect_network(settings: Settings) -> NetworkQuickState:
    try:
        state = network.network_state(_configured_interface(settings))
    except Exception as exc:  # defensive: one backend must not blank the panel
        return NetworkQuickState(False, detail=failure_detail(exc))
    wifi_present = any(device.kind == "wifi" for device in state.devices)
    status_text = "connected" if state.connected else "disconnected"
    detail = state.detail or (
        f"{status_text} · {len(state.devices)} device(s)" if state.available else ""
    )
    return NetworkQuickState(
        available=bool(state.available),
        wifi_present=wifi_present,
        wifi_enabled=state.wifi_enabled,
        connected=bool(state.connected),
        kind=_clean(state.kind, 24),
        interface=_clean(state.interface, 32),
        connection=_clean(state.connection, 80),
        detail=_clean(detail, 160),
    )


def _collect_bluetooth() -> BluetoothQuickState:
    try:
        state = bluetooth.bluetooth_state()
    except Exception as exc:
        return BluetoothQuickState(False, detail=failure_detail(exc))
    connected = next((device for device in state.devices if device.connected), None)
    return BluetoothQuickState(
        available=bool(state.available),
        powered=bool(state.powered),
        connected=connected is not None,
        connected_name=_clean(connected.name, 64) if connected is not None else "",
        device_count=len(state.devices),
        detail=_clean(state.detail, 160),
    )


def _collect_notifications() -> NotificationsQuickState:
    try:
        state = desktop_services.notification_state()
    except Exception as exc:
        return NotificationsQuickState(False, detail=failure_detail(exc))
    return NotificationsQuickState(
        available=bool(state.available),
        dnd=bool(state.dnd),
        count=int(state.count),
        inhibited=bool(state.inhibited),
        detail=_clean(state.detail, 160),
    )


def _collect_idle() -> IdleQuickState:
    try:
        state = desktop_services.idle_status()
    except Exception as exc:
        return IdleQuickState(False, detail=failure_detail(exc))
    remaining = state.minutes_remaining if isinstance(state.minutes_remaining, int) else None
    return IdleQuickState(
        available=bool(state.available),
        active=bool(state.active),
        minutes_remaining=remaining,
        detail=_clean(state.detail, 160),
    )


def _collect_power() -> PowerQuickState:
    try:
        state = hardware.power_profile_state()
    except Exception as exc:
        return PowerQuickState(False, detail=failure_detail(exc))
    current = _clean(state.current, 32).lower()
    profiles = tuple(_clean(item, 24) for item in state.profiles if _clean(item, 24))
    return PowerQuickState(
        available=bool(state.available),
        current=current,
        profiles=profiles,
        detail=_clean(state.detail, 160),
    )


def _collect_brightness() -> BrightnessQuickState:
    try:
        state = hardware.brightness_state()
    except Exception as exc:
        return BrightnessQuickState(False, detail=failure_detail(exc))
    percent = int(clamp(int(state.percent), 0, 100)) if state.available else 0
    return BrightnessQuickState(
        available=bool(state.available),
        percent=percent,
        detail=_clean(state.detail, 160),
    )


def _collect_volume() -> VolumeQuickState:
    try:
        state = audio.audio_state()
    except Exception as exc:
        return VolumeQuickState(False, detail=failure_detail(exc))
    percent = int(clamp(int(state.volume_percent), 0, 150)) if state.available else 0
    return VolumeQuickState(
        available=bool(state.available),
        percent=percent,
        muted=bool(state.muted),
        detail=_clean(state.detail, 160),
    )


def _collect_battery() -> BatteryQuickState:
    try:
        state = hardware.battery_state()
    except Exception as exc:
        return BatteryQuickState(False, detail=failure_detail(exc))
    capacity = state.capacity if isinstance(state.capacity, int) else None
    if capacity is not None:
        capacity = int(clamp(capacity, 0, 100))
    power_now: float | None = None
    if isinstance(state.power_now, (int, float)) and not isinstance(state.power_now, bool):
        power_now = float(state.power_now)
    return BatteryQuickState(
        available=bool(state.available),
        present=bool(state.present),
        capacity=capacity,
        charge_status=_clean(state.status, 24).lower(),
        ac_online=state.ac_online if isinstance(state.ac_online, bool) else None,
        power_now=power_now,
        detail=_clean(state.detail, 160),
    )


def scan_networks(
    *, rescan: bool = True, interface: str | None = None, settings: Settings | None = None
) -> tuple[WifiEntry, ...]:
    """Scan visible Wi-Fi networks, pinned to the configured real interface."""

    active = settings if settings is not None else load_settings()
    target = interface if interface is not None else _configured_interface(active)
    found = network.scan_wifi(rescan=rescan, interface=target)
    entries: list[WifiEntry] = []
    for item in found:
        entry = WifiEntry.from_network(item)
        if entry.ssid:
            entries.append(entry)
    return tuple(entries)


def with_scan(
    snapshot: QuickSettingsSnapshot,
    *,
    settings: Settings | None = None,
    rescan: bool = True,
) -> QuickSettingsSnapshot:
    """Return a copy carrying fresh scan results or a sanitised scan error."""

    active = settings if settings is not None else load_settings()
    try:
        entries = scan_networks(rescan=rescan, settings=active)
    except Exception as exc:
        return replace(snapshot, networks=(), scan_error=failure_detail(exc))
    return replace(snapshot, networks=entries, scan_error="")


def collect_snapshot(
    settings: Settings | None = None, *, scan: bool = False
) -> QuickSettingsSnapshot:
    """Collect every quick-settings tile, tolerating individual failures."""

    active = settings if settings is not None else load_settings()
    try:
        theme_id = themes.current_theme_id(active)
    except Exception:
        theme_id = themes.DEFAULT_THEME
    snapshot = QuickSettingsSnapshot(
        theme_id=theme_id,
        network=_collect_network(active),
        bluetooth=_collect_bluetooth(),
        notifications=_collect_notifications(),
        idle=_collect_idle(),
        power=_collect_power(),
        brightness=_collect_brightness(),
        volume=_collect_volume(),
        battery=_collect_battery(),
    )
    return with_scan(snapshot, settings=active) if scan else snapshot


def format_snapshot(snapshot: QuickSettingsSnapshot) -> str:
    lines = [
        f"Copper quick settings — {snapshot.theme_id}",
        f"Wi-Fi: {snapshot.network.status} — {snapshot.network.summary}",
        f"Bluetooth: {snapshot.bluetooth.status} — {snapshot.bluetooth.summary}",
        f"Do Not Disturb: {snapshot.notifications.status} — {snapshot.notifications.summary}",
        f"Keep awake: {snapshot.idle.status} — {snapshot.idle.summary}",
        f"Power mode: {snapshot.power.status} — {snapshot.power.summary}",
        f"Brightness: {snapshot.brightness.status}",
        f"Volume: {snapshot.volume.status}",
        f"Battery: {snapshot.battery.status} — {snapshot.battery.summary}",
    ]
    if snapshot.networks:
        lines.append(f"Wi-Fi networks ({len(snapshot.networks)}):")
        for entry in snapshot.networks:
            marker = "*" if entry.in_use else "-"
            lines.append(
                f"  {marker} {entry.ssid}  [{entry.signal}% · {entry.security}]"
            )
    elif snapshot.scan_error:
        lines.append(f"Wi-Fi scan: {snapshot.scan_error}")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Actions used by the GTK view
# ---------------------------------------------------------------------------


def set_wifi(settings: Settings, enabled: bool) -> dict[str, Any]:
    return network.set_wifi_enabled(bool(enabled))


def set_bluetooth(settings: Settings, enabled: bool) -> dict[str, Any]:
    return bluetooth.set_bluetooth_power(bool(enabled))


def set_dnd(settings: Settings, enabled: bool) -> dict[str, Any]:
    return desktop_services.set_dnd(bool(enabled))


def set_idle(settings: Settings, enabled: bool) -> dict[str, Any]:
    state = desktop_services.idle_status()
    if not state.available:
        raise CopperError(state.detail or "idle inhibition is unavailable", code="idle-unavailable")
    if enabled:
        minutes = int(settings.get("idle.default_minutes") or 0)
        return desktop_services.start_idle_inhibitor(minutes)
    return desktop_services.stop_idle_inhibitor()


def cycle_power(settings: Settings) -> dict[str, Any]:
    return hardware.cycle_power_profile()


def set_brightness(settings: Settings, percent: float) -> dict[str, Any]:
    return hardware.set_brightness(percent)


def set_volume(settings: Settings, percent: float) -> dict[str, Any]:
    return audio.set_volume(percent)


def toggle_mute(settings: Settings) -> dict[str, Any]:
    return audio.toggle_mute()


def connect_network(
    settings: Settings, ssid: str, password: str | None = None
) -> dict[str, Any]:
    """Connect through the shared NetworkManager helper (password on stdin)."""

    return network.connect_wifi(
        ssid,
        password,
        interface=_configured_interface(settings),
    )


def disconnect_network(settings: Settings) -> dict[str, Any]:
    return network.disconnect_wifi(_configured_interface(settings))


def open_control_centre(settings: Settings) -> dict[str, Any]:
    from .session import open_panel

    return open_panel()


def open_settings(settings: Settings) -> dict[str, Any]:
    from .session import open_desktop_settings

    return open_desktop_settings()


# ---------------------------------------------------------------------------
# Theme-derived stylesheet
# ---------------------------------------------------------------------------


def resolve_theme(settings: Settings | None = None) -> tuple[str, dict[str, str]]:
    """Return the active theme id and validated colour roles."""

    active = settings if settings is not None else load_settings()
    try:
        ident = themes.current_theme_id(active)
    except Exception:
        ident = themes.DEFAULT_THEME
    roles = dict(_FALLBACK_ROLES)
    resolved_id = ident
    try:
        theme = themes.get_theme(ident)
    except Exception:
        resolved_id = themes.DEFAULT_THEME
        try:
            theme = themes.get_theme(resolved_id)
        except Exception:
            theme = None
    if theme is not None:
        for key, value in theme.gtk_roles().items():
            if isinstance(value, str) and _HEX_RE.match(value):
                roles[key] = value
    for key, fallback in _FALLBACK_ROLES.items():
        if key not in roles or not _HEX_RE.match(str(roles.get(key, ""))):
            roles[key] = fallback
    return resolved_id, roles


def _rgb(color: str) -> tuple[int, int, int]:
    return int(color[1:3], 16), int(color[3:5], 16), int(color[5:7], 16)


def _rgba(color: str, alpha: float) -> str:
    red, green, blue = _rgb(color)
    return f"rgba({red}, {green}, {blue}, {alpha:.2f})"


_STYLESHEET = """/* Generated by Copper Desktop quick settings from the active theme. */
* {
    font-family: "JetBrains Mono", "Fira Code", "DejaVu Sans Mono", monospace;
    font-size: 12px;
}
window.qs-window,
window.qs-window.background {
    background-color: transparent;
    background-image: none;
    color: __FG__;
}
.qs-root {
    background-color: __BG_WINDOW__;
    color: __FG__;
    border: 1px solid __BORDER_DIM__;
    border-radius: 8px;
    padding: 14px 12px;
}
.qs-header-title {
    font-size: 13px;
    font-weight: 700;
    color: __FG__;
}
.qs-header-subtitle {
    font-size: 10px;
    color: __MUTED__;
}
.qs-icon-button {
    background-color: transparent;
    background-image: none;
    box-shadow: none;
    border: 1px solid transparent;
    border-radius: 5px;
    color: __MUTED__;
    padding: 3px;
    min-width: 24px;
    min-height: 24px;
}
.qs-icon-button:hover {
    background-color: __ACCENT_BG__;
    border-color: __BORDER_DIM__;
    color: __ACCENT__;
}
button.qs-tile {
    background-color: __SURFACE__;
    background-image: none;
    box-shadow: none;
    border: 1px solid __BORDER_DIM__;
    border-radius: 6px;
    color: __FG__;
    padding: 8px;
    min-width: 0;
    min-height: 64px;
    transition: background-color 120ms ease, border-color 120ms ease;
}
button.qs-tile:hover {
    background-color: __SURFACE_HOVER__;
    border-color: __ACCENT_DIM__;
}
button.qs-tile.active {
    background-color: __ACCENT_BG__;
    border-color: __ACCENT__;
}
button.qs-tile.active:hover {
    background-color: __ACCENT_BG_STRONG__;
    border-color: __ACCENT__;
}
button.qs-tile:disabled {
    opacity: 0.55;
}
.qs-tile-title {
    font-size: 10px;
    font-weight: 700;
    color: __FG__;
}
.qs-tile-subtitle {
    font-size: 10px;
    color: __MUTED__;
}
.qs-tile-icon {
    color: __MUTED__;
}
button.qs-tile.active .qs-tile-title,
button.qs-tile.active .qs-tile-icon,
button.qs-tile.active .qs-tile-chevron {
    color: __ACCENT__;
}
button.qs-tile.active .qs-tile-subtitle {
    color: __FG__;
}
.qs-root scrolledwindow,
.qs-root viewport {
    background-color: transparent;
    border: none;
}
.qs-root scrollbar {
    background-color: transparent;
    border: none;
}
.qs-root scrollbar slider {
    min-width: 4px;
    border-radius: 2px;
    background-color: __BORDER_DIM__;
}
.qs-root scrollbar slider:hover {
    background-color: __ACCENT_DIM__;
}
.qs-slider-row {
    padding: 3px 2px;
}
.qs-slider-icon {
    color: __ACCENT__;
    min-width: 22px;
}
.qs-slider-value {
    color: __MUTED__;
    font-size: 11px;
    min-width: 40px;
}
scale.qs-scale {
    padding: 0;
}
scale.qs-scale trough {
    min-height: 4px;
    border: none;
    border-radius: 2px;
    background-color: __TRACK__;
}
scale.qs-scale highlight {
    min-height: 4px;
    border: none;
    border-radius: 2px;
    background-color: __ACCENT__;
}
scale.qs-scale slider {
    min-width: 12px;
    min-height: 12px;
    border: 1px solid __ACCENT__;
    border-radius: 7px;
    background-color: __FG__;
    box-shadow: none;
}
scale.qs-scale:disabled {
    opacity: 0.4;
}
.qs-status {
    color: __MUTED__;
    font-size: 10px;
}
.qs-status.error {
    color: __DANGER__;
}
.qs-switch {
    background-color: __TRACK__;
    border: 1px solid __BORDER_DIM__;
    border-radius: 11px;
    min-width: 38px;
    min-height: 20px;
}
.qs-switch:checked {
    background-color: __ACCENT__;
    border-color: __ACCENT__;
}
.qs-switch slider {
    background-color: __FG__;
    border: none;
    border-radius: 8px;
    min-width: 16px;
    min-height: 16px;
}
.qs-muted-label {
    color: __MUTED__;
    font-size: 10px;
}
.qs-panel-label {
    color: __FG__;
    font-size: 11px;
    font-weight: 700;
}
.qs-section-rule {
    background-color: __BORDER_DIM__;
    min-height: 1px;
}
button.qs-network-row {
    background-color: transparent;
    background-image: none;
    box-shadow: none;
    border: 1px solid transparent;
    border-radius: 6px;
    padding: 7px 8px;
    color: __FG__;
}
button.qs-network-row:hover {
    background-color: __SURFACE__;
    border-color: __BORDER_DIM__;
}
button.qs-network-row.connected {
    background-color: __ACCENT_BG__;
    border-color: __ACCENT_DIM__;
}
.qs-network-name {
    font-size: 11px;
    font-weight: 700;
    color: __FG__;
}
.qs-network-meta {
    font-size: 10px;
    color: __MUTED__;
}
.qs-network-icon {
    color: __ACCENT__;
}
button.qs-network-row.connected .qs-network-name {
    color: __ACCENT__;
}
.qs-network-actions {
    padding: 2px 10px 8px 34px;
}
entry.qs-entry {
    background-color: __BG__;
    background-image: none;
    box-shadow: none;
    color: __FG__;
    border: 1px solid __BORDER_DIM__;
    border-radius: 5px;
    padding: 6px 8px;
    caret-color: __ACCENT__;
    -GtkWidget-selection-background-color: __ACCENT__;
    -GtkWidget-selection-color: __BG__;
}
entry.qs-entry:focus {
    border-color: __ACCENT__;
}
entry.qs-entry:disabled {
    opacity: 0.5;
}
button.qs-primary {
    background-color: __ACCENT_BG_STRONG__;
    background-image: none;
    box-shadow: none;
    border: 1px solid __ACCENT__;
    border-radius: 6px;
    color: __FG__;
    padding: 6px 10px;
    font-weight: 700;
}
button.qs-primary:hover {
    background-color: __ACCENT_BG__;
}
button.qs-secondary {
    background-color: __SURFACE__;
    background-image: none;
    box-shadow: none;
    border: 1px solid __BORDER_DIM__;
    border-radius: 6px;
    color: __FG__;
    padding: 6px 10px;
}
button.qs-secondary:hover {
    background-color: __SURFACE_HOVER__;
    border-color: __ACCENT_DIM__;
}
button.qs-danger {
    background-color: transparent;
    background-image: none;
    box-shadow: none;
    border: 1px solid __DANGER_DIM__;
    border-radius: 6px;
    color: __DANGER__;
    padding: 6px 10px;
}
button.qs-danger:hover {
    background-color: __DANGER_BG__;
    border-color: __DANGER__;
}
button.qs-primary:disabled,
button.qs-secondary:disabled,
button.qs-danger:disabled {
    opacity: 0.45;
}
.qs-empty-title {
    color: __FG__;
    font-size: 12px;
    font-weight: 700;
}
.qs-empty-detail {
    color: __MUTED__;
    font-size: 10px;
}
.qs-footer {
    border-top: 1px solid __BORDER_DIM__;
    padding-top: 8px;
}
.qs-battery-text {
    color: __MUTED__;
    font-size: 11px;
}
.qs-battery-icon {
    color: __ACCENT__;
}
.qs-battery-icon.normal {
    color: __ACCENT__;
}
.qs-battery-icon.charging {
    color: __SUCCESS__;
}
.qs-battery-icon.warning {
    color: __WARNING__;
}
.qs-battery-icon.critical {
    color: __DANGER__;
}
.qs-footer-action {
    background-color: transparent;
    background-image: none;
    box-shadow: none;
    border: 1px solid transparent;
    border-radius: 5px;
    color: __MUTED__;
    padding: 3px 6px;
    font-size: 10px;
}
.qs-footer-action:hover {
    background-color: __ACCENT_BG__;
    border-color: __BORDER_DIM__;
    color: __ACCENT__;
}
"""


def build_stylesheet(settings: Settings | None = None) -> str:
    """Generate the quick-settings CSS from the active Copper theme."""

    _ident, roles = resolve_theme(settings)
    accent = roles["copper_accent"]
    bg = roles["copper_bg"]
    fg = roles["copper_fg"]
    surface = roles["copper_surface"]
    border = roles["copper_border"]
    danger = roles["copper_danger"]
    warning = roles["copper_warning"]
    tokens = {
        "__BG_WINDOW__": _rgba(bg, 0.98),
        "__BG__": bg,
        "__FG__": fg,
        "__SURFACE__": _rgba(surface, 0.72),
        "__SURFACE_HOVER__": _rgba(surface, 0.98),
        "__ACCENT__": accent,
        "__ACCENT_DIM__": _rgba(accent, 0.55),
        "__ACCENT_BG__": _rgba(accent, 0.18),
        "__ACCENT_BG_STRONG__": _rgba(accent, 0.30),
        "__BORDER_DIM__": _rgba(border, 0.45),
        "__TRACK__": _rgba(border, 0.30),
        "__MUTED__": roles["copper_muted"],
        "__SUCCESS__": roles["copper_success"],
        "__WARNING__": warning,
        "__DANGER__": danger,
        "__DANGER_DIM__": _rgba(danger, 0.55),
        "__DANGER_BG__": _rgba(danger, 0.14),
    }
    css = _STYLESHEET
    for token, value in tokens.items():
        css = css.replace(token, value)
    return css
