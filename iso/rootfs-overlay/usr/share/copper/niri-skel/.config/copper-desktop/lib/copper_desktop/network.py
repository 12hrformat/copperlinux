"""NetworkManager status and Wi-Fi helpers.

Everything goes through ``nmcli``.  Passwords are never placed in argv: when
one is supplied it is sent on stdin to ``nmcli --ask``.  Command failures are
reported with nmcli's own (sanitised) explanation instead of guessing.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .core import CopperError, first_available, have, run, sanitize_multiline

_SSID_UNSAFE_RE = re.compile(r"[\x00-\x1f\x7f]")
_MAC_RE = re.compile(r"^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")
_IFACE_RE = re.compile(r"^(?!\.)[A-Za-z0-9_.+-]{1,15}$")
_SYSFS_NET = Path("/sys/class/net")
_VIRTUAL_WIFI_DRIVERS = frozenset({"mac80211_hwsim", "virt_wifi"})


def _split_terse(line: str) -> list[str]:
    """Split nmcli terse output on unescaped colons and unescape values."""

    fields: list[str] = []
    current: list[str] = []
    index = 0
    while index < len(line):
        ch = line[index]
        if ch == "\\" and index + 1 < len(line):
            current.append(line[index + 1])
            index += 2
            continue
        if ch == ":":
            fields.append("".join(current))
            current = []
            index += 1
            continue
        current.append(ch)
        index += 1
    fields.append("".join(current))
    return fields


@dataclass(frozen=True)
class NetworkDevice:
    device: str
    kind: str
    state: str
    connection: str

    def as_dict(self) -> dict[str, Any]:
        return {
            "device": self.device,
            "type": self.kind,
            "state": self.state,
            "connection": self.connection,
        }


@dataclass(frozen=True)
class WifiNetwork:
    ssid: str
    signal: int
    security: str
    in_use: bool
    rate: str = ""
    channel: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "ssid": self.ssid,
            "signal": self.signal,
            "security": self.security or "open",
            "in_use": self.in_use,
            "rate": self.rate,
            "channel": self.channel,
        }


@dataclass(frozen=True)
class NetworkState:
    available: bool
    wifi_enabled: bool | None
    connected: bool
    kind: str = ""
    interface: str = ""
    connection: str = ""
    devices: tuple[NetworkDevice, ...] = ()
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "wifi_enabled": self.wifi_enabled,
            "connected": self.connected,
            "kind": self.kind,
            "interface": self.interface,
            "connection": self.connection,
            "devices": [device.as_dict() for device in self.devices],
            "detail": self.detail,
        }


def _valid_interface(name: str | None) -> str | None:
    if not name:
        return None
    value = name.strip()
    if not _IFACE_RE.match(value):
        raise CopperError(f"invalid network interface name {name!r}", code="invalid-interface")
    return value


def _radio_enabled() -> bool | None:
    if not have("nmcli"):
        return None
    result = run(["nmcli", "radio", "wifi"], timeout=2.0)
    if not result.ok:
        return None
    value = result.stdout.strip().lower()
    if value in ("enabled", "yes", "on"):
        return True
    if value in ("disabled", "no", "off"):
        return False
    return None


def _interface_backing(name: str) -> str:
    """Classify an interface as physical, virtual, or unknown (no sysfs entry).

    Simulated WLANs must not be selected over real hardware.  mac80211_hwsim
    exposes a virtual device path and driver; virt_wifi can inherit the lower
    physical device link and driver, so stacked netdev adjacency (`lower_*`)
    and the virtual driver name are checked separately.  A missing sysfs entry
    is kept as an unknown fallback for restricted mounts and test stubs.
    """

    if (
        not name
        or name in (".", "..")
        or name.startswith(".")
        or not _IFACE_RE.match(name)
    ):
        return "virtual"
    sysfs = _SYSFS_NET / name
    if not sysfs.exists() and not sysfs.is_symlink():
        return "unknown"
    device_link = sysfs / "device"
    if not device_link.exists():
        return "virtual"
    try:
        real = device_link.resolve(strict=True)
    except (OSError, RuntimeError):
        # A device can disappear during hotplug, and a malformed sysfs link
        # can form a loop. Neither should crash the desktop network panel.
        return "virtual"
    parts = real.parts
    for index in range(len(parts) - 1):
        if parts[index] == "devices" and parts[index + 1] == "virtual":
            return "virtual"
    try:
        if any(sysfs.glob("lower_*")):
            return "virtual"
    except OSError:
        return "virtual"
    driver_link = device_link / "driver"
    if driver_link.exists() or driver_link.is_symlink():
        try:
            driver_name = driver_link.resolve(strict=True).name
        except (OSError, RuntimeError):
            driver_name = ""
        if driver_name in _VIRTUAL_WIFI_DRIVERS:
            return "virtual"
    return "physical"


def _all_devices() -> list[NetworkDevice]:
    result = run(["nmcli", "-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device", "status"], timeout=3.0)
    if not result.ok:
        return []
    devices: list[NetworkDevice] = []
    for line in result.stdout.splitlines():
        fields = _split_terse(line)
        if len(fields) < 4:
            continue
        raw_device, kind, state, connection = (part.strip() for part in fields[:4])
        if (
            not raw_device
            or raw_device in (".", "..")
            or raw_device.startswith(".")
            or not _IFACE_RE.match(raw_device)
        ):
            continue
        devices.append(
            NetworkDevice(
                device=network_safe(raw_device),
                kind=network_safe(kind),
                state=network_safe(state),
                connection=sanitize_multiline(connection, limit=80),
            )
        )
    return devices


def _devices() -> list[NetworkDevice]:
    """Return NetworkManager devices without simulated Wi-Fi interfaces."""

    return [
        device
        for device in _all_devices()
        if not (device.kind == "wifi" and _interface_backing(device.device) == "virtual")
    ]


def _resolve_wifi_interface(interface: str | None) -> str | None:
    """Return the requested interface or the best physically backed Wi-Fi one."""

    iface = _valid_interface(interface)
    if iface is not None:
        if _interface_backing(iface) == "virtual":
            raise CopperError(
                f"network interface {iface!r} is virtual or simulated",
                code="virtual-interface",
            )
        return iface
    wifi = [device for device in _all_devices() if device.kind == "wifi"]
    fallback: str | None = None
    for device in wifi:
        backing = _interface_backing(device.device)
        if backing == "physical":
            return device.device
        if backing == "unknown" and fallback is None:
            fallback = device.device
    if fallback is not None:
        return fallback
    if wifi:
        raise CopperError(
            "no physically backed Wi-Fi adapter is available",
            code="no-wifi-adapter",
        )
    return None


def network_safe(value: str) -> str:
    return sanitize_multiline(value, limit=64)


def network_state(interface: str | None = None) -> NetworkState:
    """Read NetworkManager's view of connectivity and devices."""

    wanted = _valid_interface(interface)
    if not have("nmcli"):
        return NetworkState(False, None, False, detail="nmcli is not installed")
    wifi_enabled = _radio_enabled()
    devices = _devices()
    if wanted:
        devices = [device for device in devices if device.device == wanted]
    if not devices:
        # A missing device list can mean NetworkManager is not running.  Ask
        # `nmcli general status` for the reason before calling it disconnected.
        general = run(["nmcli", "general", "status"], timeout=2.0)
        if not general.ok:
            detail = general.first_line or "NetworkManager did not answer"
            return NetworkState(True, wifi_enabled, False, detail=detail)
    candidates = [device for device in devices if device.state.lower().startswith("connected")]
    candidates.sort(
        key=lambda device: (
            0 if device.kind in ("wifi", "ethernet") else 1,
            0 if device.connection and device.connection != "--" else 1,
            device.device,
        )
    )
    if not candidates:
        return NetworkState(True, wifi_enabled, False, devices=tuple(devices))
    active = candidates[0]
    return NetworkState(
        True,
        wifi_enabled,
        True,
        kind=active.kind,
        interface=active.device,
        connection=active.connection if active.connection and active.connection != "--" else "",
        devices=tuple(devices),
    )


