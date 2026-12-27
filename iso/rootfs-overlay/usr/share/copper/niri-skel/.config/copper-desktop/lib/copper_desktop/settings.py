"""Validated, atomic preferences for Copper Desktop.

Preferences live in ``~/.config/copper-desktop/settings.json``.  Unlike the
theme and Waybar files, this is a single owned document, so a flat JSON object
with a schema is easier to validate and migrate than trying to edit a KDL or
CSS file in place.  Unknown keys are rejected rather than silently creating
typos that never have an effect.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable

from .core import (
    CopperError,
    atomic_write_text,
    ensure_dir,
    expand_home,
    parse_bool,
    read_json,
    suite_config_dir,
    valid_identifier,
)

SETTINGS_VERSION = 1
SETTINGS_FILE = "settings.json"

_HEX_RE = re.compile(r"^#[0-9A-Fa-f]{6}$")
_IFACE_RE = re.compile(r"^(?!\.)(?!\.\.)[A-Za-z0-9_.+-]{0,15}$")


@dataclass(frozen=True)
class Field:
    key: str
    kind: str
    default: Any
    description: str
    choices: tuple[str, ...] = ()
    minimum: int | None = None
    maximum: int | None = None
    max_length: int = 120

    def coerce(self, value: Any) -> Any:
        if self.kind == "bool":
            return parse_bool(value)
        if self.kind == "choice":
            candidate = str(value).strip().lower()
            if candidate not in self.choices:
                allowed = ", ".join(self.choices)
                raise CopperError(
                    f"{self.key} must be one of: {allowed} (got {value!r})",
                    code="invalid-choice",
                )
            return candidate
        if self.kind == "int":
            if isinstance(value, bool):
                raise CopperError(f"{self.key} expects an integer, got a boolean", code="invalid-int")
            try:
                number = int(str(value).strip())
            except (TypeError, ValueError) as exc:
                raise CopperError(f"{self.key} expects an integer, got {value!r}", code="invalid-int") from exc
            if self.minimum is not None and number < self.minimum:
                raise CopperError(
                    f"{self.key} must be at least {self.minimum} (got {number})",
                    code="out-of-range",
                )
            if self.maximum is not None and number > self.maximum:
                raise CopperError(
                    f"{self.key} must be at most {self.maximum} (got {number})",
                    code="out-of-range",
                )
            return number
        if self.kind == "color":
            candidate = str(value).strip()
            if not _HEX_RE.match(candidate):
                raise CopperError(f"{self.key} expects a #rrggbb colour (got {value!r})", code="invalid-color")
            return candidate.lower()
        if self.kind == "iface":
            candidate = str(value).strip()
            if not _IFACE_RE.match(candidate):
                raise CopperError(
                    f"{self.key} must be empty or a Linux interface name (1 to 15 letters, digits, . _ + -)",
                    code="invalid-interface",
                )
            return candidate
        if self.kind == "path":
            candidate = str(value).strip()
            if "\x00" in candidate or "\n" in candidate or "\r" in candidate:
                raise CopperError(f"{self.key} contains control characters", code="invalid-path")
            if len(candidate) > 260:
                raise CopperError(f"{self.key} is too long", code="invalid-path")
            return candidate
        if self.kind == "text":
            candidate = str(value).strip()
            if any(ord(ch) < 32 for ch in candidate):
                raise CopperError(f"{self.key} contains control characters", code="invalid-text")
            if len(candidate) > self.max_length:
                raise CopperError(
                    f"{self.key} is longer than {self.max_length} characters",
                    code="too-long",
                )
            return candidate
        raise CopperError(f"unknown field kind {self.kind!r}", code="schema-error")

    def as_dict(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "key": self.key,
            "type": self.kind,
            "default": self.default,
            "description": self.description,
        }
        if self.choices:
            payload["choices"] = list(self.choices)
        if self.minimum is not None:
            payload["minimum"] = self.minimum
        if self.maximum is not None:
            payload["maximum"] = self.maximum
        return payload


FIELDS: dict[str, Field] = {
    field.key: field
    for field in (
        Field("theme.id", "text", "tokyo-night", "Theme applied to Niri, Waybar and notifications", max_length=64),
        Field("theme.sync_waybar", "bool", True, "Rewrite Waybar colours when a theme is applied"),
        Field("theme.sync_swaync", "bool", True, "Rewrite SwayNC colours when a theme is applied"),
        Field("theme.notify", "bool", True, "Show a notification after a theme change"),
        Field("wallpaper.mode", "choice", "fill", "How swaybg scales the wallpaper", ("fill", "fit", "stretch", "center", "tile")),
        Field("wallpaper.path", "path", "", "Last wallpaper selected by Copper Desktop"),
        Field("panel.refresh_seconds", "int", 5, "Seconds between automatic panel status refreshes", minimum=1, maximum=60),
        Field("panel.compact", "bool", False, "Hide secondary details in the control panel"),
        Field("panel.show_hints", "bool", True, "Show the shortcut hint line in the control panel"),
        Field("panel.confirm_power", "bool", True, "Ask before power-off, reboot or logout in the panel"),
        Field("notifications.timeout_seconds", "int", 6, "Default popup timeout for Copper notifications", minimum=0, maximum=60),
        Field("notifications.notify_on_action", "bool", True, "Confirm hotkey actions with a notification"),
        Field("waybar.clock_24h", "bool", True, "Use a 24-hour clock in the Waybar clock module"),
        Field("waybar.show_seconds", "bool", False, "Include seconds in the Waybar clock tooltip"),
        Field("waybar.show_percent", "bool", True, "Show the percentage in the Waybar audio module"),
        Field("waybar.audio_step", "int", 5, "Volume percentage changed by each scroll step", minimum=1, maximum=25),
        Field("waybar.brightness_step", "int", 5, "Brightness percentage changed by each hotkey or panel step", minimum=1, maximum=25),
        Field("waybar.network_interface", "iface", "", "Optional interface name shown in the Waybar network tooltip"),
        Field("waybar.separator", "text", "  ·  ", "Separator between pieces of Waybar tooltip text", max_length=8),
        Field("screenshot.directory", "path", "~/Pictures/Screenshots", "Directory where screenshot actions are saved"),
        Field("clipboard.history_limit", "int", 100, "Maximum entries kept by cliphist", minimum=10, maximum=2000),
        Field("idle.auto_inhibit_media", "bool", True, "Inhibit idle while media is playing when supported"),
        Field("idle.default_minutes", "int", 30, "Default timed idle-inhibit duration for timed toggles", minimum=1, maximum=480),
        Field("behavior.start_with_waybar", "bool", True, "Hint for session tooling: launch Waybar with Niri"),
        Field("behavior.start_with_swaync", "bool", True, "Hint for session tooling: launch SwayNC with Niri"),
        Field("behavior.reload_swaync_css", "bool", True, "Ask a running SwayNC to reload CSS after theming"),
    )
}

SECTIONS = tuple(sorted({key.split(".", 1)[0] for key in FIELDS}))


def default_values() -> dict[str, Any]:
    return {key: field.default for key, field in FIELDS.items()}


def flatten_mapping(mapping: dict[str, Any], prefix: str = "") -> dict[str, Any]:
    flat: dict[str, Any] = {}
    for key, value in mapping.items():
        dotted = f"{prefix}.{key}" if prefix else str(key)
        if isinstance(value, dict):
            flat.update(flatten_mapping(value, dotted))
        else:
            flat[dotted] = value
    return flat


def unflatten_mapping(flat: dict[str, Any]) -> dict[str, Any]:
    nested: dict[str, Any] = {}
    for dotted, value in sorted(flat.items()):
        cursor = nested
        parts = dotted.split(".")
        for part in parts[:-1]:
            node = cursor.get(part)
            if not isinstance(node, dict):
                node = {}
                cursor[part] = node
            cursor = node
        cursor[parts[-1]] = value
    return nested


def _validate_path(path: Path) -> None:
    if path.is_symlink():
        parent = path.parent.resolve()
        target = path.resolve()
        if not str(target).startswith(str(parent) + "/") and target.parent != parent:
            raise CopperError(f"refusing to use symlinked settings file {path}", code="unsafe-path")


class Settings:
    """Mutable in-memory settings with atomic persistence."""

    def __init__(self, path: Path | None = None) -> None:
        if path is None:
            ensure_dir(suite_config_dir(), 0o700)
            path = suite_config_dir() / SETTINGS_FILE
        self.path = path
        self.values: dict[str, Any] = default_values()
        self.load_error: str | None = None
        self.load()

    def load(self) -> None:
        self.values = default_values()
        self.load_error = None
        if not self.path.exists():
            return
        payload = read_json(self.path, default=None)
        if not isinstance(payload, dict):
            self.load_error = "settings.json is not a JSON object; using defaults"
            return
        raw_values = payload.get("values") if isinstance(payload.get("values"), dict) else payload
        assert isinstance(raw_values, dict)
        flat = flatten_mapping(raw_values)
        rejected: list[str] = []
        for key, value in flat.items():
            field = FIELDS.get(key)
            if field is None:
                rejected.append(key)
                continue
            try:
                self.values[key] = field.coerce(value)
            except CopperError:
                rejected.append(key)
        if rejected:
            self.load_error = "ignored invalid setting(s): " + ", ".join(sorted(rejected))

    def save(self) -> Path:
        payload = {
            "version": SETTINGS_VERSION,
            "values": unflatten_mapping(self.values),
        }
        text = _dump_settings(payload)
        return atomic_write_text(self.path, text, mode=0o600)

    def get(self, key: str, default: Any = None) -> Any:
        if key not in FIELDS:
            if default is not None:
                return default
            raise CopperError(f"unknown setting {key!r}; try 'copper-hub settings list'", code="unknown-setting")
        return self.values.get(key, FIELDS[key].default)

    def set(self, key: str, value: Any) -> tuple[Any, Any]:
        field = FIELDS.get(key)
        if field is None:
            raise CopperError(f"unknown setting {key!r}; try 'copper-hub settings list'", code="unknown-setting")
        old = self.get(key)
        new = field.coerce(value)
        self.values[key] = new
        return old, new

    def reset(self, key: str | None = None) -> None:
        if key is None:
            self.values = default_values()
            return
        if key not in FIELDS:
            raise CopperError(f"unknown setting {key!r}", code="unknown-setting")
        self.values[key] = FIELDS[key].default

    def overrides(self) -> dict[str, Any]:
        return {key: value for key, value in self.values.items() if value != FIELDS[key].default}

    def flat(self) -> dict[str, Any]:
        return dict(self.values)

    def nested(self) -> dict[str, Any]:
        return unflatten_mapping(self.values)

    def section(self, prefix: str) -> dict[str, Any]:
        return {key: value for key, value in self.values.items() if key.startswith(prefix + ".")}

    def describe(self, prefix: str = "") -> list[dict[str, Any]]:
        described: list[dict[str, Any]] = []
        for key in sorted(FIELDS):
            if prefix and not key.startswith(prefix):
                continue
            item = FIELDS[key].as_dict()
            item["value"] = self.values[key]
            item["overridden"] = self.values[key] != FIELDS[key].default
            described.append(item)
        return described

    def screenshot_directory(self) -> Path:
        raw = str(self.get("screenshot.directory") or "~/Pictures/Screenshots")
        return expand_home(raw)

    def theme_id(self) -> str:
        value = str(self.get("theme.id") or "tokyo-night")
        return value if valid_identifier(value) else "tokyo-night"


def _dump_settings(payload: dict[str, Any]) -> str:
    import json

    return json.dumps(payload, indent=2, ensure_ascii=False) + "\n"


def load_settings() -> Settings:
    return Settings()


def coerce_for_cli(value: str, field: Field) -> Any:
    """Coerce a command-line string; choices stay case-insensitive."""

    if field.kind == "bool":
        return parse_bool(value)
    return field.coerce(value)


def settings_summary(settings: Settings) -> list[tuple[str, str, bool]]:
    """Return (key, printable value, overridden) rows for the panel."""

    rows: list[tuple[str, str, bool]] = []
    for key in sorted(FIELDS):
        value = settings.values[key]
        if isinstance(value, bool):
            shown = "yes" if value else "no"
        elif value == "":
            shown = "(unset)"
        else:
            shown = str(value)
        rows.append((key, shown, value != FIELDS[key].default))
    return rows


def effective_bool(settings: Settings, key: str) -> bool:
    return bool(settings.get(key))


def iter_section_keys(section: str) -> Iterable[str]:
    return (key for key in sorted(FIELDS) if key.startswith(section + "."))
