"""Niri/Waybar/SwayNC colour themes for Copper Desktop.

A theme is a small, deliberately restricted KDL fragment plus metadata in
``// @key value`` comment lines.  The fragment may only contain one top-level
``layout`` node and the visual sub-nodes niri documents for it.  That is not
cosmetic strictness: applying a theme copies the fragment into the user's
``config.kdl`` include tree, so it must be incapable of introducing binds,
spawns, includes, input configuration or window rules.  The validator here
checks the token stream rather than trusting the source directory.

Applying a theme is a set of atomic replacements:

* ``~/.config/niri/copper-theme.kdl`` -- the active KDL include;
* ``~/.config/waybar/colors.css`` -- GTK colour definitions used by the bar;
* ``~/.config/swaync/colors.css`` -- the same palette for notifications.

Existing user files outside those three generated documents are left alone,
except for an append-only include line when the user's niri config does not
yet include ``copper-theme.kdl``.  ``--no-wire`` keeps even that untouched.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable

from .core import (
    APP_NAME,
    CopperError,
    append_once,
    atomic_write_text,
    display_path,
    ensure_dir,
    have,
    read_text_bounded,
    run,
    suite_config_dir,
    suite_root,
    xdg_config_home,
)
from .settings import Settings, load_settings

DEFAULT_THEME = "tokyo-night"
MAX_THEME_BYTES = 32 * 1024
THEME_FILE = "copper-theme.kdl"
INCLUDE_STATEMENT = 'include "copper-theme.kdl"'

_HEX_RE = re.compile(r"^#[0-9a-fA-F]{6}$")
_META_RE = re.compile(r"^\s*//\s*@([a-z][a-z0-9_-]*)\s+(.+?)\s*$")
_SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9-]{1,47}$")
_COLOR_META = ("accent", "background", "foreground", "surface", "muted", "success", "warning", "danger")
_REQUIRED_META = ("id", "name", "description", "accent", "background", "foreground", "surface", "muted", "success", "warning", "danger")

# Tokens that may appear outside KDL quoted strings in a theme fragment.
_ALLOWED_WORDS = frozenset(
    {
        "layout",
        "background-color",
        "gaps",
        "focus-ring",
        "border",
        "shadow",
        "tab-indicator",
        "insert-hint",
        "struts",
        "left",
        "right",
        "top",
        "bottom",
        "width",
        "off",
        "on",
        "active-color",
        "inactive-color",
        "urgent-color",
        "active-gradient",
        "inactive-gradient",
        "from",
        "to",
        "angle",
        "relative-to",
        "in",
        "color",
        "softness",
        "spread",
        "offset",
        "x",
        "y",
        "draw-behind-window",
        "true",
        "false",
        "active-opacity",
        "inactive-opacity",
        "workspace-view",
        "srgb-linear",
        "srgb",
        "oklab",
        "oklch",
        "shorter",
        "longer",
        "increasing",
        "decreasing",
    }
)
_ALLOWED_TOP_LEVEL = frozenset({"layout"})
_ALLOWED_INSIDE = frozenset(
    {
        "layout",
        "background-color",
        "gaps",
        "focus-ring",
        "border",
        "shadow",
        "tab-indicator",
        "insert-hint",
        "struts",
        "left",
        "right",
        "top",
        "bottom",
        "width",
        "off",
        "on",
        "active-color",
        "inactive-color",
        "urgent-color",
        "active-gradient",
        "inactive-gradient",
        "from",
        "to",
        "angle",
        "relative-to",
        "in",
        "color",
        "softness",
        "spread",
        "offset",
        "x",
        "y",
        "draw-behind-window",
        "true",
        "false",
        "active-opacity",
        "inactive-opacity",
        "workspace-view",
        "srgb-linear",
        "srgb",
        "oklab",
        "oklch",
        "shorter",
        "longer",
        "increasing",
        "decreasing",
    }
)


class ThemeError(CopperError):
    """A theme file failed metadata or KDL-fragment validation."""


@dataclass(frozen=True)
class Theme:
    id: str
    name: str
    description: str
    accent: str
    background: str
    foreground: str
    surface: str
    muted: str
    success: str
    warning: str
    danger: str
    variant: str
    order: int
    source: str
    text: str

    def as_dict(self, *, include_text: bool = False) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "id": self.id,
            "name": self.name,
            "description": self.description,
            "variant": self.variant,
            "order": self.order,
            "source": self.source,
            "colors": {
                "accent": self.accent,
                "background": self.background,
                "foreground": self.foreground,
                "surface": self.surface,
                "muted": self.muted,
                "success": self.success,
                "warning": self.warning,
                "danger": self.danger,
            },
        }
        if include_text:
            payload["kdl"] = self.text
        return payload

    def gtk_roles(self) -> dict[str, str]:
        return {
            "copper_accent": self.accent,
            "copper_bg": self.background,
            "copper_fg": self.foreground,
            "copper_surface": self.surface,
            "copper_muted": self.muted,
            "copper_success": self.success,
            "copper_warning": self.warning,
            "copper_danger": self.danger,
            "copper_urgent": self.danger,
            "copper_border": self.muted,
        }


def niri_config_dir() -> Path:
    return xdg_config_home() / "niri"


def waybar_config_dir() -> Path:
    return xdg_config_home() / "waybar"


def swaync_config_dir() -> Path:
    return xdg_config_home() / "swaync"


def active_theme_path() -> Path:
    return niri_config_dir() / THEME_FILE


def user_theme_dir() -> Path:
    return suite_config_dir() / "themes"


def shipped_theme_dir() -> Path:
    return suite_root() / "themes"


def _strip_comments(text: str) -> str:
    """Remove KDL // comments while respecting quoted strings."""

    out: list[str] = []
    index = 0
    in_string = False
    length = len(text)
    while index < length:
        ch = text[index]
        if in_string:
            out.append(ch)
            if ch == "\\" and index + 1 < length:
                out.append(text[index + 1])
                index += 2
                continue
            if ch == '"':
                in_string = False
            index += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            index += 1
            continue
        if ch == "/" and index + 1 < length:
            nxt = text[index + 1]
            if nxt == "/":
                while index < length and text[index] != "\n":
                    index += 1
                out.append("\n")
                continue
            if nxt == "-":
                raise ThemeError("slashdash ('/-') is not allowed in a theme fragment")
        out.append(ch)
        index += 1
    if in_string:
        raise ThemeError("unterminated string in theme fragment")
    return "".join(out)


