"""Hardware-facing status: battery, brightness, power profiles and vitals.

All probes are read-only unless the matching setter is called.  Sysfs roots
can be redirected with ``COPPER_SYSFS_POWER_SUPPLY`` and
``COPPER_SYSFS_THERMAL`` so tests and doctor checks never need real hardware.
"""

from __future__ import annotations

import os
import re
import shutil
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .core import CopperError, clamp, have, run, sanitize_multiline

_PROFILE_RE = re.compile(r"^[a-z][a-z0-9-]{1,24}$")
_BRIGHTNESS_LINE_RE = re.compile(
    r"^(?P<device>[^,]+),(?P<kind>[^,]+),(?P<current>\d+),(?P<maximum>\d+),(?P<percent>\d+)%$"
)
_POWER_PROFILES = ("power-saver", "balanced", "performance")


def _power_supply_root() -> Path:
    override = os.environ.get("COPPER_SYSFS_POWER_SUPPLY", "").strip()
    return Path(override) if override else Path("/sys/class/power_supply")


def _thermal_root() -> Path:
    override = os.environ.get("COPPER_SYSFS_THERMAL", "").strip()
    return Path(override) if override else Path("/sys/class/thermal")


def _read_small(path: Path) -> str:
    try:
        if path.stat().st_size > 4096:
            return ""
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return ""


@dataclass(frozen=True)
class BrightnessState:
    available: bool
    percent: int = 0
    current: int = 0
    maximum: int = 0
    device: str = ""
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "percent": self.percent,
            "current": self.current,
            "maximum": self.maximum,
            "device": self.device,
            "detail": self.detail,
        }


def _parse_brightnessctl(output: str) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    for line in output.splitlines():
        match = _BRIGHTNESS_LINE_RE.match(line.strip())
        if not match:
            continue
        current = int(match.group("current"))
        maximum = int(match.group("maximum"))
        if maximum <= 0:
            continue
        rows.append(
            {
                "device": sanitize_multiline(match.group("device"), limit=48),
                "kind": sanitize_multiline(match.group("kind"), limit=24),
                "current": current,
                "maximum": maximum,
                "percent": max(0, min(100, int(match.group("percent")))),
            }
        )
    return rows


def brightness_state() -> BrightnessState:
    if not have("brightnessctl"):
        return BrightnessState(False, detail="brightnessctl is not installed")
    result = run(["brightnessctl", "-m", "info"], timeout=2.0)
    if not result.ok:
        detail = result.first_line or "no backlight device"
        if "no devices" in detail.lower() or "permission" in detail.lower():
            return BrightnessState(False, detail=detail)
        return BrightnessState(False, detail=detail)
    rows = _parse_brightnessctl(result.stdout)
    if not rows:
        return BrightnessState(False, detail="brightnessctl reported no usable backlight")
    rows.sort(key=lambda row: (row["kind"] != "backlight", -row["percent"]))
    row = rows[0]
    return BrightnessState(
        True,
        percent=row["percent"],
        current=row["current"],
        maximum=row["maximum"],
        device=row["device"],
    )


def set_brightness(percent: float, *, notify: bool = False) -> dict[str, Any]:
    target = int(round(clamp(float(percent), 1.0, 100.0)))
    if not have("brightnessctl"):
        raise CopperError("brightnessctl is not installed", code="missing-brightnessctl")
    result = run(["brightnessctl", "--class=backlight", "set", f"{target}%"], timeout=3.0)
    if not result.ok:
        raise CopperError(f"could not set brightness: {result.first_line}", code="brightness-failed")
    state = brightness_state()
    if notify:
        from .core import notify

        notify("Brightness", f"{state.percent if state.available else target}%", icon="display-brightness-symbolic")
    return {"changed": "brightness", "target": target, "state": state.as_dict()}


def change_brightness(delta: float, *, notify: bool = False) -> dict[str, Any]:
    state = brightness_state()
    if not state.available:
        raise CopperError(f"brightness is unavailable: {state.detail or 'no backlight'}", code="brightness-unavailable")
    return set_brightness(state.percent + delta, notify=notify)


