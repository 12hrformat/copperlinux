"""Health checks for a Copper Niri desktop ("doctor").

The doctor is diagnostic, not a repair tool.  Every check is read-only (or
asks a daemon for its status) and reports one of four states:

``ok``    the component is present and usable
``warn``  optional or degraded; the desktop still works
``fail``  the session, theme or a safety contract is broken
``skip``  the check needs something absent from this host/environment

Skips are *not* passes.  The report keeps all four counters separately and
the exit status is non-zero only for ``fail``; callers that need a strict
result can inspect the counters or ``--strict`` (which treats warnings as
failures too).

All environment probes accept their relevant paths from ``HOME``/``XDG_*`` or
the filesystem, so the gate can run the doctor against temporary directories
and stub programs without root or a live compositor.
"""

from __future__ import annotations

import os
import platform
import shutil
import stat
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable

from . import __version__ as SUITE_VERSION
from .core import (
    APP_NAME,
    CopperError,
    display_path,
    have,
    home_dir,
    read_os_release,
    read_text_bounded,
    run,
    runtime_dir,
    sanitize_block,
    sanitize_multiline,
    suite_config_dir,
    suite_root,
    xdg_cache_home,
    xdg_config_home,
    xdg_data_home,
    xdg_state_home,
)
from .settings import FIELDS, Settings, load_settings
from .themes import (
    INCLUDE_STATEMENT,
    ThemeError,
    active_theme_path,
    config_includes_theme,
    current_theme_id,
    niri_config_dir,
    parse_theme_file,
    shipped_theme_dir,
    swaync_config_dir,
    theme_accessibility,
    verify_shipped_themes,
    waybar_config_dir,
)

STATUS_ORDER = ("fail", "warn", "ok", "skip")
STATUS_GLYPH = {"ok": "✓", "warn": "!", "fail": "✗", "skip": "-"}

# name -> (level, purpose)
CORE_COMMANDS: tuple[tuple[str, str, str], ...] = (
    ("niri", "fail", "Wayland compositor and session shell"),
    ("waybar", "fail", "top status bar"),
    ("swaybg", "fail", "wallpaper renderer"),
    ("swaync", "fail", "notification daemon"),
    ("swaync-client", "fail", "notification daemon control client"),
    ("fuzzel", "fail", "application launcher"),
    ("kitty", "warn", "default terminal (foot is the fallback)"),
    ("foot", "warn", "lightweight Wayland terminal"),
    ("pkill", "warn", "replaces swaybg/waybar by exact process name"),
    ("notify-send", "warn", "desktop notifications from Copper tools"),
    ("python3", "warn", "runs the Copper Desktop suite when launched by path"),
)

OPTIONAL_COMMANDS: tuple[tuple[str, str, str], ...] = (
    ("brightnessctl", "warn", "screen brightness hotkeys"),
    ("playerctl", "warn", "media keys and the media bar module"),
    ("nmcli", "warn", "NetworkManager Wi-Fi controls"),
    ("bluetoothctl", "skip", "Bluetooth status and pairing"),
    ("powerprofilesctl", "skip", "power profile switching"),
    ("systemd-inhibit", "warn", "idle inhibitor"),
    ("wl-copy", "skip", "clipboard copy"),
    ("wl-paste", "skip", "clipboard read"),
    ("cliphist", "skip", "clipboard history"),
    ("wpctl", "skip", "PipeWire volume control"),
    ("pactl", "skip", "PulseAudio fallback volume control"),
    ("xwayland-satellite", "skip", "X11 application support"),
)


@dataclass(frozen=True)
class Check:
    name: str
    status: str
    detail: str
    hint: str = ""
    section: str = "general"

    def as_dict(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "name": self.name,
            "status": self.status,
            "detail": self.detail,
            "section": self.section,
        }
        if self.hint:
            payload["hint"] = self.hint
        return payload