def _split_kdl_tokens(text: str) -> list[tuple[str, str]]:
    """Tokenise a theme fragment into (kind, value) pairs.

    Accepted kinds are ``word``, ``number``, ``string``, ``{``, ``}``, ``;``
    and ``=``.  Any other character outside a quoted string is a hard error;
    this is intentionally narrower than KDL so no unexpected node syntax can
    slip past the allowlist.
    """

    tokens: list[tuple[str, str]] = []
    index = 0
    length = len(text)
    while index < length:
        ch = text[index]
        if ch.isspace():
            index += 1
            continue
        if ch == "{":
            tokens.append(("{", ch))
            index += 1
            continue
        if ch == "}":
            tokens.append(("}", ch))
            index += 1
            continue
        if ch == ";":
            tokens.append((";", ch))
            index += 1
            continue
        if ch == "=":
            tokens.append(("=", ch))
            index += 1
            continue
        if ch == '"':
            index += 1
            buf: list[str] = []
            closed = False
            while index < length:
                current = text[index]
                if current == "\\":
                    if index + 1 >= length:
                        raise ThemeError("dangling escape in theme string")
                    nxt = text[index + 1]
                    if nxt not in ('"', "\\", "n", "r", "t"):
                        raise ThemeError(f"unsupported escape \\{nxt} in theme string")
                    buf.append(nxt)
                    index += 2
                    continue
                if current == '"':
                    closed = True
                    index += 1
                    break
                if current in "\r\n":
                    raise ThemeError("newline inside a theme string")
                if ord(current) < 32:
                    raise ThemeError("control character inside a theme string")
                buf.append(current)
                index += 1
            if not closed:
                raise ThemeError("unterminated string in theme fragment")
            tokens.append(("string", "".join(buf)))
            continue
        if ch.isalpha() or ch == "_":
            start = index
            index += 1
            while index < length and (text[index].isalnum() or text[index] in "_-"):
                index += 1
            tokens.append(("word", text[start:index]))
            continue
        if ch.isdigit() or (ch == "-" and index + 1 < length and text[index + 1].isdigit()):
            start = index
            index += 1
            seen_dot = False
            while index < length and (text[index].isdigit() or (text[index] == "." and not seen_dot)):
                if text[index] == ".":
                    seen_dot = True
                index += 1
            tokens.append(("number", text[start:index]))
            continue
        raise ThemeError(f"unexpected character {ch!r} in theme KDL")
    return tokens