def brightness_up(step: float = 5, *, notify: bool = False) -> dict[str, Any]:
    return change_brightness(abs(float(step)), notify=notify)


def brightness_down(step: float = 5, *, notify: bool = False) -> dict[str, Any]:
    return change_brightness(-abs(float(step)), notify=notify)


@dataclass(frozen=True)
class BatteryState:
    available: bool
    present: bool = False
    capacity: int | None = None
    status: str = ""
    ac_online: bool | None = None
    power_now: float | None = None
    energy_full: float | None = None
    cycles: int | None = None
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "present": self.present,
            "capacity": self.capacity,
            "status": self.status,
            "ac_online": self.ac_online,
            "power_now": self.power_now,
            "energy_full": self.energy_full,
            "cycles": self.cycles,
            "detail": self.detail,
        }


def battery_state() -> BatteryState:
    root = _power_supply_root()
    try:
        entries = sorted(root.iterdir(), key=lambda item: item.name)
    except OSError:
        return BatteryState(False, detail=f"no power-supply directory at {root}")
    ac_online: bool | None = None
    for entry in entries:
        if not entry.is_dir():
            continue
        kind = _read_small(entry / "type").lower()
        if kind in ("mains", "usb", "wireless"):
            raw = _read_small(entry / "online")
            if raw in ("0", "1"):
                ac_online = raw == "1"
                break
    for entry in entries:
        if not entry.is_dir():
            continue
        if _read_small(entry / "type").lower() != "battery":
            continue
        if _read_small(entry / "present") == "0":
            continue
        raw_capacity = _read_small(entry / "capacity")
        capacity: int | None = None
        if raw_capacity.isdigit():
            capacity = max(0, min(100, int(raw_capacity)))
        status = sanitize_multiline(_read_small(entry / "status") or "unknown", limit=24).lower()
        power_now: float | None = None
        raw_power = _read_small(entry / "power_now")
        if raw_power.isdigit():
            power_now = int(raw_power) / 1_000_000.0
        energy_full: float | None = None
        for name in ("energy_full", "charge_full"):
            raw_energy = _read_small(entry / name)
            if raw_energy.isdigit():
                energy_full = int(raw_energy) / 1_000_000.0
                break
        cycles: int | None = None
        raw_cycles = _read_small(entry / "cycle_count")
        if raw_cycles.isdigit():
            cycles = int(raw_cycles)
        return BatteryState(
            True,
            True,
            capacity,
            status,
            ac_online,
            power_now if power_now and power_now > 0 else None,
            energy_full if energy_full and energy_full > 0 else None,
            cycles,
        )
    return BatteryState(True, False, ac_online=ac_online, detail="no battery present")


def battery_summary() -> dict[str, Any]:
    state = battery_state()
    if not state.available or not state.present or state.capacity is None:
        return {
            "text": "ac",
            "tooltip": state.detail or "No battery (AC power)",
            "class": "ac",
        }
    css = "discharging"
    if state.status == "charging":
        css = "charging"
    elif state.status == "full":
        css = "full"
    elif state.capacity <= 10:
        css = "critical"
    elif state.capacity <= 20:
        css = "warning"
    elif state.status == "discharging":
        css = "discharging"
    else:
        css = "ac"
    lines = [f"Battery {state.capacity}% — {state.status or 'unknown'}"]
    if state.power_now:
        lines.append(f"Power draw {state.power_now:.2f} W")
    if state.ac_online is not None:
        lines.append(f"AC adapter: {'online' if state.ac_online else 'offline'}")
    if state.cycles is not None:
        lines.append(f"Charge cycles: {state.cycles}")
    return {"text": f"{state.capacity}%", "tooltip": "\n".join(lines), "class": css}