def scan_wifi(*, rescan: bool = True, interface: str | None = None) -> list[WifiNetwork]:
    """Return visible Wi-Fi networks, strongest first, with in-use pinned."""

    if not have("nmcli"):
        raise CopperError("nmcli is not installed", code="missing-nmcli")
    if _radio_enabled() is False:
        raise CopperError("Wi-Fi radio is disabled", code="wifi-disabled")
    iface = _resolve_wifi_interface(interface)
    argv = [
        "nmcli",
        "-t",
        "-f",
        "IN-USE,SSID,SIGNAL,SECURITY,RATE,CHAN",
        "device",
        "wifi",
        "list",
        "--rescan",
        "yes" if rescan else "no",
    ]
    if iface:
        argv += ["ifname", iface]
    result = run(argv, timeout=20.0 if rescan else 8.0)
    if not result.ok:
        raise CopperError(f"Wi-Fi scan failed: {result.first_line}", code="wifi-scan-failed")
    by_ssid: dict[str, WifiNetwork] = {}
    for line in result.stdout.splitlines():
        fields = _split_terse(line)
        if len(fields) < 4:
            continue
        in_use_raw, ssid_raw, signal_raw, security_raw = fields[:4]
        rate = fields[4].strip() if len(fields) > 4 else ""
        channel = fields[5].strip() if len(fields) > 5 else ""
        ssid = sanitize_multiline(ssid_raw, limit=128)
        if not ssid or "\x00" in ssid_raw:
            continue
        try:
            signal = max(0, min(100, int(signal_raw.strip())))
        except ValueError:
            signal = 0
        security = sanitize_multiline(security_raw, limit=48) or "open"
        if security in ("--", ""):
            security = "open"
        item = WifiNetwork(
            ssid=ssid,
            signal=signal,
            security=security,
            in_use=in_use_raw.strip() == "*",
            rate=sanitize_multiline(rate, limit=24),
            channel=sanitize_multiline(channel, limit=12),
        )
        previous = by_ssid.get(ssid)
        if previous is None or (item.in_use, item.signal) > (previous.in_use, previous.signal):
            by_ssid[ssid] = item
    return sorted(by_ssid.values(), key=lambda item: (not item.in_use, -item.signal, item.ssid.lower()))