def validate_theme_fragment(text: str) -> None:
    """Prove a theme fragment cannot alter anything except ``layout`` styling."""

    if not text or not text.strip():
        raise ThemeError("theme fragment is empty")
    if len(text.encode("utf-8")) > MAX_THEME_BYTES:
        raise ThemeError(f"theme fragment exceeds {MAX_THEME_BYTES} bytes")
    if "\x00" in text:
        raise ThemeError("NUL byte in theme fragment")
    stripped = _strip_comments(text)
    tokens = _split_kdl_tokens(stripped)
    if len(tokens) < 4:
        raise ThemeError("theme fragment is too short to contain a layout block")

    depth = 0
    seen_top = False
    top_closed = False
    index = 0
    while index < len(tokens):
        kind, value = tokens[index]
        if depth == 0:
            if top_closed:
                if kind == ";":
                    index += 1
                    continue
                raise ThemeError("only one top-level layout block is allowed in a theme")
            if not seen_top:
                if kind != "word" or value not in _ALLOWED_TOP_LEVEL:
                    raise ThemeError(
                        f"theme fragments may only start with a layout block (got {value!r})"
                    )
                seen_top = True
                index += 1
                continue
            if kind == "{":
                depth = 1
                index += 1
                continue
            raise ThemeError("expected '{' after the top-level layout node")
        if kind == "{":
            depth += 1
            if depth > 6:
                raise ThemeError("theme layout nesting is too deep")
            index += 1
            continue
        if kind == "}":
            depth -= 1
            if depth == 0:
                top_closed = True
            index += 1
            continue
        if kind == "word":
            if value not in _ALLOWED_INSIDE:
                raise ThemeError(f"token {value!r} is not allowed inside a theme layout")
            index += 1
            continue
        if kind in ("number", "string", ";", "="):
            index += 1
            continue
        raise ThemeError(f"unexpected token {value!r} in theme layout")

    if not seen_top or not top_closed or depth != 0:
        raise ThemeError("theme layout block is not balanced")
    if "focus-ring" not in stripped and "border" not in stripped:
        raise ThemeError("theme layout must style a focus-ring or border")


def parse_theme_text(text: str, *, source: str = "theme") -> Theme:
    """Parse metadata and validate one theme document."""

    if not text or not text.strip():
        raise ThemeError(f"{source}: theme file is empty")
    if len(text.encode("utf-8")) > MAX_THEME_BYTES:
        raise ThemeError(f"{source}: theme file exceeds {MAX_THEME_BYTES} bytes")

    meta: dict[str, str] = {}
    for raw_line in text.splitlines():
        match = _META_RE.match(raw_line)
        if not match:
            continue
        key = match.group(1).replace("-", "_")
        value = match.group(2).strip()
        if key in meta:
            raise ThemeError(f"{source}: duplicate metadata key @{match.group(1)}")
        meta[key] = value

    missing = [key for key in _REQUIRED_META if not meta.get(key)]
    if missing:
        raise ThemeError(f"{source}: missing required metadata: {', '.join(missing)}")

    theme_id = meta["id"].strip()
    if not _SLUG_RE.match(theme_id):
        raise ThemeError(f"{source}: invalid theme id {theme_id!r} (lowercase slug required)")

    name = meta["name"].strip()
    description = meta["description"].strip()
    if len(name) > 64 or len(description) > 240:
        raise ThemeError(f"{source}: theme name or description is too long")

    colors: dict[str, str] = {}
    for key in _COLOR_META:
        value = meta[key].strip()
        if not _HEX_RE.match(value):
            raise ThemeError(f"{source}: @{key} must be a #rrggbb colour (got {value!r})")
        colors[key] = value.lower()

    variant = meta.get("variant", "dark").strip().lower()
    if variant not in ("dark", "light"):
        raise ThemeError(f"{source}: @variant must be dark or light (got {variant!r})")
    order_raw = meta.get("order", "100").strip()
    try:
        order = int(order_raw)
    except ValueError as exc:
        raise ThemeError(f"{source}: @order must be an integer (got {order_raw!r})") from exc

    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    if not normalized.endswith("\n"):
        normalized += "\n"
    validate_theme_fragment(normalized)
    return Theme(
        id=theme_id,
        name=name,
        description=description,
        accent=colors["accent"],
        background=colors["background"],
        foreground=colors["foreground"],
        surface=colors["surface"],
        muted=colors["muted"],
        success=colors["success"],
        warning=colors["warning"],
        danger=colors["danger"],
        variant=variant,
        order=order,
        source=source,
        text=normalized,
    )