@dataclass(frozen=True)
class PowerProfileState:
    available: bool
    current: str = ""
    profiles: tuple[str, ...] = ()
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "current": self.current,
            "profiles": list(self.profiles),
            "detail": self.detail,
        }


def _profile_choices() -> list[str]:
    if not have("powerprofilesctl"):
        return []
    result = run(["powerprofilesctl", "list"], timeout=2.0)
    output = result.stdout if result.ok else ""
    choices: list[str] = []
    for line in output.splitlines():
        stripped = line.strip()
        if not stripped.endswith(":"):
            continue
        name = stripped[:-1].strip()
        if name and not name.startswith("*") and _PROFILE_RE.match(name) and name in _POWER_PROFILES:
            choices.append(name)
    return sorted(set(choices), key=lambda name: _POWER_PROFILES.index(name))


def power_profile_state() -> PowerProfileState:
    if not have("powerprofilesctl"):
        return PowerProfileState(False, detail="power-profiles-daemon is not installed")
    result = run(["powerprofilesctl", "get"], timeout=2.0)
    if not result.ok:
        return PowerProfileState(False, detail=result.first_line or "power-profiles-daemon is not running")
    current = sanitize_multiline(result.stdout, limit=32).lower()
    if not _PROFILE_RE.match(current):
        return PowerProfileState(False, detail="powerprofilesctl returned an unknown profile")
    profiles = tuple(_profile_choices()) or _POWER_PROFILES
    return PowerProfileState(True, current, profiles)


def set_power_profile(profile: str) -> dict[str, Any]:
    value = profile.strip().lower()
    if not _PROFILE_RE.match(value) or value not in _POWER_PROFILES:
        raise CopperError(
            f"power profile must be one of: {', '.join(_POWER_PROFILES)}",
            code="invalid-profile",
        )
    state = power_profile_state()
    if not state.available:
        raise CopperError(state.detail or "power profiles are unavailable", code="profile-unavailable")
    if value not in state.profiles:
        raise CopperError(
            f"profile {value!r} is not offered on this machine ({', '.join(state.profiles)})",
            code="profile-unsupported",
        )
    result = run(["powerprofilesctl", "set", value], timeout=4.0)
    if not result.ok:
        raise CopperError(f"could not set power profile: {result.first_line}", code="profile-failed")
    return {"current": value, "state": power_profile_state().as_dict()}


def cycle_power_profile() -> dict[str, Any]:
    state = power_profile_state()
    if not state.available:
        raise CopperError(state.detail or "power profiles are unavailable", code="profile-unavailable")
    ordered = list(state.profiles) or list(_POWER_PROFILES)
    try:
        index = ordered.index(state.current)
    except ValueError:
        index = -1
    return set_power_profile(ordered[(index + 1) % len(ordered)])


def power_profile_summary() -> dict[str, Any]:
    state = power_profile_state()
    if not state.available:
        return {
            "text": "power",
            "tooltip": state.detail or "Power profiles unavailable",
            "class": "unavailable",
        }
    labels = {"power-saver": "saver", "balanced": "balanced", "performance": "boost"}
    return {
        "text": labels.get(state.current, state.current),
        "tooltip": f"Power profile: {state.current}\nClick to cycle; right-click for the panel",
        "class": state.current,
    }


def _memory_info() -> dict[str, int]:
    data: dict[str, int] = {}
    try:
        text = Path("/proc/meminfo").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return data
    for line in text.splitlines()[:40]:
        if ":" not in line:
            continue
        key, rest = line.split(":", 1)
        parts = rest.strip().split()
        if parts and parts[0].isdigit():
            data[key.strip()] = int(parts[0]) * 1024
    return data


def _cpu_temperature() -> float | None:
    root = _thermal_root()
    try:
        zones = sorted(root.glob("thermal_zone*"), key=lambda item: item.name)
    except OSError:
        return None
    readings: list[float] = []
    for zone in zones:
        raw = _read_small(zone / "temp")
        if not raw or not re.match(r"^-?\d+$", raw):
            continue
        value = int(raw)
        if value > 1000:
            value = value / 1000.0
        if 0.0 < value < 150.0:
            readings.append(value)
    return max(readings) if readings else None