def _validate_ssid(ssid: str) -> str:
    if not isinstance(ssid, str):
        raise CopperError("SSID must be text", code="invalid-ssid")
    value = ssid.strip()
    if not value:
        raise CopperError("SSID is empty", code="invalid-ssid")
    if len(value.encode("utf-8", "replace")) > 32:
        raise CopperError("SSID is longer than 32 bytes", code="invalid-ssid")
    if _SSID_UNSAFE_RE.search(value):
        raise CopperError("SSID contains control characters", code="invalid-ssid")
    if value.startswith("-"):
        raise CopperError("SSID may not start with '-'", code="invalid-ssid")
    return value


def _validate_password(password: str | None) -> str | None:
    if password is None:
        return None
    if not isinstance(password, str):
        raise CopperError("password must be text", code="invalid-password")
    if not password:
        raise CopperError("password is empty", code="invalid-password")
    if len(password) > 128:
        raise CopperError("password is too long", code="invalid-password")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in password):
        raise CopperError("password contains control characters", code="invalid-password")
    return password


def connect_wifi(
    ssid: str,
    password: str | None = None,
    *,
    interface: str | None = None,
    hidden: bool = False,
) -> dict[str, Any]:
    """Connect to a Wi-Fi network without putting a password in argv."""

    if not have("nmcli"):
        raise CopperError("nmcli is not installed", code="missing-nmcli")
    clean_ssid = _validate_ssid(ssid)
    secret = _validate_password(password)
    iface = _resolve_wifi_interface(interface)
    argv = ["nmcli"]
    input_text: str | None = None
    if secret is not None:
        argv.append("--ask")
    argv += ["device", "wifi", "connect", clean_ssid]
    if iface:
        argv += ["ifname", iface]
    if hidden:
        argv += ["hidden", "yes"]
    if secret is not None:
        # `nmcli --ask` reads the Wi-Fi password from the controlling terminal
        # or stdin.  The secret stays out of the process table and logs.
        input_text = secret + "\n"
    result = run(argv, timeout=45.0, input_text=input_text)
    if not result.ok:
        detail = sanitize_multiline(result.first_line, limit=180)
        raise CopperError(f"could not connect to {clean_ssid!r}: {detail}", code="wifi-connect-failed")
    return {"connected": True, "ssid": clean_ssid, "interface": iface, "detail": sanitize_multiline(result.first_line, limit=160)}