def parse_theme_file(path: Path) -> Theme:
    try:
        text = read_text_bounded(path, max_bytes=MAX_THEME_BYTES)
    except CopperError as exc:
        raise ThemeError(f"{path}: {exc.message}") from exc
    return parse_theme_text(text, source=str(path))


def discover_themes(*, strict: bool = False) -> tuple[dict[str, Theme], list[str]]:
    """Return available themes and warnings for unreadable user files.

    Shipped themes are loaded first, then user themes in
    ``~/.config/copper-desktop/themes`` override them by id.  When ``strict`` is
    true a broken shipped theme is fatal; broken user files are always
    reported as warnings and skipped so one typo cannot hide every theme.
    """

    themes: dict[str, Theme] = {}
    warnings: list[str] = []
    for directory, origin in ((shipped_theme_dir(), "shipped"), (user_theme_dir(), "user")):
        if not directory.is_dir():
            continue
        try:
            paths = sorted(directory.glob("*.kdl"), key=lambda item: item.name.lower())
        except OSError as exc:
            warnings.append(f"cannot list {directory}: {exc}")
            continue
        for path in paths:
            try:
                theme = parse_theme_file(path)
            except ThemeError as exc:
                message = f"theme {path.name} in {directory}: {exc.message}"
                if origin == "shipped" and strict:
                    raise ThemeError(message) from exc
                warnings.append(message)
                continue
            if origin == "user":
                theme = Theme(**{**theme.__dict__, "source": f"user:{path.name}"})
            themes[theme.id] = theme
    return themes, warnings


def sorted_themes(themes: dict[str, Theme] | None = None) -> list[Theme]:
    available = themes if themes is not None else discover_themes()[0]
    return sorted(available.values(), key=lambda item: (item.order, item.name.lower(), item.id))


def get_theme(theme_id: str) -> Theme:
    themes, warnings = discover_themes()
    theme = themes.get(theme_id.strip().lower())
    if theme is None:
        known = ", ".join(item.id for item in sorted_themes(themes)) or "(none)"
        hint = f"; warnings: {'; '.join(warnings)}" if warnings else ""
        raise ThemeError(f"unknown theme {theme_id!r}; available: {known}{hint}", code="unknown-theme")
    return theme


def current_theme_id(settings: Settings | None = None) -> str:
    path = active_theme_path()
    if path.is_file():
        try:
            active = parse_theme_file(path)
        except ThemeError:
            active = None
        if active is not None:
            themes, _ = discover_themes()
            if active.id in themes:
                return active.id
    if settings is not None:
        candidate = settings.theme_id()
        themes, _ = discover_themes()
        if candidate in themes:
            return candidate
    themes, _ = discover_themes()
    if DEFAULT_THEME in themes:
        return DEFAULT_THEME
    ordered = sorted_themes(themes)
    return ordered[0].id if ordered else DEFAULT_THEME


def config_includes_theme(path: Path | None = None) -> bool:
    target = path or (niri_config_dir() / "config.kdl")
    try:
        text = target.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    try:
        stripped = _strip_comments(text)
    except ThemeError:
        stripped = text
    pattern = re.compile(r'(?m)^\s*include\s+"(?:\./)?copper-theme\.kdl"\s*;?\s*$')
    return bool(pattern.search(stripped))


def wire_theme_include(path: Path | None = None) -> bool:
    """Append the theme include to a user's niri config when absent."""

    target = path or (niri_config_dir() / "config.kdl")
    if not target.is_file():
        return False
    if target.is_symlink():
        # Rewriting a symlink would replace it with a regular file.  Leave it
        # alone and let the caller explain that the include is missing.
        return False
    addition = (
        "\n// Copper Desktop: colour theme layer (added by copper-hub theme)\n"
        f"{INCLUDE_STATEMENT}\n"
    )
    try:
        return append_once(target, INCLUDE_STATEMENT, addition, mode=0o644)
    except CopperError:
        return False


