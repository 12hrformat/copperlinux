"""Command-line front end for Copper Desktop (``copper-hub``).

The CLI is a thin, lazy dispatcher over the suite's backend modules.  Only the
commands that need a GUI or curses import those modules, so ``--version``,
``doctor`` and the hotkey actions stay fast and work in a bare terminal.

Every subcommand accepts ``--json`` (before or after the command) for a
machine-readable document.  Human output is kept readable and never echoes
secrets: Wi-Fi passwords are read from stdin or ``getpass`` and passed to
``nmcli --ask`` on stdin, never placed in an argv list.

Exit status is 0 for success, 1 for an expected :class:`CopperError` (including
a failed action or failing doctor check), 2 for argparse usage errors and 130
for an interrupt.
"""

from __future__ import annotations

import argparse
import datetime as _datetime
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable, Sequence

from . import APP_NAME, VERSION, __version__
from .core import (
    CopperError,
    atomic_write_text,
    display_path,
    ensure_dir,
    expand_home,
    parse_bool,
    read_text_bounded,
    sanitize_multiline,
)
from .settings import FIELDS, Settings, coerce_for_cli, load_settings, settings_summary

Handler = Callable[[argparse.Namespace, Settings, bool, bool], int | None]


# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------


def _json_dump(payload: Any) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")


def _print_mapping(payload: dict[str, Any], *, indent: str = "") -> None:
    """Print a small result dictionary as aligned ``key: value`` rows."""

    width = max((len(str(key)) for key in payload), default=0)
    for key in payload:
        value = payload[key]
        if isinstance(value, (dict, list)):
            text = json.dumps(value, ensure_ascii=False)
        elif isinstance(value, bool):
            text = "yes" if value else "no"
        elif value is None:
            text = "(none)"
        else:
            text = str(value)
        sys.stdout.write(f"{indent}{str(key):<{width}}  {text}\n")


def _yes_no(value: Any) -> str:
    return "yes" if value else "no"


def _float_arg(value: str, *, what: str) -> float:
    try:
        return float(value)
    except (TypeError, ValueError) as exc:
        raise CopperError(f"{what} must be a number, got {value!r}", code="invalid-number") from exc


def _int_arg(value: Any, *, what: str, minimum: int | None = None, maximum: int | None = None) -> int:
    try:
        number = int(str(value).strip())
    except (TypeError, ValueError) as exc:
        raise CopperError(f"{what} must be an integer, got {value!r}", code="invalid-integer") from exc
    if minimum is not None and number < minimum:
        raise CopperError(f"{what} must be at least {minimum}", code="out-of-range")
    if maximum is not None and number > maximum:
        raise CopperError(f"{what} must be at most {maximum}", code="out-of-range")
    return number


def _require_yes(args: argparse.Namespace, what: str) -> None:
    if not getattr(args, "yes", False):
        raise CopperError(
            f"{what} is irreversible; re-run with --yes to confirm",
            code="confirmation-required",
        )


# ---------------------------------------------------------------------------
# doctor
# ---------------------------------------------------------------------------