def disconnect_wifi(interface: str | None = None) -> dict[str, Any]:
    if not have("nmcli"):
        raise CopperError("nmcli is not installed", code="missing-nmcli")
    iface = _valid_interface(interface)
    if not iface:
        state = network_state()
        if not state.connected or state.kind != "wifi" or not state.interface:
            raise CopperError("no active Wi-Fi connection to disconnect", code="not-connected")
        iface = state.interface
    result = run(["nmcli", "device", "disconnect", iface], timeout=10.0)
    if not result.ok:
        raise CopperError(f"could not disconnect {iface}: {result.first_line}", code="wifi-disconnect-failed")
    return {"connected": False, "interface": iface}


def set_wifi_enabled(enabled: bool) -> dict[str, Any]:
    if not have("nmcli"):
        raise CopperError("nmcli is not installed", code="missing-nmcli")
    result = run(["nmcli", "radio", "wifi", "on" if enabled else "off"], timeout=6.0)
    if not result.ok:
        raise CopperError(
            f"could not turn Wi-Fi {'on' if enabled else 'off'}: {result.first_line}",
            code="wifi-radio-failed",
        )
    return {"wifi_enabled": bool(enabled)}


def wifi_network_by_ssid(ssid: str) -> WifiNetwork | None:
    target = ssid.strip().casefold()
    try:
        networks = scan_wifi(rescan=False)
    except CopperError:
        return None
    for network in networks:
        if network.ssid.casefold() == target:
            return network
    return None


def format_network_state(state: NetworkState) -> str:
    if not state.available:
        return f"Network: unavailable ({state.detail or 'nmcli missing'})"
    if not state.connected:
        wifi = "" if state.wifi_enabled is None else f", Wi-Fi radio {'on' if state.wifi_enabled else 'off'}"
        return f"Network: disconnected{wifi}"
    label = state.connection or state.interface
    return f"Network: {state.kind or 'link'} {label} ({state.interface})"


def network_summary(interface: str | None = None) -> dict[str, Any]:
    state = network_state(interface)
    if not state.available:
        return {"text": "net off", "tooltip": state.detail or "NetworkManager unavailable", "class": "unavailable"}
    click_hint = "Click for quick settings · right-click toggles Wi-Fi"
    if not state.connected:
        if state.wifi_enabled is False:
            return {
                "text": "wifi off",
                "tooltip": f"{format_network_state(state)}\n{click_hint}",
                "class": "disabled",
            }
        wifi_present = any(device.kind == "wifi" for device in state.devices)
        return {
            "text": "wifi ›" if wifi_present else "offline",
            "tooltip": f"{format_network_state(state)}\n{click_hint}",
            "class": "disconnected",
        }
    tooltip = f"{format_network_state(state)}\n{click_hint}"
    if state.kind == "wifi":
        return {
            "text": f"wifi {network_safe(state.connection or 'wifi')[:24]} ›",
            "tooltip": tooltip,
            "class": "wifi",
        }
    if state.kind == "ethernet":
        return {
            "text": "eth ›",
            "tooltip": tooltip,
            "class": "ethernet",
        }
    return {
        "text": f"{network_safe(state.kind or 'wired')[:16]} ›",
        "tooltip": tooltip,
        "class": "ethernet",
    }


def format_wifi_list(networks: list[WifiNetwork]) -> str:
    if not networks:
        return "No Wi-Fi networks found."
    rows = ["   signal  security       ssid"]
    for network in networks:
        marker = "*" if network.in_use else " "
        rows.append(
            f" {marker} {network.signal:>3}%   {network.security[:14]:<14} {network.ssid}"
        )
    return "\n".join(rows)