def render_gtk_colors(theme: Theme, *, target: str = "generic") -> str:
    lines = [
        f"/* Generated by Copper Desktop from theme {theme.id} -- do not edit.",
        " * Change the theme with: copper-hub theme apply <id>",
        " */",
    ]
    for role, value in theme.gtk_roles().items():
        lines.append(f"@define-color {role} {value};")
    lines.append("")
    return "\n".join(lines)


def _write_color_file(path: Path, theme: Theme, target: str) -> str | None:
    try:
        ensure_dir(path.parent, 0o755)
        atomic_write_text(path, render_gtk_colors(theme, target=target), mode=0o644)
        return None
    except CopperError as exc:
        return exc.message


def _reload_desktops(settings: Settings, result: dict[str, Any]) -> None:
    if have("pkill"):
        code = run(["pkill", "-SIGUSR2", "-x", "waybar"], timeout=2.0)
        result["waybar_reloaded"] = code.ok
    if settings.get("behavior.reload_swaync_css") and have("swaync-client"):
        code = run(["swaync-client", "-rs"], timeout=2.0)
        if not code.ok and not code.missing:
            result["warnings"].append("swaync-client could not reload CSS")


def apply_theme(
    theme_id: str,
    *,
    settings: Settings | None = None,
    wire: bool = True,
    sync_waybar: bool | None = None,
    sync_swaync: bool | None = None,
    notify_user: bool | None = None,
    reload: bool = True,
) -> dict[str, Any]:
    """Atomically apply ``theme_id`` to the session's generated theme files."""

    theme = get_theme(theme_id)
    owned_settings = settings is None
    active_settings = settings if settings is not None else load_settings()
    warnings: list[str] = []

    active_path = active_theme_path()
    try:
        ensure_dir(active_path.parent, 0o755)
        atomic_write_text(active_path, theme.text, mode=0o644)
    except CopperError as exc:
        raise ThemeError(f"could not write {display_path(active_path)}: {exc.message}") from exc

    include_present = config_includes_theme()
    wired_now = False
    if not include_present and wire:
        wired_now = wire_theme_include()
        include_present = config_includes_theme()
    if not include_present:
        warnings.append(
            f"{display_path(niri_config_dir() / 'config.kdl')} does not include "
            f'"{THEME_FILE}"; run copper-hub theme wire'
        )

    do_waybar = bool(active_settings.get("theme.sync_waybar")) if sync_waybar is None else bool(sync_waybar)
    do_swaync = bool(active_settings.get("theme.sync_swaync")) if sync_swaync is None else bool(sync_swaync)
    waybar_written = False
    swaync_written = False
    if do_waybar:
        failure = _write_color_file(waybar_config_dir() / "colors.css", theme, "waybar")
        if failure:
            warnings.append(f"Waybar colours: {failure}")
        else:
            waybar_written = True
    if do_swaync:
        failure = _write_color_file(swaync_config_dir() / "colors.css", theme, "swaync")
        if failure:
            warnings.append(f"SwayNC colours: {failure}")
        else:
            swaync_written = True

    old_id = active_settings.get("theme.id")
    if old_id != theme.id:
        active_settings.set("theme.id", theme.id)
    if owned_settings or old_id != theme.id:
        try:
            active_settings.save()
        except CopperError as exc:
            warnings.append(f"could not save settings: {exc.message}")

    result: dict[str, Any] = {
        "theme": theme.as_dict(),
        "active_file": str(active_path),
        "include_present": include_present,
        "wired_now": wired_now,
        "waybar_colors": waybar_written,
        "swaync_colors": swaync_written,
        "warnings": warnings,
    }
    if reload:
        _reload_desktops(active_settings, result)

    should_notify = bool(active_settings.get("theme.notify")) if notify_user is None else bool(notify_user)
    if should_notify:
        from .core import notify

        notify(f"Theme: {theme.name}", theme.description, icon="applications-graphics")
    return result