def _cmd_doctor(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .doctor import collect_checks, format_report

    report = collect_checks(
        profile=args.profile,
        include_services=not args.no_services,
        settings=settings,
    )
    exit_code = 0 if (report.strict_ok if args.strict else report.ok) else 1
    if as_json:
        payload = report.as_dict()
        payload["strict"] = bool(args.strict)
        payload["exit_code"] = exit_code
        _json_dump(payload)
        return exit_code
    sys.stdout.write(
        format_report(report, color=color, show_skips=not args.no_skips) + "\n"
    )
    return exit_code


# ---------------------------------------------------------------------------
# theme
# ---------------------------------------------------------------------------


def _theme_apply_result(result: dict[str, Any], as_json: bool, *, verb: str = "Applied") -> int:
    if as_json:
        _json_dump(result)
        return 0
    theme = result.get("theme") if isinstance(result.get("theme"), dict) else {}
    name = theme.get("name") or theme.get("id") or "?"
    ident = theme.get("id") or "?"
    sys.stdout.write(f"{verb} theme: {name} ({ident})\n")
    if result.get("wired_now"):
        sys.stdout.write("Added the copper-theme.kdl include to the Niri config.\n")
    if not result.get("include_present", True):
        sys.stdout.write(
            "Note: the Niri config does not include copper-theme.kdl; "
            "run 'copper-hub theme wire'.\n"
        )
    for warning in result.get("warnings") or []:
        sys.stdout.write(f"warning: {warning}\n")
    return 0


def _cmd_theme_list(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .themes import current_theme_id, discover_themes, format_theme_list, sorted_themes

    themes, warnings = discover_themes()
    ordered = sorted_themes(themes)
    current = current_theme_id(settings)
    if as_json:
        _json_dump(
            {
                "current": current,
                "themes": [theme.as_dict() for theme in ordered],
                "warnings": warnings,
            }
        )
        return 0
    sys.stdout.write(format_theme_list(ordered, current) + "\n")
    for warning in warnings:
        sys.stdout.write(f"warning: {warning}\n")
    return 0


def _cmd_theme_apply(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .themes import apply_theme

    result = apply_theme(
        args.theme_id,
        settings=settings,
        wire=not args.no_wire,
        reload=not args.no_reload,
        notify_user=False if args.no_notify else None,
    )
    return _theme_apply_result(result, as_json)


def _cmd_theme_cycle(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .themes import cycle_theme

    step = 1 if args.theme_cmd in ("next", "forward") else -1
    result = cycle_theme(step, settings=settings, wire=not args.no_wire, notify_user=False)
    return _theme_apply_result(result, as_json)


def _cmd_theme_current(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .themes import current_theme_id, get_theme

    ident = current_theme_id(settings)
    if as_json:
        try:
            theme = get_theme(ident)
            payload = {"id": ident, "theme": theme.as_dict()}
        except CopperError:
            payload = {"id": ident, "theme": None}
        _json_dump(payload)
        return 0
    try:
        theme = get_theme(ident)
        sys.stdout.write(f"{theme.name} ({theme.id})\n")
    except CopperError:
        sys.stdout.write(f"{ident}\n")
    return 0


def _cmd_theme_verify(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .themes import verify_shipped_themes

    report = verify_shipped_themes()
    if as_json:
        _json_dump(report)
        return 0
    sys.stdout.write(
        f"{report['count']} shipped theme(s) valid: {', '.join(report['themes'])}\n"
    )
    return 0


def _cmd_theme_preview(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .themes import get_theme, theme_accessibility, theme_preview_lines

    theme = get_theme(args.theme_id)
    if as_json:
        _json_dump(
            {
                "theme": theme.as_dict(),
                "preview": theme_preview_lines(theme),
                "accessibility": theme_accessibility(theme),
            }
        )
        return 0
    sys.stdout.write("\n".join(theme_preview_lines(theme)) + "\n")
    return 0


def _cmd_theme_wire(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .themes import config_includes_theme, wire_theme_include

    wired_now = wire_theme_include()
    present = config_includes_theme()
    if as_json:
        _json_dump({"wired_now": wired_now, "include_present": present})
    elif wired_now:
        sys.stdout.write("Added the copper-theme.kdl include to the Niri config.\n")
    elif present:
        sys.stdout.write("The Niri config already includes copper-theme.kdl.\n")
    else:
        sys.stdout.write(
            "Could not add the include (the Niri config is missing or a symlink).\n"
        )
    return 0 if present else 1


def _cmd_theme_a11y(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .themes import get_theme, theme_accessibility

    theme = get_theme(args.theme_id)
    report = theme_accessibility(theme)
    if as_json:
        _json_dump(report)
        return 0
    sys.stdout.write(f"Theme {report['theme']} accessibility\n")
    sys.stdout.write(f"  foreground/background: {report['foreground_background']}:1\n")
    sys.stdout.write(f"  accent/background:     {report['accent_background']}:1\n")
    sys.stdout.write(f"  muted/surface:         {report['muted_surface']}:1\n")
    for problem in report["problems"]:
        sys.stdout.write(f"  problem: {problem}\n")
    if not report["problems"]:
        sys.stdout.write("  all contrast checks passed\n")
    return 0


# ---------------------------------------------------------------------------
# wallpaper
# ---------------------------------------------------------------------------


def _cmd_wallpaper_list(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .wallpaper import current_wallpaper, format_wallpaper_list, list_wallpapers

    current = current_wallpaper(settings)
    wallpapers = list_wallpapers()
    if as_json:
        _json_dump(
            {
                "current": current.as_dict() if current else None,
                "wallpapers": [item.as_dict() for item in wallpapers],
            }
        )
        return 0
    sys.stdout.write(format_wallpaper_list(wallpapers, current) + "\n")
    return 0


def _cmd_wallpaper_current(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .wallpaper import current_wallpaper

    current = current_wallpaper(settings)
    if as_json:
        _json_dump(
            {
                "current": current.as_dict() if current else None,
                "mode": settings.get("wallpaper.mode"),
            }
        )
        return 0
    if current is None:
        sys.stdout.write("No wallpaper is selected.\n")
    else:
        sys.stdout.write(
            f"{current.name} ({display_path(current.path)}) mode={settings.get('wallpaper.mode')}\n"
        )
    return 0


def _wallpaper_result(result: dict[str, Any], as_json: bool) -> int:
    if as_json:
        _json_dump(result)
        return 0
    wallpaper = result.get("wallpaper") if isinstance(result.get("wallpaper"), dict) else {}
    name = wallpaper.get("name") or wallpaper.get("path") or "?"
    sys.stdout.write(f"Wallpaper: {name} (mode {result.get('mode', '?')})\n")
    if result.get("count"):
        sys.stdout.write(f"  {result.get('index', '?')} of {result['count']}\n")
    for warning in result.get("warnings") or []:
        sys.stdout.write(f"warning: {warning}\n")
    return 0


def _cmd_wallpaper_apply(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .wallpaper import apply_wallpaper

    result = apply_wallpaper(
        args.spec,
        mode=args.mode,
        settings=settings,
        notify_user=bool(args.notify),
    )
    return _wallpaper_result(result, as_json)


def _cmd_wallpaper_cycle(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .wallpaper import cycle_wallpaper

    step = 1 if args.wallpaper_cmd in ("next", "forward") else -1
    result = cycle_wallpaper(step, settings=settings, notify_user=bool(args.notify))
    return _wallpaper_result(result, as_json)


def _cmd_wallpaper_mode(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .wallpaper import update_wallpaper_mode

    result = update_wallpaper_mode(args.mode, settings=settings)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(
            f"Wallpaper mode: {result['mode']} (applies on the next wallpaper change)\n"
        )
    return 0


# ---------------------------------------------------------------------------
# settings
# ---------------------------------------------------------------------------


def _printable_setting(key: str, value: Any) -> str:
    if isinstance(value, bool):
        return "yes" if value else "no"
    if value == "":
        return "(unset)"
    return str(value)


def _cmd_settings_list(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    prefix = (args.section or "").strip().strip(".")
    rows = settings_summary(settings)
    if prefix:
        rows = [row for row in rows if row[0].startswith(prefix + ".")]
    if as_json:
        _json_dump(
            {
                "path": str(settings.path),
                "section": prefix or None,
                "values": settings.flat(),
                "overrides": settings.overrides(),
                "load_error": settings.load_error,
                "fields": settings.describe(prefix + "." if prefix else ""),
            }
        )
        return 0
    if not rows:
        sys.stdout.write(f"No settings in section {prefix!r}.\n")
        return 0
    width = max(len(key) for key, _, _ in rows)
    for key, shown, overridden in rows:
        marker = " *" if overridden else ""
        sys.stdout.write(f"{key:<{width}}  {shown}{marker}\n")
    sys.stdout.write("(* marks a value overridden from its default)\n")
    if settings.load_error:
        sys.stdout.write(f"warning: {settings.load_error}\n")
    return 0


def _cmd_settings_get(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    key = args.key.strip()
    field = FIELDS.get(key)
    if field is None:
        raise CopperError(f"unknown setting {key!r}; try 'copper-hub settings list'", code="unknown-setting")
    value = settings.get(key)
    if as_json:
        _json_dump(
            {
                "key": key,
                "value": value,
                "default": field.default,
                "overridden": value != field.default,
            }
        )
    else:
        sys.stdout.write(_printable_setting(key, value) + "\n")
    return 0


def _cmd_settings_set(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    key = args.key.strip()
    field = FIELDS.get(key)
    if field is None:
        raise CopperError(f"unknown setting {key!r}; try 'copper-hub settings list'", code="unknown-setting")
    coerced = coerce_for_cli(args.value, field)
    old, new = settings.set(key, coerced)
    path = settings.save()
    if as_json:
        _json_dump({"key": key, "old": old, "new": new, "path": str(path)})
    else:
        sys.stdout.write(
            f"{key}: {_printable_setting(key, old)} -> {_printable_setting(key, new)}\n"
        )
    return 0


def _cmd_settings_reset(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    key = args.key.strip() if args.key else None
    if key is not None and key not in FIELDS:
        raise CopperError(f"unknown setting {key!r}; try 'copper-hub settings list'", code="unknown-setting")
    settings.reset(key)
    path = settings.save()
    if as_json:
        _json_dump({"reset": key or "all", "path": str(path), "values": settings.flat()})
    elif key is None:
        sys.stdout.write("All settings reset to defaults.\n")
    else:
        sys.stdout.write(f"Reset {key} to {_printable_setting(key, settings.get(key))}.\n")
    return 0


def _cmd_settings_path(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    if as_json:
        _json_dump({"path": str(settings.path)})
    else:
        sys.stdout.write(str(settings.path) + "\n")
    return 0


# ---------------------------------------------------------------------------
# audio
# ---------------------------------------------------------------------------


def _audio_state_line(state: dict[str, Any]) -> str:
    if not state.get("available"):
        return f"Audio: unavailable ({state.get('detail') or 'no backend'})"
    muted = " muted" if state.get("muted") else ""
    return f"Audio: {state.get('volume_percent', 0)}%{muted} via {state.get('backend', '?')}"


def _audio_payload(result: dict[str, Any], as_json: bool) -> int:
    if as_json:
        _json_dump(result)
        return 0
    state = result.get("state") if isinstance(result.get("state"), dict) else {}
    if state:
        sys.stdout.write(_audio_state_line(state) + "\n")
    else:
        _print_mapping(result)
    return 0


def _cmd_audio_status(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .audio import audio_state, format_audio_state

    state = audio_state()
    if as_json:
        _json_dump(state.as_dict())
    else:
        sys.stdout.write(format_audio_state(state) + "\n")
    return 0


def _cmd_audio_set(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .audio import set_volume

    return _audio_payload(set_volume(args.percent, notify=bool(args.notify)), as_json)


def _audio_step(args: argparse.Namespace, settings: Settings) -> float:
    if args.step is not None:
        return _float_arg(str(args.step), what="step")
    return float(settings.get("waybar.audio_step") or 5)


def _cmd_audio_up(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .audio import volume_up

    return _audio_payload(
        volume_up(_audio_step(args, settings), notify=bool(args.notify)), as_json
    )


def _cmd_audio_down(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .audio import volume_down

    return _audio_payload(
        volume_down(_audio_step(args, settings), notify=bool(args.notify)), as_json
    )


def _cmd_audio_mute(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .audio import toggle_mute

    return _audio_payload(toggle_mute(notify=bool(args.notify)), as_json)


def _cmd_audio_set_mute(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .audio import set_mute

    wanted = parse_bool(args.muted)
    return _audio_payload(set_mute(wanted, notify=bool(args.notify)), as_json)


def _cmd_audio_mic(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .audio import toggle_mic_mute

    return _audio_payload(toggle_mic_mute(notify=bool(args.notify)), as_json)


def _cmd_audio_summary(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .audio import audio_summary

    payload = audio_summary(show_percent=bool(settings.get("waybar.show_percent")))
    if as_json:
        _json_dump(payload)
    else:
        sys.stdout.write(f"{payload.get('text', '')}  [{payload.get('class', '')}]\n")
        if payload.get("tooltip"):
            sys.stdout.write(str(payload["tooltip"]) + "\n")
    return 0


# ---------------------------------------------------------------------------
# network
# ---------------------------------------------------------------------------


def _cmd_network_status(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .network import format_network_state, network_state

    state = network_state(args.interface)
    if as_json:
        _json_dump(state.as_dict())
    else:
        sys.stdout.write(format_network_state(state) + "\n")
        for device in state.devices:
            marker = "*" if device.connected else " "
            sys.stdout.write(
                f" {marker} {device.device:<12} {device.kind:<8} {device.state:<14} "
                f"{device.connection or '-'}\n"
            )
    return 0


def _cmd_network_scan(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .network import format_wifi_list, scan_wifi

    networks = scan_wifi(rescan=not args.no_rescan, interface=args.interface)
    if as_json:
        _json_dump({"networks": [item.as_dict() for item in networks]})
    else:
        sys.stdout.write(format_wifi_list(networks) + "\n")
    return 0


def _cmd_network_connect(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .network import connect_wifi

    if args.ask and args.password_stdin:
        raise CopperError("use either --ask or --password-stdin, not both", code="invalid-usage")
    password: str | None = None
    if args.ask:
        import getpass

        typed = getpass.getpass("Wi-Fi password (blank for an open network): ")
        password = typed if typed != "" else None
    elif args.password_stdin:
        line = sys.stdin.readline()
        if line == "":
            raise CopperError("no password arrived on stdin", code="missing-password")
        secret = line.rstrip("\r\n")
        password = secret if secret != "" else None
    result = connect_wifi(
        args.ssid,
        password,
        interface=args.interface,
        hidden=bool(args.hidden),
    )
    if as_json:
        _json_dump(result)
    else:
        via = f" on {result['interface']}" if result.get("interface") else ""
        sys.stdout.write(f"Connected to {result['ssid']}{via}.\n")
    return 0


def _cmd_network_disconnect(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .network import disconnect_wifi

    result = disconnect_wifi(args.interface)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"Disconnected {result.get('interface', 'Wi-Fi')}.\n")
    return 0


def _cmd_network_toggle(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .network import network_state, set_wifi_enabled

    if args.network_cmd == "on":
        result = set_wifi_enabled(True)
    elif args.network_cmd == "off":
        result = set_wifi_enabled(False)
    else:
        state = network_state()
        if state.wifi_enabled is None:
            raise CopperError(
                state.detail or "Wi-Fi radio state is unknown", code="wifi-state-unavailable"
            )
        result = set_wifi_enabled(not state.wifi_enabled)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"Wi-Fi radio turned {'on' if result['wifi_enabled'] else 'off'}.\n")
    return 0


def _cmd_network_summary(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .network import network_summary

    payload = network_summary(args.interface)
    if as_json:
        _json_dump(payload)
    else:
        sys.stdout.write(f"{payload.get('text', '')}  [{payload.get('class', '')}]\n")
        if payload.get("tooltip"):
            sys.stdout.write(str(payload["tooltip"]) + "\n")
    return 0


# ---------------------------------------------------------------------------
# bluetooth
# ---------------------------------------------------------------------------


def _cmd_bluetooth_status(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .bluetooth import bluetooth_state, format_bluetooth_state

    state = bluetooth_state()
    if as_json:
        _json_dump(state.as_dict())
    else:
        sys.stdout.write(format_bluetooth_state(state) + "\n")
    return 0


def _cmd_bluetooth_power(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .bluetooth import bluetooth_state, set_bluetooth_power

    if args.bluetooth_cmd == "on":
        wanted = True
    elif args.bluetooth_cmd == "off":
        wanted = False
    else:
        state = bluetooth_state()
        if not state.available:
            raise CopperError(
                state.detail or "Bluetooth is unavailable", code="bluetooth-unavailable"
            )
        wanted = not state.powered
    result = set_bluetooth_power(wanted)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"Bluetooth turned {'on' if result.get('powered') else 'off'}.\n")
    return 0


def _cmd_bluetooth_scan(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .bluetooth import scan_bluetooth

    devices = scan_bluetooth(args.seconds)
    if as_json:
        _json_dump({"devices": [device.as_dict() for device in devices]})
    else:
        if not devices:
            sys.stdout.write("No Bluetooth devices found.\n")
        for device in devices:
            flags = []
            if device.paired:
                flags.append("paired")
            if device.connected:
                flags.append("connected")
            if device.battery is not None:
                flags.append(f"battery {device.battery}%")
            suffix = f"  [{', '.join(flags)}]" if flags else ""
            sys.stdout.write(f"{device.address}  {device.name}{suffix}\n")
    return 0


def _cmd_bluetooth_connect(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .bluetooth import connect_bluetooth

    result = connect_bluetooth(args.address)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"Connected Bluetooth device {result['address']}.\n")
    return 0


def _cmd_bluetooth_disconnect(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .bluetooth import disconnect_bluetooth

    result = disconnect_bluetooth(args.address)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"Disconnected Bluetooth device {result['address']}.\n")
    return 0


def _cmd_bluetooth_summary(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .bluetooth import bluetooth_summary

    payload = bluetooth_summary()
    if as_json:
        _json_dump(payload)
    else:
        sys.stdout.write(f"{payload.get('text', '')}  [{payload.get('class', '')}]\n")
        if payload.get("tooltip"):
            sys.stdout.write(str(payload["tooltip"]) + "\n")
    return 0


# ---------------------------------------------------------------------------
# brightness
# ---------------------------------------------------------------------------


def _cmd_brightness_status(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .hardware import brightness_state

    state = brightness_state()
    if as_json:
        _json_dump(state.as_dict())
    elif state.available:
        sys.stdout.write(f"Brightness: {state.percent}% ({state.device})\n")
    else:
        sys.stdout.write(f"Brightness: unavailable ({state.detail or 'no backlight'})\n")
    return 0


def _brightness_result(result: dict[str, Any], as_json: bool) -> int:
    if as_json:
        _json_dump(result)
        return 0
    state = result.get("state") if isinstance(result.get("state"), dict) else {}
    if state.get("available"):
        sys.stdout.write(f"Brightness: {state.get('percent', result.get('target', '?'))}%\n")
    else:
        sys.stdout.write(f"Brightness target: {result.get('target', '?')}%\n")
    return 0


def _brightness_step(args: argparse.Namespace, settings: Settings) -> float:
    if args.step is not None:
        return _float_arg(str(args.step), what="step")
    return float(settings.get("waybar.brightness_step") or 5)


def _cmd_brightness_set(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .hardware import set_brightness

    return _brightness_result(set_brightness(args.percent, notify=bool(args.notify)), as_json)


def _cmd_brightness_up(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .hardware import brightness_up

    return _brightness_result(
        brightness_up(_brightness_step(args, settings), notify=bool(args.notify)), as_json
    )


def _cmd_brightness_down(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .hardware import brightness_down

    return _brightness_result(
        brightness_down(_brightness_step(args, settings), notify=bool(args.notify)), as_json
    )


# ---------------------------------------------------------------------------
# power
# ---------------------------------------------------------------------------


def _idle_minutes(args: argparse.Namespace, settings: Settings) -> int:
    if getattr(args, "minutes", None) is not None:
        return _int_arg(args.minutes, what="minutes", minimum=0, maximum=1440)
    if getattr(args, "timed", False):
        return int(settings.get("idle.default_minutes") or 30)
    return 0


def _cmd_power_idle(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import (
        idle_status,
        start_idle_inhibitor,
        stop_idle_inhibitor,
        toggle_idle_inhibitor,
    )

    minutes = _idle_minutes(args, settings)
    if args.idle_action == "on":
        result: Any = start_idle_inhibitor(minutes)
    elif args.idle_action == "off":
        result = stop_idle_inhibitor()
    elif args.idle_action == "toggle":
        result = toggle_idle_inhibitor(minutes, notify=bool(args.notify))
    else:
        result = idle_status().as_dict()
    if as_json:
        _json_dump(result)
        return 0
    state = result.get("state") if isinstance(result, dict) and isinstance(result.get("state"), dict) else result
    if not state.get("available"):
        sys.stdout.write(f"Idle inhibitor: unavailable ({state.get('detail') or 'not installed'})\n")
    elif state.get("active"):
        extra = ""
        if state.get("minutes_remaining") is not None:
            extra = f", about {state['minutes_remaining']} min left"
        sys.stdout.write(f"Idle inhibitor: active (pid {state.get('pid')}{extra})\n")
    else:
        sys.stdout.write("Idle inhibitor: inactive\n")
    if isinstance(result, dict) and result.get("message"):
        sys.stdout.write(f"{result['message']}\n")
    return 0


def _cmd_power_vitals(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .hardware import format_vitals, system_vitals

    info = system_vitals()
    if as_json:
        _json_dump(info)
    else:
        sys.stdout.write(format_vitals(info) + "\n")
    return 0


def _cmd_power_battery(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .hardware import battery_state, battery_summary

    state = battery_state()
    if as_json:
        _json_dump(state.as_dict())
        return 0
    if not state.available:
        sys.stdout.write(f"Battery: unavailable ({state.detail or 'not present'})\n")
        return 0
    summary = battery_summary()
    sys.stdout.write(f"{summary.get('text', '')}  [{summary.get('class', '')}]\n")
    if summary.get("tooltip"):
        sys.stdout.write(str(summary["tooltip"]) + "\n")
    return 0


def _cmd_power_profile(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .hardware import (
        cycle_power_profile,
        power_profile_state,
        set_power_profile,
    )

    if args.cycle:
        result: Any = cycle_power_profile()
    elif args.name:
        result = set_power_profile(args.name)
    else:
        result = power_profile_state().as_dict()
    if as_json:
        _json_dump(result)
        return 0
    if "current" in result:
        sys.stdout.write(f"Power profile: {result['current']}\n")
        profiles = result.get("profiles") or (result.get("state") or {}).get("profiles") or []
        if profiles:
            sys.stdout.write(f"Available: {', '.join(str(item) for item in profiles)}\n")
    else:
        sys.stdout.write(f"Power profile: unavailable ({result.get('detail') or 'not installed'})\n")
    return 0


def _power_done(result: dict[str, Any], as_json: bool, label: str) -> int:
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"{label}: {result.get('detail') or result.get('via') or 'ok'}\n")
    return 0


def _cmd_power_off(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import power_off

    _require_yes(args, "power off")
    return _power_done(power_off(), as_json, "Power off")


def _cmd_power_reboot(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import reboot

    _require_yes(args, "reboot")
    return _power_done(reboot(), as_json, "Reboot")


def _cmd_power_suspend(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import suspend

    _require_yes(args, "suspend")
    return _power_done(suspend(), as_json, "Suspend")


def _cmd_power_logout(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import logout

    _require_yes(args, "log out of the session")
    return _power_done(logout(), as_json, "Logout")


def _cmd_power_lock(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import lock_screen

    return _power_done(lock_screen(), as_json, "Lock")


def _cmd_power_menu(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import power_menu_entries

    entries = power_menu_entries()
    if as_json:
        _json_dump({"entries": entries})
        return 0
    width = max(len(str(entry["label"])) for entry in entries)
    for entry in entries:
        flag = "confirm" if entry.get("confirm") else "safe"
        sys.stdout.write(
            f"{entry['id']:<10} {str(entry['label']):<{width}}  [{flag}]  {entry['description']}\n"
        )
    return 0


_POWER_CONFIRM_ENTRIES = {"suspend", "logout", "quit", "reboot", "poweroff", "power-off", "shutdown"}


def _cmd_power_entry(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import run_power_entry

    entry_id = args.id.strip().lower()
    if entry_id in _POWER_CONFIRM_ENTRIES:
        _require_yes(args, f"power entry {entry_id!r}")
    return _power_done(run_power_entry(entry_id), as_json, f"Power {entry_id}")


# ---------------------------------------------------------------------------
# media
# ---------------------------------------------------------------------------


def _cmd_media_status(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import format_media_state, media_state

    state = media_state()
    if as_json:
        _json_dump(state.as_dict())
    else:
        sys.stdout.write(format_media_state(state) + "\n")
    return 0


def _cmd_media_action(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import media_action

    result = media_action(args.media_action, notify=bool(args.notify))
    if as_json:
        _json_dump(result)
        return 0
    state = result.get("state") if isinstance(result.get("state"), dict) else {}
    if state.get("title"):
        label = f"{state.get('artist')} - {state['title']}" if state.get("artist") else state["title"]
        sys.stdout.write(f"Media {result['action']}: {label} [{state.get('status', '')}]\n")
    else:
        sys.stdout.write(f"Media action: {result['action']}\n")
    return 0


# ---------------------------------------------------------------------------
# notifications
# ---------------------------------------------------------------------------


def _cmd_notifications_status(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import notification_state

    state = notification_state()
    if as_json:
        _json_dump(state.as_dict())
        return 0
    if not state.available:
        sys.stdout.write(f"Notifications: unavailable ({state.detail or 'swaync-client missing'})\n")
        return 0
    sys.stdout.write(
        f"Notifications: {state.count} waiting; Do Not Disturb {_yes_no(state.dnd)}; "
        f"inhibited {_yes_no(state.inhibited)}\n"
    )
    return 0


def _cmd_notifications_dnd(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import set_dnd, toggle_dnd

    mode = (args.mode or "toggle").strip().lower()
    if mode == "toggle":
        result = toggle_dnd(notify=bool(args.notify))
    elif mode in ("on", "true", "1", "yes"):
        result = set_dnd(True, notify=bool(args.notify))
    elif mode in ("off", "false", "0", "no"):
        result = set_dnd(False, notify=bool(args.notify))
    else:
        raise CopperError(f"expected on, off or toggle; got {args.mode!r}", code="invalid-usage")
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"Do Not Disturb: {'on' if result.get('dnd') else 'off'}\n")
    return 0


def _cmd_notifications_toggle(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import toggle_notification_center

    result = toggle_notification_center()
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write("Toggled the notification centre.\n")
    return 0


def _cmd_notifications_close(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import close_all_notifications

    result = close_all_notifications()
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write("Closed all notifications.\n")
    return 0


def _cmd_notifications_reload(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import reload_notifications

    result = reload_notifications(css=not args.config, notify=bool(args.notify))
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(
            f"Reloaded SwayNC {'CSS' if result.get('reloaded') == 'css' else 'configuration'}.\n"
        )
    return 0


def _cmd_notifications_summary(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import notification_summary

    payload = notification_summary()
    if as_json:
        _json_dump(payload)
    else:
        sys.stdout.write(f"{payload.get('text', '')}  [{payload.get('class', '')}]\n")
        if payload.get("tooltip"):
            sys.stdout.write(str(payload["tooltip"]) + "\n")
    return 0


# ---------------------------------------------------------------------------
# clipboard
# ---------------------------------------------------------------------------


def _cmd_clipboard_summary(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import clipboard_summary

    payload = clipboard_summary()
    if as_json:
        _json_dump(payload)
    else:
        sys.stdout.write(f"{payload.get('text', '')}  [{payload.get('class', '')}]\n")
        if payload.get("tooltip"):
            sys.stdout.write(str(payload["tooltip"]) + "\n")
    return 0


def _cmd_clipboard_list(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import clipboard_history, format_clipboard_history

    limit = args.limit
    if limit is None:
        limit = int(settings.get("clipboard.history_limit") or 100)
    entries = clipboard_history(limit)
    if as_json:
        _json_dump({"entries": [entry.as_dict() for entry in entries]})
    else:
        sys.stdout.write(format_clipboard_history(entries) + "\n")
    return 0


def _cmd_clipboard_copy(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import clipboard_copy

    if args.text is not None:
        text = args.text
    else:
        if sys.stdin.isatty():
            raise CopperError("provide text as an argument or pipe it on stdin", code="missing-text")
        text = sys.stdin.read(256 * 1024 + 1)
    result = clipboard_copy(text)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"Copied {result.get('bytes', len(text.encode('utf-8')))} byte(s).\n")
    return 0


def _cmd_clipboard_read(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import clipboard_read

    result = clipboard_read()
    if as_json:
        _json_dump(result)
    else:
        text = str(result.get("text") or "")
        sys.stdout.write(text)
        if not text.endswith("\n"):
            sys.stdout.write("\n")
    return 0


def _cmd_clipboard_restore(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import clipboard_restore

    result = clipboard_restore(args.entry_id)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"Restored clipboard entry {args.entry_id}.\n")
    return 0


def _cmd_clipboard_wipe(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .desktop_services import clipboard_wipe

    result = clipboard_wipe()
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write("Clipboard history cleared.\n")
    return 0


# ---------------------------------------------------------------------------
# session
# ---------------------------------------------------------------------------


def _cmd_session_status(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import format_session_status, session_status

    state = session_status(include_windows=not args.no_windows)
    if as_json:
        _json_dump(state.as_dict())
    else:
        sys.stdout.write(format_session_status(state) + "\n")
    return 0


def _cmd_session_actions(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import action_catalog, format_action_list

    if as_json:
        _json_dump({"actions": action_catalog()})
    else:
        sys.stdout.write(format_action_list() + "\n")
    return 0


def _cmd_session_action(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import niri_action

    result = niri_action(args.name, args.arguments)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(f"niri action {result['action']}: {result.get('description', '')}\n")
    return 0


def _cmd_session_display(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import display_info

    info = display_info()
    if as_json:
        _json_dump(info)
        return 0
    if not info.get("available"):
        sys.stdout.write("Display information is unavailable (Niri IPC did not answer).\n")
    else:
        sys.stdout.write(f"Outputs: {', '.join(info.get('names') or []) or '(none)'}\n")
        for output in info.get("outputs") or []:
            model = " ".join(part for part in (output.get("make"), output.get("model")) if part)
            mode = output.get("preferred_mode") or {}
            mode_text = f" {mode.get('width')}x{mode.get('height')}" if mode else ""
            sys.stdout.write(f"  {output.get('name')}: {model or 'unknown'}{mode_text}\n")
    env = info.get("environment") or {}
    for key in ("WAYLAND_DISPLAY", "NIRI_SOCKET", "XDG_SESSION_TYPE"):
        sys.stdout.write(f"  {key}={env.get(key) or ''}\n")
    return 0


def _launch_result(result: dict[str, Any], as_json: bool, label: str) -> int:
    if as_json:
        _json_dump(result)
    else:
        program = result.get("program") or result.get("terminal") or label
        sys.stdout.write(f"Opened {program} (pid {result.get('pid', '?')}).\n")
    return 0


def _cmd_session_terminal(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import open_terminal

    extra = list(args.rest or [])
    if extra and extra[0] == "--":
        extra = extra[1:]
    return _launch_result(open_terminal(extra), as_json, "terminal")


def _cmd_session_launcher(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .session import open_launcher

    return _launch_result(open_launcher(), as_json, "launcher")


def _cmd_session_open(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from . import session as session_module

    functions: dict[str, Callable[[], dict[str, Any]]] = {
        "panel": session_module.open_panel,
        "settings": session_module.open_desktop_settings,
        "calculator": session_module.open_calculator,
        "calendar": session_module.open_calendar,
        "hotkeys": session_module.open_hotkeys,
        "doctor": session_module.open_doctor,
    }
    function = functions.get(args.target)
    if function is None:
        raise CopperError(
            f"unknown target {args.target!r}; choose from: {', '.join(sorted(functions))}",
            code="unknown-target",
        )
    return _launch_result(function(), as_json, args.target)


# ---------------------------------------------------------------------------
# calculator and conversions
# ---------------------------------------------------------------------------


def _cmd_calc(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calc import (
        clear_history,
        evaluate,
        format_history,
        load_history,
        record_history,
        repl,
    )

    if args.clear_history:
        document = clear_history()
        if as_json:
            _json_dump(document)
        else:
            sys.stdout.write("Calculator history cleared.\n")
        if not args.expression:
            return 0
    if args.history:
        document = load_history()
        if as_json:
            _json_dump(document)
        else:
            sys.stdout.write(format_history(document, limit=100) + "\n")
        return 0
    expression = " ".join(args.expression).strip()
    if not expression:
        if as_json:
            raise CopperError("an expression is required with --json", code="missing-expression")
        return int(repl())
    document = load_history()
    angle_mode = "deg" if args.deg else ("rad" if args.rad else str(document.get("angle_mode", "rad")))
    evaluation = evaluate(
        expression,
        ans=float(document.get("ans", 0.0)),
        angle_mode=angle_mode,
    )
    if not args.no_save:
        record_history(evaluation, document=document)
    if as_json:
        payload = evaluation.as_dict()
        payload["ans"] = evaluation.value
        _json_dump(payload)
    else:
        sys.stdout.write(evaluation.formatted + "\n")
    return 0


def _unit_dict(unit: Any) -> dict[str, str]:
    return {"symbol": unit.symbol, "name": unit.name, "dimension": unit.dimension}


def _cmd_convert(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calc import (
        dimensions,
        format_conversion,
        format_unit_table,
        list_units,
        parse_conversion,
    )

    if args.list:
        units = list_units(args.dimension)
        if as_json:
            _json_dump(
                {
                    "dimensions": dimensions(),
                    "dimension": args.dimension,
                    "units": [_unit_dict(unit) for unit in units],
                }
            )
        else:
            sys.stdout.write(format_unit_table(args.dimension) + "\n")
        return 0
    expression = " ".join(args.expression).strip()
    if not expression:
        raise CopperError(
            "expected a conversion like '10 km to mi' (or use --list)",
            code="missing-expression",
        )
    result = parse_conversion(expression)
    if as_json:
        _json_dump(result)
    else:
        sys.stdout.write(format_conversion(result) + "\n")
    return 0


def _cmd_units(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calc import dimensions, format_unit_table, list_units

    dimension = args.dimension.strip().lower() if args.dimension else None
    units = list_units(dimension)
    if as_json:
        _json_dump(
            {
                "dimensions": dimensions(),
                "dimension": dimension,
                "units": [_unit_dict(unit) for unit in units],
            }
        )
    else:
        sys.stdout.write(format_unit_table(dimension) + "\n")
    return 0


# ---------------------------------------------------------------------------
# calendar
# ---------------------------------------------------------------------------


def _calendar_document_or_load() -> Any:
    from .calendar import load_calendar

    return load_calendar()


def _week_start_value(value: str) -> int:
    text = str(value or "monday").strip().lower()
    if text in ("0", "monday", "mon", "iso"):
        return 0
    if text in ("6", "sunday", "sun"):
        return 6
    raise CopperError("week start must be monday (0) or sunday (6)", code="invalid-week-start")


def _cmd_calendar_month(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calendar import format_month_summary, parse_month, render_month

    year, month = parse_month(args.month)
    week_start = _week_start_value(args.week_start)
    document = _calendar_document_or_load()
    text = render_month(
        year,
        month,
        document=document,
        week_start=week_start,
        cell_width=args.cell_width,
        show_week_numbers=not args.no_week_numbers,
    )
    if args.summary:
        text += "\n\n" + format_month_summary(year, month, document)
    if as_json:
        _json_dump(
            {
                "year": year,
                "month": month,
                "week_start": week_start,
                "text": text,
            }
        )
    else:
        sys.stdout.write(text + "\n")
    return 0


def _cmd_calendar_entry(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    if args.interactive:
        return _calendar_interactive(settings)
    return _cmd_calendar_month(args, settings, color, as_json)


def _cmd_calendar_agenda(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calendar import events_on, format_agenda, parse_date

    day_text = args.date or _datetime.date.today().isoformat()
    day = parse_date(day_text)
    document = _calendar_document_or_load()
    events = events_on(day, document)
    if as_json:
        _json_dump({"date": day.isoformat(), "events": [event.as_dict() for event in events]})
    else:
        sys.stdout.write(format_agenda(day, document) + "\n")
    return 0


def _cmd_calendar_upcoming(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calendar import format_upcoming, upcoming_events

    days = _int_arg(args.days, what="days", minimum=1, maximum=3660)
    document = _calendar_document_or_load()
    occurrences = upcoming_events(days, document=document)
    if as_json:
        _json_dump(
            {
                "days": days,
                "occurrences": [
                    {"date": day.isoformat(), "event": event.as_dict()}
                    for day, event in occurrences
                ],
            }
        )
    else:
        sys.stdout.write(format_upcoming(days, document=document) + "\n")
    return 0


def _cmd_calendar_add(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calendar import add_event

    title = (args.title_option or args.title_positional or "").strip()
    date_value = (args.date_option or args.date_positional or "").strip()
    if not title:
        raise CopperError("an event title is required (--title or first positional)", code="missing-title")
    if not date_value:
        raise CopperError("an event date is required (--date or second positional)", code="missing-date")
    event, updated = add_event(
        title=title,
        date=date_value,
        time=args.time or "",
        notes=args.notes or "",
        repeat=args.repeat,
        until=args.until,
    )
    if as_json:
        _json_dump({"event": event.as_dict(), "total": len(updated.events)})
    else:
        when = event.date.isoformat() + (f" {event.time}" if event.time else "")
        sys.stdout.write(f"Added event #{event.id}: {event.title} on {when}\n")
    return 0


def _cmd_calendar_remove(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calendar import remove_event

    event, updated = remove_event(args.id)
    if as_json:
        _json_dump({"event": event.as_dict(), "total": len(updated.events)})
    else:
        sys.stdout.write(f"Removed event #{event.id}: {event.title}\n")
    return 0


def _cmd_calendar_search(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calendar import format_event_line, search_events

    query = " ".join(args.query).strip()
    document = _calendar_document_or_load()
    matches = search_events(query, document=document)
    if as_json:
        _json_dump({"query": query, "events": [event.as_dict() for event in matches]})
    else:
        if not matches:
            sys.stdout.write(f"No events match {query!r}.\n")
        else:
            for event in matches:
                sys.stdout.write(format_event_line(event) + "\n")
    return 0


def _cmd_calendar_export(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calendar import export_ics

    document = _calendar_document_or_load()
    text = export_ics(document, calendar_name=args.name)
    output_path: Path | None = None
    if args.output:
        output_path = expand_home(args.output)
        ensure_dir(output_path.parent, 0o755)
        atomic_write_text(output_path, text, mode=0o644)
    if as_json:
        payload: dict[str, Any] = {
            "events": len(document.events),
            "output": str(output_path) if output_path else None,
            "ics": text,
        }
        _json_dump(payload)
    elif output_path is not None:
        sys.stdout.write(
            f"Exported {len(document.events)} event(s) to {display_path(output_path)}.\n"
        )
    else:
        sys.stdout.write(text)
    return 0


def _cmd_calendar_import(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .calendar import import_ics

    if args.file in (None, "-"):
        text = sys.stdin.read(1024 * 1024 + 1)
    else:
        path = expand_home(args.file)
        text = read_text_bounded(path, max_bytes=1024 * 1024)
    result = import_ics(text)
    document = result["document"]
    if as_json:
        _json_dump(
            {
                "added": result["added"],
                "skipped": result["skipped"],
                "total": result["total"],
                "events": [event.as_dict() for event in document.events],
            }
        )
    else:
        sys.stdout.write(
            f"Imported {result['added']} event(s), skipped {result['skipped']}; "
            f"{result['total']} total.\n"
        )
    return 0


def _calendar_interactive(settings: Settings) -> int:
    """Small keyboard loop over month view, agenda and event editing."""

    from .calendar import (
        add_event,
        format_agenda,
        format_event_line,
        format_upcoming,
        parse_date,
        parse_month,
        remove_event,
        render_month,
        search_events,
        shift_month,
    )

    today = _datetime.date.today()
    year, month = today.year, today.month

    def show() -> None:
        document = _calendar_document_or_load()
        sys.stdout.write(
            render_month(year, month, document=document, today=today) + "\n\n"
        )
        sys.stdout.write(format_agenda(today, document) + "\n\n")
        sys.stdout.write(format_upcoming(7, document=document) + "\n")
        sys.stdout.write(
            "\n[n]ext month  [p]revious month  [g]o to month  "
            "[a]dd  [d]elete  [u]pcoming  [s]earch  [q]uit\n"
        )

    show()
    while True:
        try:
            raw = input("calendar> ")
        except (EOFError, KeyboardInterrupt):
            sys.stdout.write("\n")
            return 0
        line = raw.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        command = parts[0].lower()
        argument = parts[1].strip() if len(parts) > 1 else ""
        if command in ("q", "quit", "exit"):
            return 0
        if command in ("h", "help", "?"):
            sys.stdout.write(
                "Commands: n, p, g YYYY-MM, a, d ID, u [days], s QUERY, q\n"
            )
            continue
        try:
            if command == "n":
                year, month = shift_month(year, month, 1)
                show()
            elif command == "p":
                year, month = shift_month(year, month, -1)
                show()
            elif command == "g":
                if not argument:
                    argument = input("Month or date (YYYY-MM or YYYY-MM-DD): ").strip()
                if len(argument) == 10:
                    day = parse_date(argument)
                    year, month = day.year, day.month
                    sys.stdout.write(
                        render_month(year, month, today=today) + "\n\n"
                        + format_agenda(day) + "\n"
                    )
                else:
                    year, month = parse_month(argument)
                    show()
            elif command == "a":
                title = input("Title: ").strip()
                date_value = (
                    input(f"Date (YYYY-MM-DD, blank for {today.isoformat()}): ").strip()
                    or today.isoformat()
                )
                time_value = input("Time (HH:MM, blank for all day): ").strip()
                notes = input("Notes (optional): ").strip()
                repeat = input("Repeat (none/daily/weekly/monthly/yearly): ").strip() or "none"
                until = input("Until (YYYY-MM-DD, blank for never): ").strip() or None
                event, _ = add_event(
                    title=title,
                    date=date_value,
                    time=time_value,
                    notes=notes,
                    repeat=repeat,
                    until=until,
                )
                sys.stdout.write(f"Added event #{event.id}: {event.title}\n")
            elif command == "d":
                if not argument:
                    argument = input("Event id to remove: ").strip()
                event, _ = remove_event(_int_arg(argument, what="event id", minimum=1))
                sys.stdout.write(f"Removed event #{event.id}: {event.title}\n")
            elif command == "u":
                days = _int_arg(argument, what="days", minimum=1, maximum=3660) if argument else 14
                sys.stdout.write(format_upcoming(days) + "\n")
            elif command == "s":
                if not argument:
                    argument = input("Search query: ").strip()
                matches = search_events(argument)
                if not matches:
                    sys.stdout.write("No matching events.\n")
                for event in matches:
                    sys.stdout.write(format_event_line(event) + "\n")
            else:
                sys.stdout.write(f"Unknown command {command!r}; type h for help.\n")
        except CopperError as exc:
            sys.stdout.write(f"error: {exc.message}\n")


# ---------------------------------------------------------------------------
# hotkeys
# ---------------------------------------------------------------------------


def _write_paged(text: str, pager: bool) -> None:
    if pager and sys.stdout.isatty():
        less = shutil.which("less")
        if less:
            payload = text if text.endswith("\n") else text + "\n"
            try:
                completed = subprocess.run(
                    [less, "-FRX"],
                    input=payload,
                    text=True,
                    check=False,
                )
            except OSError:
                pass
            else:
                if completed.returncode in (0, 1):
                    return
    sys.stdout.write(text if text.endswith("\n") else text + "\n")


def _cmd_hotkeys(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .hotkeys import (
        category_counts,
        format_cheatsheet,
        format_compact_table,
        load_binds,
        search_binds,
    )

    binds, warnings = load_binds()
    if args.list_categories:
        counts = category_counts(binds)
        if as_json:
            _json_dump(
                {
                    "categories": [{"name": name, "count": count} for name, count in counts],
                    "warnings": warnings,
                }
            )
        else:
            for name, count in counts:
                sys.stdout.write(f"{name:<16} {count}\n")
            for warning in warnings:
                sys.stderr.write(f"warning: {warning}\n")
        return 0
    filtered = search_binds(binds, args.query or "")
    category = args.category.strip().casefold() if args.category else None
    if category:
        filtered = [bind for bind in filtered if bind.category.casefold() == category]
    if as_json:
        _json_dump(
            {
                "binds": [bind.as_dict() for bind in filtered],
                "warnings": warnings,
                "categories": [name for name, _ in category_counts(binds)],
            }
        )
        return 0
    if args.compact:
        text = format_compact_table(filtered, width=args.width)
    else:
        text = format_cheatsheet(
            filtered,
            width=args.width,
            category=category,
            highlight=args.query,
            color=color,
        )
    for warning in warnings:
        sys.stderr.write(f"warning: {warning}\n")
    _write_paged(text, bool(args.pager))
    return 0


# ---------------------------------------------------------------------------
# panel
# ---------------------------------------------------------------------------

_PANEL_TABS = (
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

_PANEL_ALIASES = {
    "system": "power",
    "display": "power",
    "appearance": "themes",
    "theme": "themes",
    "wallpaper": "wallpapers",
    "wifi": "network",
    "bt": "bluetooth",
    "sound": "audio",
    "control": "dashboard",
    "control-centre": "dashboard",
    "control-center": "dashboard",
    "home": "dashboard",
    "info": "about",
    "preferences": "settings",
}


def _resolve_panel_tab(raw: str) -> str:
    key = (raw or "dashboard").strip().lower().replace("_", "-")
    key = _PANEL_ALIASES.get(key, key)
    try:
        from .panel import TAB_ORDER

        tabs: Sequence[str] = TAB_ORDER
    except Exception:
        tabs = _PANEL_TABS
    if key not in tabs:
        raise CopperError(
            f"unknown panel tab {raw!r}; known tabs: {', '.join(tabs)}",
            code="unknown-tab",
        )
    return key


def _cmd_panel(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .panel import build_page, run_panel, snapshot

    tab = _resolve_panel_tab(args.tab or args.start or "dashboard")
    interactive = bool(
        not args.snapshot
        and not as_json
        and sys.stdin.isatty()
        and sys.stdout.isatty()
        and not (os.environ.get("TERM") or "").lower() in ("", "dumb")
    )
    if not interactive:
        # Build the page first even for snapshots so a typo reports the same error.
        if not args.all:
            build_page(tab, settings)
        text = snapshot(
            tab,
            all_tabs=bool(args.all),
            width=args.width,
            color=color,
            detail=not args.no_detail,
            settings=settings,
        )
        if as_json:
            _json_dump(
                {
                    "tab": tab,
                    "all_tabs": bool(args.all),
                    "width": args.width,
                    "snapshot": text,
                }
            )
        else:
            sys.stdout.write(text + "\n")
        return 0
    build_page(tab, settings)
    try:
        import curses

        curses.wrapper(run_panel, settings=settings, start_tab=tab)
    except CopperError:
        raise
    except Exception as exc:
        raise CopperError(
            f"could not start the curses control centre: {exc}",
            code="curses-failed",
        ) from exc
    return 0


# ---------------------------------------------------------------------------
# quick-settings
# ---------------------------------------------------------------------------


def _cmd_quick_settings(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .quick_settings import collect_snapshot, format_snapshot

    if args.snapshot or as_json or args.scan:
        snapshot = collect_snapshot(settings, scan=bool(args.scan))
        if as_json:
            _json_dump(snapshot.as_dict())
        else:
            sys.stdout.write(format_snapshot(snapshot) + "\n")
        return 0
    from .quick_settings_gtk import launch

    return launch([])


# ---------------------------------------------------------------------------
# action
# ---------------------------------------------------------------------------


def _cmd_action(args: argparse.Namespace, settings: Settings, color: bool, as_json: bool) -> int:
    from .actions import ACTIONS, run_action

    name = args.name.strip().lower()
    rest = list(args.arguments or [])
    if name == "panel" and rest:
        if len(rest) != 1:
            raise CopperError("usage: copper-hub action panel [tab]", code="invalid-usage")
        tab = _resolve_panel_tab(rest[0])
        from .session import open_suite_terminal

        try:
            result = open_suite_terminal("panel", ["--start", tab])
        except CopperError as exc:
            outcome: dict[str, Any] = {
                "ok": False,
                "action": "panel",
                "error": sanitize_multiline(exc.message, limit=200),
                "code": exc.code,
            }
            if as_json:
                _json_dump(outcome)
            else:
                sys.stderr.write(f"action panel failed: {outcome['error']}\n")
            return 1
        outcome = {
            "ok": True,
            "action": "panel",
            "description": "Open the Copper control centre",
            "category": "desktop",
            "result": result,
        }
        if as_json:
            _json_dump(outcome)
        elif not args.quiet:
            sys.stdout.write(f"Opened the control centre on the {tab} tab.\n")
        return 0
    if rest:
        if name not in ACTIONS:
            raise CopperError(f"unknown action {args.name!r}", code="unknown-action")
        raise CopperError(
            f"action {name!r} takes no arguments (got {' '.join(rest)!r})",
            code="invalid-usage",
        )
    outcome = run_action(name, settings=settings, notify_failure=True)
    if as_json:
        _json_dump(outcome)
    elif outcome.get("ok"):
        if not args.quiet:
            label = outcome.get("action", name)
            description = outcome.get("description", "")
            sys.stdout.write(f"{label}: {description}\n" if description else f"{label}: ok\n")
    else:
        sys.stderr.write(
            f"action {outcome.get('action', name)} failed: {outcome.get('error', 'unknown error')}\n"
        )
    return 0 if outcome.get("ok") else 1


# ---------------------------------------------------------------------------
# Parser construction
# ---------------------------------------------------------------------------


def _add_notify(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--notify", action="store_true", help="send a desktop notification")


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="copper-hub",
        description="Copper Desktop control centre and Niri session toolkit.",
        epilog=(
            "Every subcommand accepts --json, --color and --no-color anywhere on "
            "the command line.  Run 'copper-hub <command> --help' for options."
        ),
    )
    parser.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    parser.add_argument("--json", action="store_true", help="emit machine-readable JSON")
    parser.add_argument("--color", action="store_true", help="force ANSI colour output")
    parser.add_argument("--no-color", action="store_true", help="disable ANSI colour output")
    sub = parser.add_subparsers(dest="command", metavar="COMMAND")

    # doctor ---------------------------------------------------------------
    p = sub.add_parser("doctor", help="check the desktop session and suite")
    p.add_argument("--profile", choices=("full", "minimal"), default="full")
    p.add_argument("--strict", action="store_true", help="treat warnings as failures")
    p.add_argument("--no-services", action="store_true", help="skip live daemon probes")
    p.add_argument("--no-skips", action="store_true", help="hide skipped checks in text output")
    p.set_defaults(func=_cmd_doctor)

    # theme ----------------------------------------------------------------
    p = sub.add_parser("theme", help="list, preview and apply desktop themes")
    p.set_defaults(func=_cmd_theme_list, theme_cmd=None)
    tsub = p.add_subparsers(dest="theme_cmd", metavar="ACTION")
    t = tsub.add_parser("list", aliases=["ls"], help="list available themes")
    t.add_argument("--json", action="store_true", help=argparse.SUPPRESS)
    t.set_defaults(func=_cmd_theme_list)
    # Ensure the no-subcommand default ("theme") also supplies this attribute.
    p.set_defaults(theme_cmd=None, func=_cmd_theme_list)
    t = tsub.add_parser("apply", aliases=["set"], help="apply a theme by id")
    t.add_argument("theme_id")
    t.add_argument("--no-wire", action="store_true", help="do not add the include to config.kdl")
    t.add_argument("--no-reload", action="store_true", help="do not signal Waybar/SwayNC")
    t.add_argument("--no-notify", action="store_true", help="suppress the theme notification")
    t.set_defaults(func=_cmd_theme_apply)
    for verb, help_text in (("next", "apply the next theme"), ("prev", "apply the previous theme")):
        t = tsub.add_parser(verb, help=help_text)
        t.add_argument("--no-wire", action="store_true")
        t.set_defaults(func=_cmd_theme_cycle)
    t = tsub.add_parser("current", help="show the active theme id")
    t.set_defaults(func=_cmd_theme_current)
    t = tsub.add_parser("verify", help="strictly validate every shipped theme")
    t.set_defaults(func=_cmd_theme_verify)
    t = tsub.add_parser("preview", help="show palette preview and contrast report")
    t.add_argument("theme_id")
    t.set_defaults(func=_cmd_theme_preview)
    t = tsub.add_parser("wire", help="ensure the Niri config includes copper-theme.kdl")
    t.set_defaults(func=_cmd_theme_wire)
    t = tsub.add_parser("a11y", help="report contrast ratios for a theme")
    t.add_argument("theme_id")
    t.set_defaults(func=_cmd_theme_a11y)

    # wallpaper ------------------------------------------------------------
    p = sub.add_parser("wallpaper", help="list, switch and configure wallpapers")
    p.set_defaults(func=_cmd_wallpaper_list, wallpaper_cmd=None)
    wsub = p.add_subparsers(dest="wallpaper_cmd", metavar="ACTION")
    t = wsub.add_parser("list", aliases=["ls"], help="list wallpapers")
    t.set_defaults(func=_cmd_wallpaper_list)
    t = wsub.add_parser("current", help="show the current wallpaper")
    t.set_defaults(func=_cmd_wallpaper_current)
    t = wsub.add_parser("apply", aliases=["set"], help="switch to a wallpaper by name or path")
    t.add_argument("spec", nargs="?", default=None)
    t.add_argument("--mode", choices=("fill", "fit", "stretch", "center", "tile"))
    _add_notify(t)
    t.set_defaults(func=_cmd_wallpaper_apply)
    for verb, help_text in (("next", "switch to the next wallpaper"), ("prev", "switch to the previous wallpaper")):
        t = wsub.add_parser(verb, help=help_text)
        _add_notify(t)
        t.set_defaults(func=_cmd_wallpaper_cycle)
    t = wsub.add_parser("mode", help="set the scaling mode")
    t.add_argument("mode", choices=("fill", "fit", "stretch", "center", "tile"))
    t.set_defaults(func=_cmd_wallpaper_mode)

    # settings -------------------------------------------------------------
    p = sub.add_parser("settings", help="inspect and change Copper Desktop preferences")
    p.set_defaults(func=_cmd_settings_list, section=None)
    ssub = p.add_subparsers(dest="settings_cmd", metavar="ACTION")
    t = ssub.add_parser("list", aliases=["show"], help="list settings and overrides")
    t.add_argument("section", nargs="?", default=None)
    t.set_defaults(func=_cmd_settings_list)
    t = ssub.add_parser("get", help="print one setting")
    t.add_argument("key")
    t.set_defaults(func=_cmd_settings_get)
    t = ssub.add_parser("set", help="validate and save one setting")
    t.add_argument("key")
    t.add_argument("value")
    t.set_defaults(func=_cmd_settings_set)
    t = ssub.add_parser("reset", help="reset one setting or all settings")
    t.add_argument("key", nargs="?", default=None)
    t.set_defaults(func=_cmd_settings_reset)
    t = ssub.add_parser("path", help="print the settings file path")
    t.set_defaults(func=_cmd_settings_path)

    # audio ----------------------------------------------------------------
    p = sub.add_parser("audio", help="control output volume and microphone mute")
    p.set_defaults(func=_cmd_audio_status)
    asub = p.add_subparsers(dest="audio_cmd", metavar="ACTION")
    t = asub.add_parser("status", help="show default sink volume and mute state")
    t.set_defaults(func=_cmd_audio_status)
    t = asub.add_parser("set", help="set output volume to a percentage (0-150)")
    t.add_argument("percent", type=float)
    _add_notify(t)
    t.set_defaults(func=_cmd_audio_set)
    for verb, help_text, function in (
        ("up", "raise the volume", _cmd_audio_up),
        ("down", "lower the volume", _cmd_audio_down),
    ):
        t = asub.add_parser(verb, help=help_text)
        t.add_argument("step", nargs="?", type=float, default=None)
        _add_notify(t)
        t.set_defaults(func=function)
    for verb, help_text, function in (
        ("mute", "toggle output mute", _cmd_audio_mute),
        ("toggle-mute", "toggle output mute", _cmd_audio_mute),
        ("toggle", "toggle output mute", _cmd_audio_mute),
        ("mic-mute", "toggle microphone mute", _cmd_audio_mic),
    ):
        t = asub.add_parser(verb, help=help_text)
        _add_notify(t)
        t.set_defaults(func=function)
    t = asub.add_parser("set-mute", help="mute or unmute the output")
    t.add_argument("muted", choices=("on", "off", "true", "false", "yes", "no", "1", "0"))
    _add_notify(t)
    t.set_defaults(func=_cmd_audio_set_mute)
    t = asub.add_parser("summary", help="Waybar-style compact summary")
    t.set_defaults(func=_cmd_audio_summary)
    t = asub.add_parser("unmute", help="unmute the output")
    t.add_argument("--notify", action="store_true")
    t.set_defaults(func=_cmd_audio_set_mute, muted="off")

    # network --------------------------------------------------------------
    p = sub.add_parser("network", help="inspect and control NetworkManager connections")
    p.set_defaults(func=_cmd_network_status, interface=None)
    nsub = p.add_subparsers(dest="network_cmd", metavar="ACTION")
    t = nsub.add_parser("status", help="show connectivity and devices")
    t.add_argument("--interface", "-i", default=None)
    t.set_defaults(func=_cmd_network_status)
    t = nsub.add_parser("scan", help="scan for visible Wi-Fi networks")
    t.add_argument("--interface", "-i", default=None)
    t.add_argument("--no-rescan", action="store_true")
    t.set_defaults(func=_cmd_network_scan)
    t = nsub.add_parser("connect", help="connect to a Wi-Fi network")
    t.add_argument("ssid")
    t.add_argument("--interface", "-i", default=None)
    t.add_argument("--hidden", action="store_true")
    t.add_argument("--ask", action="store_true", help="prompt for the password with getpass")
    t.add_argument("--password-stdin", action="store_true", help="read the password as one line from stdin")
    t.set_defaults(func=_cmd_network_connect)
    t = nsub.add_parser("disconnect", help="disconnect the active Wi-Fi connection")
    t.add_argument("--interface", "-i", default=None)
    t.set_defaults(func=_cmd_network_disconnect)
    for verb, help_text in (("on", "turn Wi-Fi on"), ("off", "turn Wi-Fi off"), ("toggle", "toggle Wi-Fi")):
        t = nsub.add_parser(verb, help=help_text)
        t.set_defaults(func=_cmd_network_toggle)
    t = nsub.add_parser("summary", help="Waybar-style network summary")
    t.add_argument("--interface", "-i", default=None)
    t.set_defaults(func=_cmd_network_summary)

    # bluetooth ------------------------------------------------------------
    p = sub.add_parser("bluetooth", help="inspect and control the Bluetooth controller")
    p.set_defaults(func=_cmd_bluetooth_status)
    bsub = p.add_subparsers(dest="bluetooth_cmd", metavar="ACTION")
    t = bsub.add_parser("status", help="show controller and paired devices")
    t.set_defaults(func=_cmd_bluetooth_status)
    for verb, help_text in (("on", "power Bluetooth on"), ("off", "power Bluetooth off"), ("toggle", "toggle Bluetooth")):
        t = bsub.add_parser(verb, help=help_text)
        t.set_defaults(func=_cmd_bluetooth_power)
    t = bsub.add_parser("scan", help="scan for nearby Bluetooth devices")
    t.add_argument("--seconds", type=int, default=6)
    t.set_defaults(func=_cmd_bluetooth_scan)
    for verb, help_text, function in (
        ("connect", "connect a paired device by MAC address", _cmd_bluetooth_connect),
        ("disconnect", "disconnect a device by MAC address", _cmd_bluetooth_disconnect),
    ):
        t = bsub.add_parser(verb, help=help_text)
        t.add_argument("address")
        t.set_defaults(func=function)
    t = bsub.add_parser("summary", help="Waybar-style Bluetooth summary")
    t.set_defaults(func=_cmd_bluetooth_summary)

    # brightness -----------------------------------------------------------
    p = sub.add_parser("brightness", help="control the display backlight")
    p.set_defaults(func=_cmd_brightness_status)
    brsub = p.add_subparsers(dest="brightness_cmd", metavar="ACTION")
    t = brsub.add_parser("status", help="show backlight percentage")
    t.set_defaults(func=_cmd_brightness_status)
    t = brsub.add_parser("set", help="set brightness percentage")
    t.add_argument("percent", type=float)
    _add_notify(t)
    t.set_defaults(func=_cmd_brightness_set)
    for verb, help_text, function in (
        ("up", "raise brightness", _cmd_brightness_up),
        ("down", "lower brightness", _cmd_brightness_down),
    ):
        t = brsub.add_parser(verb, help=help_text)
        t.add_argument("step", nargs="?", type=float, default=None)
        _add_notify(t)
        t.set_defaults(func=function)

    # power ----------------------------------------------------------------
    p = sub.add_parser("power", help="power profiles, idle inhibitor, vitals and session power")
    p.set_defaults(func=_cmd_power_menu)
    psub = p.add_subparsers(dest="power_cmd", metavar="ACTION")
    t = psub.add_parser("idle", help="show or control the idle inhibitor")
    group = t.add_mutually_exclusive_group()
    group.add_argument("--toggle", dest="idle_action", action="store_const", const="toggle")
    group.add_argument("--on", dest="idle_action", action="store_const", const="on")
    group.add_argument("--off", dest="idle_action", action="store_const", const="off")
    t.add_argument("--minutes", type=int, default=None)
    t.add_argument("--timed", action="store_true", help="use idle.default_minutes")
    _add_notify(t)
    t.set_defaults(func=_cmd_power_idle, idle_action=None)
    t = psub.add_parser("vitals", help="show load, memory, disk, uptime and temperature")
    t.set_defaults(func=_cmd_power_vitals)
    t = psub.add_parser("battery", help="show battery capacity and charging state")
    t.set_defaults(func=_cmd_power_battery)
    t = psub.add_parser("profile", aliases=["profiles"], help="show, set or cycle the power profile")
    t.add_argument("name", nargs="?", default=None)
    t.add_argument("--cycle", action="store_true")
    t.set_defaults(func=_cmd_power_profile)
    for verb, help_text, function in (
        ("off", "power off the machine", _cmd_power_off),
        ("reboot", "reboot the machine", _cmd_power_reboot),
        ("suspend", "suspend to RAM", _cmd_power_suspend),
        ("logout", "quit the Niri session", _cmd_power_logout),
    ):
        t = psub.add_parser(verb, help=help_text)
        t.add_argument("--yes", "-y", action="store_true")
        t.set_defaults(func=function)
    t = psub.add_parser("lock", help="lock the session")
    t.set_defaults(func=_cmd_power_lock)
    t = psub.add_parser("menu", help="list power menu entries")
    t.set_defaults(func=_cmd_power_menu)
    t = psub.add_parser("entry", help="run one power menu entry")
    t.add_argument("id")
    t.add_argument("--yes", "-y", action="store_true")
    t.set_defaults(func=_cmd_power_entry)

    # media ----------------------------------------------------------------
    p = sub.add_parser("media", help="control MPRIS media players")
    p.set_defaults(func=_cmd_media_status)
    msub = p.add_subparsers(dest="media_cmd", metavar="ACTION")
    t = msub.add_parser("status", help="show the active player and track")
    t.set_defaults(func=_cmd_media_status)
    for verb, action_name, help_text in (
        ("play", "play", "start playback"),
        ("pause", "pause", "pause playback"),
        ("toggle", "play-pause", "toggle play/pause"),
        ("play-pause", "play-pause", "toggle play/pause"),
        ("next", "next", "skip to the next track"),
        ("previous", "previous", "return to the previous track"),
        ("prev", "previous", "return to the previous track"),
        ("stop", "stop", "stop playback"),
    ):
        t = msub.add_parser(verb, help=help_text)
        _add_notify(t)
        t.set_defaults(func=_cmd_media_action, media_action=action_name)

    # notifications --------------------------------------------------------
    p = sub.add_parser("notifications", help="control SwayNotificationCenter")
    p.set_defaults(func=_cmd_notifications_status)
    ntf = p.add_subparsers(dest="notifications_cmd", metavar="ACTION")
    t = ntf.add_parser("status", help="show count, Do Not Disturb and inhibit state")
    t.set_defaults(func=_cmd_notifications_status)
    t = ntf.add_parser("dnd", help="toggle or set Do Not Disturb")
    t.add_argument("mode", nargs="?", choices=("on", "off", "toggle"), default="toggle")
    _add_notify(t)
    t.set_defaults(func=_cmd_notifications_dnd)
    t = ntf.add_parser("toggle", aliases=["center"], help="toggle the notification centre")
    t.set_defaults(func=_cmd_notifications_toggle)
    t = ntf.add_parser("close", help="close all popups")
    t.set_defaults(func=_cmd_notifications_close)
    t = ntf.add_parser("reload", help="ask SwayNC to reload CSS or configuration")
    t.add_argument("--config", action="store_true", help="reload configuration instead of CSS")
    _add_notify(t)
    t.set_defaults(func=_cmd_notifications_reload)
    t = ntf.add_parser("summary", help="Waybar-style notification summary")
    t.set_defaults(func=_cmd_notifications_summary)

    # clipboard ------------------------------------------------------------
    p = sub.add_parser("clipboard", help="read, copy and browse cliphist history")
    p.set_defaults(func=_cmd_clipboard_summary)
    csub = p.add_subparsers(dest="clipboard_cmd", metavar="ACTION")
    for verb in ("status", "summary"):
        t = csub.add_parser(verb, help="Waybar-style clipboard summary")
        t.set_defaults(func=_cmd_clipboard_summary)
    t = csub.add_parser("list", aliases=["history"], help="list clipboard history")
    t.add_argument("--limit", type=int, default=None)
    t.set_defaults(func=_cmd_clipboard_list)
    t = csub.add_parser("copy", help="copy text (argument or stdin) to the clipboard")
    t.add_argument("text", nargs="?", default=None)
    t.set_defaults(func=_cmd_clipboard_copy)
    t = csub.add_parser("read", help="print the current clipboard text")
    t.set_defaults(func=_cmd_clipboard_read)
    t = csub.add_parser("restore", help="restore a cliphist entry by id")
    t.add_argument("entry_id", type=int)
    t.set_defaults(func=_cmd_clipboard_restore)
    t = csub.add_parser("wipe", aliases=["clear"], help="clear clipboard history")
    t.set_defaults(func=_cmd_clipboard_wipe)

    # session --------------------------------------------------------------
    p = sub.add_parser("session", help="Niri IPC, power helpers and app launching")
    p.set_defaults(func=_cmd_session_status, no_windows=False)
    ses = p.add_subparsers(dest="session_cmd", metavar="ACTION")
    t = ses.add_parser("status", help="show Niri version, outputs, workspaces and windows")
    t.add_argument("--no-windows", action="store_true")
    t.set_defaults(func=_cmd_session_status)
    t = ses.add_parser("actions", help="list validated Niri msg actions")
    t.set_defaults(func=_cmd_session_actions)
    t = ses.add_parser("action", help="run a validated Niri msg action")
    t.add_argument("name")
    # REMAINDER so validated flags such as `close-window --id 42` reach
    # session.niri_action() instead of being rejected by argparse.
    t.add_argument("arguments", nargs=argparse.REMAINDER)
    t.set_defaults(func=_cmd_session_action)
    t = ses.add_parser("display", help="show monitor/output information")
    t.set_defaults(func=_cmd_session_display)
    t = ses.add_parser("terminal", help="open kitty or foot, optionally running a command")
    t.add_argument("rest", nargs=argparse.REMAINDER)
    t.set_defaults(func=_cmd_session_terminal)
    t = ses.add_parser("launcher", help="open fuzzel")
    t.set_defaults(func=_cmd_session_launcher)
    t = ses.add_parser("open", help="open a Copper Desktop tool in a terminal")
    t.add_argument(
        "target",
        choices=("panel", "settings", "calculator", "calendar", "hotkeys", "doctor"),
    )
    t.set_defaults(func=_cmd_session_open)

    # calc -----------------------------------------------------------------
    p = sub.add_parser("calc", help="safe expression calculator and REPL")
    p.add_argument("expression", nargs="*")
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--deg", action="store_true", help="use degrees for trigonometric functions")
    mode.add_argument("--rad", action="store_true", help="use radians for trigonometric functions")
    p.add_argument("--history", action="store_true", help="show calculation history")
    p.add_argument("--clear-history", action="store_true", help="clear calculation history")
    p.add_argument("--no-save", action="store_true", help="do not record this evaluation")
    p.set_defaults(func=_cmd_calc)

    # convert --------------------------------------------------------------
    p = sub.add_parser("convert", help="convert units (e.g. '10 km to mi')")
    p.add_argument("expression", nargs="*")
    p.add_argument("--list", action="store_true", help="list known units")
    p.add_argument("--dimension", default=None, help="filter --list to one dimension")
    p.set_defaults(func=_cmd_convert)

    # units ----------------------------------------------------------------
    p = sub.add_parser("units", help="list unit dimensions and symbols")
    p.add_argument("dimension", nargs="?", default=None)
    p.set_defaults(func=_cmd_units)

    # calendar -------------------------------------------------------------
    p = sub.add_parser("calendar", help="month grid, agenda and local calendar events")
    p.add_argument("--interactive", action="store_true", help="open the interactive calendar loop")
    p.set_defaults(func=_cmd_calendar_entry)
    calsub = p.add_subparsers(dest="calendar_cmd", metavar="ACTION")
    t = calsub.add_parser("month", help="render a month grid")
    t.add_argument("--month", default=None, help="YYYY-MM (default: current month)")
    t.add_argument("--week-start", default="monday")
    t.add_argument("--cell-width", type=int, default=4)
    t.add_argument("--no-week-numbers", action="store_true")
    t.add_argument("--summary", action="store_true", help="append a per-day event list")
    # Defaults for the top-level parser when "month" is omitted.
    for key, value in (
        ("month", None),
        ("week_start", "monday"),
        ("cell_width", 4),
        ("no_week_numbers", False),
        ("summary", False),
    ):
        p.set_defaults(**{key: value})
    t.set_defaults(func=_cmd_calendar_month)
    t = calsub.add_parser("agenda", help="show events for one day")
    t.add_argument("date", nargs="?", default=None)
    t.set_defaults(func=_cmd_calendar_agenda)
    t = calsub.add_parser("upcoming", help="list events in the next N days")
    t.add_argument("--days", type=int, default=14)
    t.set_defaults(func=_cmd_calendar_upcoming)
    t = calsub.add_parser("add", help="add a calendar event")
    t.add_argument("title_positional", nargs="?", default=None)
    t.add_argument("date_positional", nargs="?", default=None)
    t.add_argument("--title", dest="title_option", default=None)
    t.add_argument("--date", dest="date_option", default=None)
    t.add_argument("--time", default="")
    t.add_argument("--notes", default="")
    t.add_argument("--repeat", choices=("none", "daily", "weekly", "monthly", "yearly"), default="none")
    t.add_argument("--until", default=None)
    t.set_defaults(func=_cmd_calendar_add)
    t = calsub.add_parser("remove", aliases=["rm", "delete"], help="remove an event by id")
    t.add_argument("id", type=int)
    t.set_defaults(func=_cmd_calendar_remove)
    t = calsub.add_parser("search", help="search event titles and notes")
    t.add_argument("query", nargs="+")
    t.set_defaults(func=_cmd_calendar_search)
    t = calsub.add_parser("export", help="export events as iCalendar text")
    t.add_argument("--output", "-o", default=None)
    t.add_argument("--name", default="Copper Desktop")
    t.set_defaults(func=_cmd_calendar_export)
    t = calsub.add_parser("import", help="import iCalendar text from a file or stdin")
    t.add_argument("file", nargs="?", default="-")
    t.set_defaults(func=_cmd_calendar_import)

    # hotkeys --------------------------------------------------------------
    p = sub.add_parser("hotkeys", help="render a Niri keybinding cheat sheet")
    p.add_argument("--query", "-q", default=None)
    p.add_argument("--category", "-c", default=None)
    p.add_argument("--compact", action="store_true")
    p.add_argument("--pager", action="store_true")
    p.add_argument("--width", type=int, default=100)
    p.add_argument("--list-categories", action="store_true")
    p.set_defaults(func=_cmd_hotkeys)

    # panel ----------------------------------------------------------------
    p = sub.add_parser("panel", help="Copper Control Centre (curses TUI or text snapshot)")
    p.add_argument("--snapshot", action="store_true", help="render text instead of curses")
    p.add_argument("--all", action="store_true", help="render every tab")
    p.add_argument("--tab", default=None, help="tab to show (default dashboard)")
    p.add_argument("--start", default=None, help="starting tab for the curses UI")
    p.add_argument("--width", type=int, default=100)
    p.add_argument("--no-detail", action="store_true")
    p.set_defaults(func=_cmd_panel)

    # quick-settings -------------------------------------------------------
    p = sub.add_parser("quick-settings", help="open the Copper quick-settings panel or print its snapshot")
    p.add_argument("--snapshot", action="store_true", help="print state instead of opening the GTK panel")
    p.add_argument(
        "--scan",
        action="store_true",
        help="print a snapshot that includes a live Wi-Fi scan",
    )
    p.set_defaults(func=_cmd_quick_settings, snapshot=False, scan=False)

    # action ---------------------------------------------------------------
    p = sub.add_parser("action", help="run a named desktop action (used by Waybar and Niri)")
    p.add_argument("name")
    p.add_argument("arguments", nargs="*")
    p.add_argument("--quiet", "-q", action="store_true")
    p.set_defaults(func=_cmd_action)

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    """Entry point for the ``copper-hub`` launcher."""

    raw = list(sys.argv[1:] if argv is None else argv)
    json_mode = False
    color_choice: bool | None = None
    cleaned: list[str] = []
    for item in raw:
        if item == "--json":
            json_mode = True
            continue
        if item == "--color":
            color_choice = True
            continue
        if item == "--no-color":
            color_choice = False
            continue
        cleaned.append(item)

    parser = _build_parser()
    try:
        args = parser.parse_args(cleaned)
    except SystemExit as exc:
        code = exc.code
        return int(code) if isinstance(code, int) else 1

    func: Handler | None = getattr(args, "func", None)
    if func is None:
        parser.print_help()
        return 2
    color = (
        color_choice
        if color_choice is not None
        else bool(sys.stdout.isatty() and not os.environ.get("NO_COLOR"))
    )
    try:
        settings = load_settings()
        result = func(args, settings, color, json_mode)
        return 0 if result is None else int(result)
    except BrokenPipeError:
        return 0
    except KeyboardInterrupt:
        sys.stderr.write("\nInterrupted.\n")
        return 130
    except CopperError as exc:
        if json_mode:
            _json_dump({"ok": False, "error": exc.message, "code": exc.code})
        else:
            sys.stderr.write(f"copper-hub: {exc.message}\n")
        return 1
    except Exception as exc:  # pragma: no cover - defensive CLI boundary
        message = sanitize_multiline(f"{type(exc).__name__}: {exc}", limit=240)
        if json_mode:
            _json_dump({"ok": False, "error": message, "code": "unexpected-error"})
        else:
            sys.stderr.write(f"copper-hub: unexpected error: {message}\n")
        return 1


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