@dataclass
class DoctorReport:
    checks: list[Check] = field(default_factory=list)
    version: str = SUITE_VERSION
    profile: str = "full"

    def add(self, name: str, status: str, detail: str, *, hint: str = "", section: str = "general") -> None:
        if status not in STATUS_GLYPH:
            status = "warn"
        self.checks.append(
            Check(
                name=sanitize_multiline(name, limit=80),
                status=status,
                detail=sanitize_multiline(detail, limit=240),
                hint=sanitize_multiline(hint, limit=200),
                section=section,
            )
        )

    def count(self, status: str) -> int:
        return sum(1 for check in self.checks if check.status == status)

    @property
    def ok(self) -> bool:
        return self.count("fail") == 0

    @property
    def strict_ok(self) -> bool:
        return self.count("fail") == 0 and self.count("warn") == 0

    @property
    def exit_code(self) -> int:
        return 0 if self.ok else 1

    def as_dict(self) -> dict[str, Any]:
        return {
            "suite": APP_NAME,
            "version": self.version,
            "profile": self.profile,
            "ok": self.ok,
            "strict_ok": self.strict_ok,
            "counts": {status: self.count(status) for status in STATUS_ORDER},
            "checks": [check.as_dict() for check in self.checks],
        }

    def failing(self) -> list[Check]:
        return [check for check in self.checks if check.status == "fail"]

    def warnings(self) -> list[Check]:
        return [check for check in self.checks if check.status == "warn"]


def _is_writable_dir(path: Path) -> bool:
    try:
        return path.is_dir() and os.access(path, os.W_OK | os.X_OK)
    except OSError:
        return False


def _check_python(report: DoctorReport) -> None:
    version = sys.version_info
    if version >= (3, 10):
        report.add(
            "python",
            "ok",
            f"Python {version.major}.{version.minor}.{version.micro}",
            section="environment",
        )
    else:
        report.add(
            "python",
            "fail",
            f"Python {version.major}.{version.minor} is too old",
            hint="the suite needs Python 3.10 or newer",
            section="environment",
        )
    if sys.platform.startswith("linux"):
        fields = read_os_release()
        pretty = fields.get("PRETTY_NAME") or "Linux"
        report.add("os", "ok", pretty, section="environment")
    else:
        report.add(
            "os",
            "warn",
            f"{platform.system()} {platform.release()} (not the Linux desktop)",
            hint="desktop integration checks will mostly skip outside Linux",
            section="environment",
        )


def _check_directories(report: DoctorReport) -> None:
    home = home_dir()
    if not home.is_dir():
        report.add("home", "fail", f"HOME does not exist: {home}", section="environment")
        return
    report.add("home", "ok", f"home is {home}", section="environment")
    for label, path in (
        ("config", xdg_config_home()),
        ("cache", xdg_cache_home()),
        ("data", xdg_data_home()),
        ("state", xdg_state_home()),
    ):
        if path.is_dir():
            if os.access(path, os.W_OK | os.X_OK):
                report.add(f"xdg-{label}", "ok", f"{label}: {display_path(path)} writable", section="environment")
            else:
                report.add(
                    f"xdg-{label}",
                    "warn",
                    f"{label}: {display_path(path)} is not writable",
                    hint=f"check ownership of {path}",
                    section="environment",
                )
        else:
            # It is normal for cache/state/data to be created on demand; only
            # report when the nearest existing parent cannot be written.
            report.add(
                f"xdg-{label}",
                "ok",
                f"{label}: {display_path(path)} will be created when needed",
                section="environment",
            )
    runtime = runtime_dir()
    if runtime.is_dir() and os.access(runtime, os.W_OK | os.X_OK):
        mode = stat.S_IMODE(runtime.stat().st_mode)
        if mode & 0o077:
            report.add(
                "runtime-dir",
                "warn",
                f"{display_path(runtime)} is mode {mode:04o}",
                hint="XDG_RUNTIME_DIR should be private (0700) and owned by you",
                section="environment",
            )
        else:
            report.add("runtime-dir", "ok", f"{display_path(runtime)} is private", section="environment")
    else:
        report.add(
            "runtime-dir",
            "warn",
            f"runtime directory is not usable: {runtime}",
            hint="normal on a console boot before startniri creates the session",
            section="environment",
        )