def cycle_theme(
    step: int = 1,
    *,
    settings: Settings | None = None,
    wire: bool = True,
    notify_user: bool | None = None,
) -> dict[str, Any]:
    """Apply the next (or previous) theme in display order."""

    active_settings = settings if settings is not None else load_settings()
    themes, warnings = discover_themes()
    ordered = sorted_themes(themes)
    if not ordered:
        detail = f" ({'; '.join(warnings)})" if warnings else ""
        raise ThemeError(f"no themes are available{detail}", code="no-themes")
    current = current_theme_id(active_settings)
    ids = [item.id for item in ordered]
    try:
        index = ids.index(current)
    except ValueError:
        index = 0
    delta = 1 if int(step) >= 0 else -1
    target = ordered[(index + delta) % len(ordered)]
    result = apply_theme(
        target.id,
        settings=active_settings,
        wire=wire,
        notify_user=notify_user,
    )
    result["previous"] = current
    if warnings:
        result["warnings"] = warnings + result.get("warnings", [])
    return result


def theme_preview_lines(theme: Theme) -> list[str]:
    return [
        f"{theme.name} ({theme.id})",
        f"  {theme.description}",
        f"  accent {theme.accent}  background {theme.background}  foreground {theme.foreground}",
        f"  surface {theme.surface}  muted {theme.muted}",
        f"  success {theme.success}  warning {theme.warning}  danger {theme.danger}",
    ]


def hex_to_rgb(value: str) -> tuple[int, int, int]:
    clean = value.strip().lstrip("#")
    if len(clean) != 6 or any(ch not in "0123456789abcdefABCDEF" for ch in clean):
        raise ThemeError(f"invalid colour {value!r}")
    return int(clean[0:2], 16), int(clean[2:4], 16), int(clean[4:6], 16)


def _linear_channel(channel: int) -> float:
    value = channel / 255.0
    if value <= 0.03928:
        return value / 12.92
    return ((value + 0.055) / 1.055) ** 2.4


def relative_luminance(color: str) -> float:
    red, green, blue = hex_to_rgb(color)
    return 0.2126 * _linear_channel(red) + 0.7152 * _linear_channel(green) + 0.0722 * _linear_channel(blue)


def contrast_ratio(first: str, second: str) -> float:
    light = max(relative_luminance(first), relative_luminance(second))
    dark = min(relative_luminance(first), relative_luminance(second))
    return (light + 0.05) / (dark + 0.05)


def theme_accessibility(theme: Theme) -> dict[str, Any]:
    """Report contrast ratios a theme author (or doctor) can act on."""

    body = round(contrast_ratio(theme.foreground, theme.background), 2)
    accent = round(contrast_ratio(theme.accent, theme.background), 2)
    muted = round(contrast_ratio(theme.muted, theme.surface), 2)
    problems: list[str] = []
    if body < 4.5:
        problems.append(f"foreground/background contrast {body}:1 is below 4.5:1")
    if accent < 3.0:
        problems.append(f"accent/background contrast {accent}:1 is below 3:1")
    if muted < 3.0:
        problems.append(f"muted/surface contrast {muted}:1 is below 3:1")
    return {
        "theme": theme.id,
        "foreground_background": body,
        "accent_background": accent,
        "muted_surface": muted,
        "passes_aa_body": body >= 4.5,
        "problems": problems,
    }


def verify_shipped_themes() -> dict[str, Any]:
    """Strictly validate every shipped theme and return a report."""

    directory = shipped_theme_dir()
    if not directory.is_dir():
        raise ThemeError(f"shipped theme directory is missing: {directory}")
    paths = sorted(directory.glob("*.kdl"))
    if not paths:
        raise ThemeError(f"shipped theme directory has no .kdl files: {directory}")
    ids: list[str] = []
    errors: list[str] = []
    for path in paths:
        try:
            theme = parse_theme_file(path)
        except ThemeError as exc:
            errors.append(str(exc))
            continue
        if path.stem != theme.id:
            errors.append(f"{path.name}: file name does not match @id {theme.id!r}")
        ids.append(theme.id)
    duplicates = sorted({item for item in ids if ids.count(item) > 1})
    if duplicates:
        errors.append("duplicate theme id(s): " + ", ".join(duplicates))
    if DEFAULT_THEME not in ids:
        errors.append(f"default theme {DEFAULT_THEME!r} is missing")
    if errors:
        raise ThemeError("; ".join(errors))
    return {"themes": ids, "count": len(ids)}


def format_theme_list(themes: Iterable[Theme], current: str | None = None) -> str:
    rows: list[str] = []
    for theme in themes:
        marker = "*" if theme.id == current else " "
        rows.append(
            f"{marker} {theme.id:<18} {theme.name:<22} {theme.accent}  {theme.description}"
        )
    return "\n".join(rows)
