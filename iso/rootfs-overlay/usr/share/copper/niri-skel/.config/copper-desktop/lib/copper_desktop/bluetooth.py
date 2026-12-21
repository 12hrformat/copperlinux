"""Bluetooth status and device helpers backed by ``bluetoothctl``.

Bluetooth is optional in the image: if BlueZ's tools are absent the functions
return an explicit unavailable state instead of crashing a panel or the bar.
MAC addresses are validated before they can reach an argument list.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Any

from .core import CopperError, have, run, sanitize_multiline

_MAC_RE = re.compile(r"^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")
_DEVICE_LINE_RE = re.compile(r"^Device\s+([0-9A-Fa-f:]{17})\s+(.*)$")
_NEW_DEVICE_RE = re.compile(r"\[NEW\]\s+Device\s+([0-9A-Fa-f:]{17})\s+(.*)$")


@dataclass(frozen=True)
class BluetoothDevice:
    address: str
    name: str
    paired: bool = False
    connected: bool = False
    trusted: bool = False
    battery: int | None = None

    def as_dict(self) -> dict[str, Any]:
        return {
            "address": self.address,
            "name": self.name,
            "paired": self.paired,
            "connected": self.connected,
            "trusted": self.trusted,
            "battery": self.battery,
        }


@dataclass(frozen=True)
class BluetoothState:
    available: bool
    powered: bool
    discoverable: bool = False
    discovering: bool = False
    alias: str = ""
    address: str = ""
    devices: tuple[BluetoothDevice, ...] = ()
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "powered": self.powered,
            "discoverable": self.discoverable,
            "discovering": self.discovering,
            "alias": self.alias,
            "address": self.address,
            "devices": [device.as_dict() for device in self.devices],
            "detail": self.detail,
        }


def _validate_mac(address: str) -> str:
    value = address.strip()
    if not _MAC_RE.match(value):
        raise CopperError(f"invalid Bluetooth address {address!r}", code="invalid-mac")
    return value.upper()


def _controller_info() -> dict[str, str]:
    if not have("bluetoothctl"):
        return {}
    result = run(["bluetoothctl", "show"], timeout=4.0)
    if not result.ok:
        return {}
    fields: dict[str, str] = {}
    for line in result.stdout.splitlines():
        if ":" not in line:
            continue
        key, value = line.split(":", 1)
        fields[key.strip().lower()] = sanitize_multiline(value, limit=120)
    return fields


def _parse_yes(fields: dict[str, str], key: str) -> bool:
    return fields.get(key, "").strip().lower() == "yes"


def _device_info(address: str) -> dict[str, str]:
    result = run(["bluetoothctl", "info", address], timeout=4.0)
    if not result.ok:
        return {}
    fields: dict[str, str] = {}
    for line in result.stdout.splitlines():
        if ":" not in line:
            continue
        key, value = line.split(":", 1)
        fields[key.strip().lower()] = sanitize_multiline(value, limit=120)
    return fields


def _paired_devices() -> list[BluetoothDevice]:
    result = run(["bluetoothctl", "devices", "Paired"], timeout=4.0)
    if not result.ok:
        result = run(["bluetoothctl", "devices"], timeout=4.0)
    if not result.ok:
        return []
    seen: set[str] = set()
    devices: list[BluetoothDevice] = []
    for line in result.stdout.splitlines():
        match = _DEVICE_LINE_RE.match(line.strip())
        if not match:
            continue
        address = match.group(1).upper()
        if address in seen:
            continue
        seen.add(address)
        name = sanitize_multiline(match.group(2), limit=64) or address
        info = _device_info(address)
        battery: int | None = None
        raw_battery = info.get("battery percentage", "")
        battery_match = re.search(r"\((\d+)\)", raw_battery)
        if battery_match:
            battery = max(0, min(100, int(battery_match.group(1))))
        devices.append(
            BluetoothDevice(
                address=address,
                name=name,
                paired=True if "paired" not in info else _parse_yes(info, "paired"),
                connected=_parse_yes(info, "connected"),
                trusted=_parse_yes(info, "trusted"),
                battery=battery,
            )
        )
        if len(devices) >= 40:
            break
    return devices


def bluetooth_state() -> BluetoothState:
    if not have("bluetoothctl"):
        return BluetoothState(False, False, detail="bluetoothctl (BlueZ) is not installed")
    fields = _controller_info()
    if not fields:
        probe = run(["bluetoothctl", "list"], timeout=3.0)
        if probe.ok and probe.stdout.strip():
            return BluetoothState(
                True,
                False,
                detail="a Bluetooth controller exists but did not report power state",
            )
        return BluetoothState(True, False, detail="no Bluetooth controller found")
    powered = _parse_yes(fields, "powered")
    devices = _paired_devices() if powered else []
    return BluetoothState(
        True,
        powered,
        discoverable=_parse_yes(fields, "discoverable"),
        discovering=_parse_yes(fields, "discovering"),
        alias=fields.get("alias", "") or fields.get("name", ""),
        address=fields.get("controller", "").split(" ", 1)[0],
        devices=tuple(devices),
    )


def set_bluetooth_power(enabled: bool) -> dict[str, Any]:
    if not have("bluetoothctl"):
        raise CopperError("bluetoothctl is not installed", code="missing-bluetooth")
    result = run(["bluetoothctl", "power", "on" if enabled else "off"], timeout=8.0)
    if not result.ok:
        raise CopperError(
            f"could not turn Bluetooth {'on' if enabled else 'off'}: {result.first_line}",
            code="bluetooth-power-failed",
        )
    return {"powered": bool(enabled), "state": bluetooth_state().as_dict()}


def scan_bluetooth(seconds: int = 6) -> list[BluetoothDevice]:
    if not have("bluetoothctl"):
        raise CopperError("bluetoothctl is not installed", code="missing-bluetooth")
    state = bluetooth_state()
    if not state.available:
        raise CopperError(state.detail or "Bluetooth is unavailable", code="bluetooth-unavailable")
    if not state.powered:
        raise CopperError("Bluetooth is powered off", code="bluetooth-off")
    duration = max(2, min(int(seconds), 20))
    result = run(["bluetoothctl", "--timeout", str(duration), "scan", "on"], timeout=float(duration + 4))
    # `bluetoothctl --timeout ... scan on` may exit 0 or be interrupted by the
    # timeout; both can carry useful discovered-device lines.
    found: dict[str, BluetoothDevice] = {}
    for line in (result.stdout + "\n" + result.stderr).splitlines():
        match = _NEW_DEVICE_RE.search(line)
        if not match:
            continue
        address = match.group(1).upper()
        name = sanitize_multiline(match.group(2), limit=64) or address
        found[address] = BluetoothDevice(address=address, name=name)
    for device in state.devices:
        found.setdefault(device.address, device)
    if not found and not result.ok:
        raise CopperError(f"Bluetooth scan failed: {result.first_line}", code="bluetooth-scan-failed")
    return sorted(found.values(), key=lambda item: (not item.paired, not item.connected, item.name.lower()))


def connect_bluetooth(address: str) -> dict[str, Any]:
    if not have("bluetoothctl"):
        raise CopperError("bluetoothctl is not installed", code="missing-bluetooth")
    mac = _validate_mac(address)
    result = run(["bluetoothctl", "connect", mac], timeout=18.0)
    if not result.ok:
        raise CopperError(f"could not connect {mac}: {result.first_line}", code="bluetooth-connect-failed")
    return {"address": mac, "connected": True, "detail": sanitize_multiline(result.first_line, limit=120)}


def disconnect_bluetooth(address: str) -> dict[str, Any]:
    if not have("bluetoothctl"):
        raise CopperError("bluetoothctl is not installed", code="missing-bluetooth")
    mac = _validate_mac(address)
    result = run(["bluetoothctl", "disconnect", mac], timeout=10.0)
    if not result.ok:
        raise CopperError(f"could not disconnect {mac}: {result.first_line}", code="bluetooth-disconnect-failed")
    return {"address": mac, "connected": False}


def bluetooth_summary() -> dict[str, Any]:
    state = bluetooth_state()
    if not state.available:
        return {"text": "bt off", "tooltip": state.detail or "Bluetooth unavailable", "class": "unavailable"}
    if not state.powered:
        return {"text": "bt off", "tooltip": state.detail or "Bluetooth powered off", "class": "disabled"}
    connected = [device for device in state.devices if device.connected]
    if connected:
        name = connected[0].name
        battery = connected[0].battery
        suffix = f" {battery}%" if battery is not None else ""
        return {
            "text": f"bt {sanitize_multiline(name, limit=18)}{suffix}",
            "tooltip": f"Bluetooth: {name}\n{connected[0].address}",
            "class": "connected",
        }
    count = len(state.devices)
    return {
        "text": "bt on",
        "tooltip": f"Bluetooth on — {count} paired device(s)",
        "class": "on",
    }


def format_bluetooth_state(state: BluetoothState) -> str:
    if not state.available:
        return f"Bluetooth: unavailable ({state.detail or 'bluetoothctl missing'})"
    if not state.powered:
        return f"Bluetooth: powered off{(' — ' + state.detail) if state.detail else ''}"
    lines = [f"Bluetooth: on ({state.alias or state.address or 'controller'})"]
    if not state.devices:
        lines.append("  no paired devices")
    for device in state.devices:
        flags = []
        if device.connected:
            flags.append("connected")
        if device.trusted:
            flags.append("trusted")
        if device.battery is not None:
            flags.append(f"battery {device.battery}%")
        suffix = f" [{' '.join(flags)}]" if flags else ""
        lines.append(f"  {device.address}  {device.name}{suffix}")
    return "\n".join(lines)