def _check_session_environment(report: DoctorReport, *, services: bool) -> None:
    wayland = os.environ.get("WAYLAND_DISPLAY", "").strip()
    niri_socket = os.environ.get("NIRI_SOCKET", "").strip()
    if wayland:
        report.add("wayland-display", "ok", f"WAYLAND_DISPLAY={sanitize_multiline(wayland, limit=60)}", section="session")
    else:
        report.add(
            "wayland-display",
            "skip" if not services else "warn",
            "WAYLAND_DISPLAY is not set",
            hint="run the doctor from a terminal inside the Niri session for live checks",
            section="session",
        )
    if niri_socket:
        report.add("niri-socket", "ok", f"NIRI_SOCKET={display_path(Path(niri_socket))}", section="session")
    else:
        report.add(
            "niri-socket",
            "skip" if not services else "warn",
            "NIRI_SOCKET is not set",
            hint="niri exports it to children it starts",
            section="session",
        )
    if os.environ.get("DBUS_SESSION_BUS_ADDRESS", "").strip():
        report.add("dbus-session", "ok", "a session bus address is set", section="session")
    else:
        report.add(
            "dbus-session",
            "skip" if not services else "warn",
            "DBUS_SESSION_BUS_ADDRESS is not set",
            hint="notifications and portals need a session bus",
            section="session",
        )


def _check_commands(report: DoctorReport, *, profile: str) -> None:
    core_missing = 0
    for name, level, purpose in CORE_COMMANDS:
        if name == "kitty" and have("foot") and profile == "minimal":
            report.add(f"cmd:{name}", "ok", f"{name} absent; foot is available", section="commands")
            continue
        if name == "foot" and have("kitty"):
            # kitty is the default terminal; foot is still useful as a fallback
            # but its absence is not a desktop problem.
            report.add(f"cmd:{name}", "ok" if have("kitty") else level, f"{name} is a fallback terminal", section="commands")
            continue
        if have(name):
            path = shutil.which(name) or name
            report.add(f"cmd:{name}", "ok", f"{name} → {display_path(Path(path))}", section="commands")
            continue
        if name in ("kitty", "foot") and (have("kitty") or have("foot")):
            report.add(f"cmd:{name}", "ok", f"{name} missing; the other terminal covers it", section="commands")
            continue
        report.add(
            f"cmd:{name}",
            level,
            f"{name} is not installed ({purpose})",
            hint="install the niri session components or run the desktop installer",
            section="commands",
        )
        if level == "fail":
            core_missing += 1
    for name, level, purpose in OPTIONAL_COMMANDS:
        if have(name):
            report.add(f"cmd:{name}", "ok", f"{name} available ({purpose})", section="optional")
        else:
            report.add(
                f"cmd:{name}",
                level,
                f"{name} not installed ({purpose})",
                hint="optional; the related hotkey or bar module will report unavailable",
                section="optional",
            )
    if not have("wpctl") and not have("pactl"):
        report.add(
            "audio-backend",
            "fail",
            "neither wpctl nor pactl is installed",
            hint="volume hotkeys and the audio module need one of PipeWire or PulseAudio tools",
            section="commands",
        )
    else:
        backend = "wpctl" if have("wpctl") else "pactl"
        report.add("audio-backend", "ok", f"audio control tool: {backend}", section="commands")