def system_vitals() -> dict[str, Any]:
    """Collect load, memory, root filesystem, uptime and temperature."""

    info: dict[str, Any] = {}
    try:
        load = Path("/proc/loadavg").read_text(encoding="utf-8", errors="replace").split()
        info["load"] = [float(load[0]), float(load[1]), float(load[2])]
        info["running_tasks"] = int(load[3].split("/")[0]) if len(load) > 3 and "/" in load[3] else None
    except (OSError, ValueError, IndexError):
        info["load"] = [0.0, 0.0, 0.0]
    memory = _memory_info()
    total = memory.get("MemTotal", 0)
    available = memory.get("MemAvailable", memory.get("MemFree", 0))
    info["memory_total_bytes"] = total
    info["memory_available_bytes"] = available
    info["memory_used_bytes"] = max(0, total - available)
    info["memory_percent"] = round(100.0 * (total - available) / total, 1) if total else 0.0
    try:
        usage = shutil.disk_usage("/")
        info["disk_total_bytes"] = usage.total
        info["disk_free_bytes"] = usage.free
        info["disk_percent"] = round(100.0 * usage.used / usage.total, 1) if usage.total else 0.0
    except OSError:
        info["disk_total_bytes"] = 0
        info["disk_free_bytes"] = 0
        info["disk_percent"] = 0.0
    try:
        uptime_text = Path("/proc/uptime").read_text(encoding="utf-8", errors="replace").split()[0]
        info["uptime_seconds"] = int(float(uptime_text))
    except (OSError, ValueError, IndexError):
        info["uptime_seconds"] = 0
    temperature = _cpu_temperature()
    info["temperature_c"] = round(temperature, 1) if temperature is not None else None
    hostname = os.environ.get("HOSTNAME", "").strip()
    if not hostname:
        try:
            hostname = Path("/proc/sys/kernel/hostname").read_text(encoding="utf-8", errors="replace").strip()
        except OSError:
            hostname = ""
    info["hostname"] = sanitize_multiline(hostname, limit=64)
    return info


def format_vitals(info: dict[str, Any]) -> str:
    load = info.get("load") or [0.0, 0.0, 0.0]
    memory = info.get("memory_used_bytes", 0)
    total = info.get("memory_total_bytes", 0)

    def gib(value: float | int) -> str:
        return f"{float(value) / (1024 ** 3):.1f}"

    lines = [
        f"Host: {info.get('hostname') or 'unknown'}",
        f"Load: {load[0]:.2f} {load[1]:.2f} {load[2]:.2f}",
        f"Memory: {gib(memory)} / {gib(total)} GiB ({info.get('memory_percent', 0)}%)",
        f"Disk /: {info.get('disk_percent', 0)}% used, {gib(info.get('disk_free_bytes', 0))} GiB free",
        f"Uptime: {int(info.get('uptime_seconds', 0)) // 3600}h {(int(info.get('uptime_seconds', 0)) % 3600) // 60}m",
    ]
    temperature = info.get("temperature_c")
    if temperature is not None:
        lines.append(f"Temperature: {temperature} °C")
    return "\n".join(lines)


def vitals_summary() -> dict[str, Any]:
    info = system_vitals()
    load = info.get("load") or [0.0, 0.0, 0.0]
    temperature = info.get("temperature_c")
    tooltip = format_vitals(info)
    css = "normal"
    if info.get("memory_percent", 0.0) >= 90.0 or load[0] >= (os.cpu_count() or 1) * 2:
        css = "high"
    elif info.get("memory_percent", 0.0) >= 75.0 or load[0] >= (os.cpu_count() or 1):
        css = "elevated"
    text = f"load {load[0]:.1f}"
    if temperature is not None:
        text += f"  {temperature:.0f}°"
    return {"text": text, "tooltip": tooltip, "class": css, "vitals": info}