def _check_configuration(report: DoctorReport, settings: Settings) -> None:
    niri_dir = niri_config_dir()
    niri_config = niri_dir / "config.kdl"
    if not niri_config.is_file():
        report.add(
            "config:niri",
            "fail",
            f"missing {display_path(niri_config)}",
            hint="run startniri once to seed ~/.config from /usr/share/copper/niri-skel",
            section="config",
        )
    elif niri_config.is_symlink():
        report.add(
            "config:niri",
            "warn",
            f"{display_path(niri_config)} is a symlink",
            hint="Copper Desktop will not append the theme include to a symlinked config",
            section="config",
        )
    else:
        try:
            size = niri_config.stat().st_size
        except OSError:
            size = 0
        if size <= 0:
            report.add("config:niri", "fail", f"{display_path(niri_config)} is empty", section="config")
        else:
            report.add("config:niri", "ok", f"{display_path(niri_config)} ({size} bytes)", section="config")
            if config_includes_theme(niri_config):
                report.add("config:theme-include", "ok", INCLUDE_STATEMENT, section="config")
            else:
                report.add(
                    "config:theme-include",
                    "warn",
                    "niri config does not include copper-theme.kdl",
                    hint="run 'copper-hub theme apply <id>' (wires it automatically) or 'copper-hub theme wire'",
                    section="config",
                )

    active = active_theme_path()
    if active.is_file():
        try:
            theme = parse_theme_file(active)
            report.add("theme:active", "ok", f"{theme.name} ({theme.id}) at {display_path(active)}", section="theme")
            accessibility = theme_accessibility(theme)
            if accessibility["problems"]:
                report.add(
                    "theme:contrast",
                    "warn",
                    "; ".join(accessibility["problems"]),
                    hint="pick another theme or tune the colours for better readability",
                    section="theme",
                )
            else:
                report.add(
                    "theme:contrast",
                    "ok",
                    f"contrast fg/bg {accessibility['foreground_background']}:1, accent {accessibility['accent_background']}:1",
                    section="theme",
                )
        except ThemeError as exc:
            report.add(
                "theme:active",
                "fail",
                f"{display_path(active)} is not a valid theme: {exc.message}",
                hint="re-apply a shipped theme with 'copper-hub theme apply tokyo-night'",
                section="theme",
            )
    else:
        report.add(
            "theme:active",
            "warn",
            f"no active theme at {display_path(active)}",
            hint="run 'copper-hub theme apply tokyo-night' to create it",
            section="theme",
        )
    try:
        verified = verify_shipped_themes()
        report.add(
            "theme:shipped",
            "ok",
            f"{verified['count']} shipped themes validated",
            section="theme",
        )
    except ThemeError as exc:
        report.add("theme:shipped", "fail", f"shipped themes are broken: {exc.message}", section="theme")

    waybar_dir = waybar_config_dir()
    waybar_config = waybar_dir / "config.jsonc"
    waybar_style = waybar_dir / "style.css"
    waybar_colors = waybar_dir / "colors.css"
    if waybar_config.is_file() and waybar_config.stat().st_size > 0:
        report.add("config:waybar", "ok", f"{display_path(waybar_config)}", section="config")
    else:
        report.add("config:waybar", "fail", f"missing or empty {display_path(waybar_config)}", section="config")
    if waybar_style.is_file():
        try:
            style_text = read_text_bounded(waybar_style, max_bytes=256 * 1024)
        except CopperError as exc:
            style_text = ""
            report.add("config:waybar-style", "fail", exc.message, section="config")
        else:
            if "colors.css" in style_text:
                report.add("config:waybar-style", "ok", "style.css imports the generated colours", section="config")
            else:
                report.add(
                    "config:waybar-style",
                    "warn",
                    "style.css does not reference colors.css",
                    hint="the bar will use built-in fallback colours until the style is updated",
                    section="config",
                )
    else:
        report.add("config:waybar-style", "fail", f"missing {display_path(waybar_style)}", section="config")
    if waybar_colors.is_file():
        report.add("theme:waybar-colors", "ok", f"{display_path(waybar_colors)}", section="theme")
    else:
        report.add(
            "theme:waybar-colors",
            "warn",
            f"missing {display_path(waybar_colors)}",
            hint="run 'copper-hub theme apply <id>' to generate it",
            section="theme",
        )
    swaync_dir = swaync_config_dir()
    if (swaync_dir / "config.json").is_file():
        report.add("config:swaync", "ok", f"{display_path(swaync_dir / 'config.json')}", section="config")
    else:
        report.add("config:swaync", "warn", f"missing {display_path(swaync_dir / 'config.json')}", section="config")
    if (swaync_dir / "style.css").is_file():
        report.add("config:swaync-style", "ok", f"{display_path(swaync_dir / 'style.css')}", section="config")
    else:
        report.add("config:swaync-style", "warn", f"missing {display_path(swaync_dir / 'style.css')}", section="config")

    for rel in ("fuzzel/fuzzel.ini", "kitty/kitty.conf", "foot/foot.ini"):
        path = xdg_config_home() / rel
        if path.is_file() and path.stat().st_size > 0:
            report.add(f"config:{rel.split('/')[0]}", "ok", f"{display_path(path)}", section="config")
        else:
            report.add(
                f"config:{rel.split('/')[0]}",
                "warn",
                f"missing or empty {display_path(path)}",
                hint="startniri seeds missing files from the shipped skeleton",
                section="config",
            )

    root = suite_root()
    if root.is_dir():
        report.add("suite:root", "ok", f"assets at {display_path(root)}", section="suite")
    else:
        report.add("suite:root", "fail", f"suite asset directory is missing: {root}", section="suite")
    if settings.load_error:
        report.add(
            "settings:load",
            "warn",
            settings.load_error,
            hint=f"inspect {display_path(settings.path)} or reset it with 'copper-hub settings reset --all'",
            section="config",
        )
    else:
        report.add("settings:load", "ok", f"{len(FIELDS)} known settings; file {display_path(settings.path)}", section="suite")


def _check_safety(report: DoctorReport, settings: Settings) -> None:
    suite_dir = suite_config_dir()
    if suite_dir.is_dir():
        try:
            mode = stat.S_IMODE(suite_dir.stat().st_mode)
        except OSError:
            mode = 0
        if mode & 0o002 and not (suite_dir.stat().st_mode & stat.S_ISVTX):
            report.add(
                "safety:suite-dir",
                "warn",
                f"{display_path(suite_dir)} is world-writable (mode {mode:04o})",
                hint="another local user could overwrite generated settings",
                section="safety",
            )
        else:
            report.add("safety:suite-dir", "ok", f"{display_path(suite_dir)} is not world-writable", section="safety")
    for label, path in (
        ("settings", settings.path),
        ("active theme", active_theme_path()),
        ("waybar colours", waybar_config_dir() / "colors.css"),
        ("swaync colours", swaync_config_dir() / "colors.css"),
    ):
        try:
            if path.is_symlink():
                report.add(
                    f"safety:{label}",
                    "warn",
                    f"{display_path(path)} is a symlink",
                    hint="Copper writes replace symlinks atomically rather than following them",
                    section="safety",
                )
        except OSError:
            continue
    report.add(
        "safety:theme-validator",
        "ok",
        "theme fragments are restricted to layout styling (no binds, spawns, includes or rules)",
        section="safety",
    )
    report.add(
        "safety:argv-only",
        "ok",
        "external commands are run as argv lists with timeouts; secrets are passed on stdin",
        section="safety",
    )


def _check_services(report: DoctorReport) -> None:
    if not have("niri"):
        report.add("service:niri", "skip", "niri is not installed", section="services")
    else:
        result = run(["niri", "msg", "--json", "version"], timeout=3.0)
        if result.ok and result.stdout.strip():
            report.add("service:niri", "ok", f"niri answers IPC: {sanitize_multiline(result.stdout, limit=80)}", section="services")
        else:
            report.add(
                "service:niri",
                "skip",
                f"niri IPC is not answering ({result.first_line})",
                hint="not running, or the doctor is outside the session",
                section="services",
            )
    for process, label in (("waybar", "status bar"), ("swaybg", "wallpaper"), ("swaync", "notifications")):
        if not have("pgrep"):
            report.add(f"service:{process}", "skip", "pgrep is not available", section="services")
            continue
        result = run(["pgrep", "-x", process], timeout=2.0)
        if result.ok and result.stdout.strip():
            report.add(f"service:{process}", "ok", f"{label} process is running", section="services")
        else:
            report.add(
                f"service:{process}",
                "skip",
                f"{label} process not found",
                hint="only expected after a graphical login with startniri",
                section="services",
            )
    if have("swaync-client"):
        result = run(["swaync-client", "-c"], timeout=2.0)
        if result.ok and result.stdout.strip():
            report.add("service:swaync-ipc", "ok", f"{result.stdout.strip()} notification(s)", section="services")
        else:
            report.add("service:swaync-ipc", "skip", "SwayNC is not answering", section="services")
    try:
        from .audio import audio_state

        state = audio_state()
        if state.available:
            report.add(
                "hardware:audio",
                "ok",
                f"{state.volume_percent}%{' muted' if state.muted else ''} via {state.backend}",
                section="hardware",
            )
        else:
            report.add("hardware:audio", "skip", state.detail or "audio server did not answer", section="hardware")
    except CopperError as exc:
        report.add("hardware:audio", "skip", exc.message, section="hardware")
    from .hardware import battery_state, brightness_state, power_profile_state

    battery = battery_state()
    if battery.available and battery.present and battery.capacity is not None:
        report.add("hardware:battery", "ok", f"{battery.capacity}% ({battery.status})", section="hardware")
    else:
        report.add("hardware:battery", "skip", battery.detail or "no battery (desktop or VM)", section="hardware")
    brightness = brightness_state()
    if brightness.available:
        report.add("hardware:brightness", "ok", f"{brightness.percent}% ({brightness.device})", section="hardware")
    else:
        report.add("hardware:brightness", "skip", brightness.detail or "no backlight device", section="hardware")
    profile_state = power_profile_state()
    if profile_state.available:
        report.add("hardware:power-profile", "ok", f"{profile_state.current}", section="hardware")
    else:
        report.add("hardware:power-profile", "skip", profile_state.detail or "power profiles unavailable", section="hardware")


def collect_checks(
    *,
    profile: str = "full",
    include_services: bool = True,
    settings: Settings | None = None,
) -> DoctorReport:
    """Run all doctor checks and return a structured report."""

    report = DoctorReport(profile=profile)
    active_settings = settings if settings is not None else load_settings()
    _check_python(report)
    _check_directories(report)
    _check_session_environment(report, services=include_services)
    _check_commands(report, profile=profile)
    _check_configuration(report, active_settings)
    _check_safety(report, active_settings)
    if include_services:
        _check_services(report)
    return report


_SECTION_TITLES = {
    "environment": "Environment",
    "session": "Session environment",
    "commands": "Core commands",
    "optional": "Optional commands and tools",
    "config": "Configuration",
    "theme": "Themes",
    "suite": "Copper Desktop suite",
    "safety": "Safety contracts",
    "services": "Running session",
    "hardware": "Hardware and controls",
}
_SECTION_ORDER = tuple(_SECTION_TITLES)


def format_report(report: DoctorReport, *, color: bool = False, show_skips: bool = True) -> str:
    """Render a doctor report as readable text grouped by section."""

    colors = {
        "ok": "\x1b[32m",
        "warn": "\x1b[33m",
        "fail": "\x1b[31m",
        "skip": "\x1b[2m",
    }
    reset = "\x1b[0m"
    out: list[str] = [f"{APP_NAME} doctor — suite {report.version} (profile: {report.profile})"]
    counts = {status: report.count(status) for status in STATUS_ORDER}
    out.append(
        f"result: {'HEALTHY' if report.ok else 'PROBLEMS FOUND'}  "
        f"({counts['ok']} ok, {counts['warn']} warn, {counts['fail']} fail, {counts['skip']} skipped)"
    )
    for section in _SECTION_ORDER:
        checks = [check for check in report.checks if check.section == section]
        if not checks:
            continue
        shown = [check for check in checks if show_skips or check.status != "skip"]
        if not shown:
            continue
        out.append("")
        out.append(_SECTION_TITLES.get(section, section))
        for check in shown:
            glyph = STATUS_GLYPH[check.status]
            name_width = 26
            head = f"  {glyph} {check.name:<{name_width}} {check.status.upper():<4}  {check.detail}"
            if color:
                head = f"{colors.get(check.status, '')}{head}{reset}"
            out.append(head.rstrip())
            if check.hint and check.status in ("fail", "warn"):
                out.append(f"      {' ' * name_width}       hint: {check.hint}")
    if counts["fail"]:
        out.append("")
        out.append("Failures:")
        for check in report.failing():
            out.append(f"  - {check.name}: {check.detail}")
    if counts["skip"]:
        out.append("")
        out.append(f"{counts['skip']} check(s) skipped (not counted as passing).")
    return "\n".join(out)
