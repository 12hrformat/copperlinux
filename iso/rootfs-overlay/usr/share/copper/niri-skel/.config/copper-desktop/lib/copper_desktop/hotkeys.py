"""Hotkey reading, categorising and cheat-sheet rendering for Niri.

Niri's configuration already is the single source of truth for what a key
does: the cheatsheet should never drift into documenting a bind that was
removed, or forget one that was added.  This module therefore reads the user's
``config.kdl`` (plus any top-level ``binds`` blocks in files it includes),
extracts the binds with a small purpose-built KDL reader, attaches readable
descriptions and renders grouped or searchable cheat sheets.

The reader understands just enough KDL for binds: comments (``//`` and nested
``/* ... */``), quoted and raw strings, node arguments, ``key=value``
properties, child blocks and semicolon/newline termination.  It is not a
general KDL implementation and does not execute or validate anything; niri
itself remains the validator of the live config.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable

from .core import (
    CopperError,
    display_width,
    pad,
    read_text_bounded,
    sanitize_multiline,
    truncate,
    xdg_config_home,
)

MAX_CONFIG_BYTES = 512 * 1024
MAX_BINDS = 500
MAX_INCLUDE_DEPTH = 4


class HotkeyError(CopperError):
    """The configuration could not be read as binds."""


@dataclass(frozen=True)
class Token:
    kind: str
    value: str
    line: int


@dataclass(frozen=True)
class Bind:
    chord: str
    actions: tuple[str, ...]
    properties: tuple[tuple[str, str], ...] = ()
    source: str = ""
    raw_action: str = ""

    def prop(self, name: str, default: str = "") -> str:
        for key, value in self.properties:
            if key == name:
                return value
        return default

    @property
    def primary_action(self) -> str:
        return self.actions[0] if self.actions else ""

    @property
    def command(self) -> str:
        return self.principal_action_name(self.primary_action)

    @property
    def category(self) -> str:
        return categorise_bind(self)

    @property
    def description(self) -> str:
        return describe_bind(self)

    def as_dict(self) -> dict[str, Any]:
        return {
            "chord": self.chord,
            "actions": list(self.actions),
            "properties": dict(self.properties),
            "source": self.source,
            "category": self.category,
            "description": self.description,
        }

    @staticmethod
    def principal_action_name(action: str) -> str:
        text = action.strip()
        if not text:
            return ""
        return text.split(None, 1)[0].lstrip("{}").strip('"')


# ---------------------------------------------------------------------------
# Lexer / mini KDL reader
# ---------------------------------------------------------------------------


def _tokenize(text: str) -> list[Token]:
    tokens: list[Token] = []
    index = 0
    line = 1
    length = len(text)
    while index < length:
        ch = text[index]
        if ch == "\n":
            tokens.append(Token("newline", "\n", line))
            line += 1
            index += 1
            continue
        if ch in " \t\r\f\v":
            index += 1
            continue
        if ch == "/" and index + 1 < length and text[index + 1] == "/":
            while index < length and text[index] != "\n":
                index += 1
            continue
        if ch == "/" and index + 1 < length and text[index + 1] == "*":
            depth = 1
            index += 2
            while index < length and depth > 0:
                if text[index] == "\n":
                    line += 1
                    index += 1
                elif text[index] == "/" and index + 1 < length and text[index + 1] == "*":
                    depth += 1
                    index += 2
                elif text[index] == "*" and index + 1 < length and text[index + 1] == "/":
                    depth -= 1
                    index += 2
                else:
                    index += 1
            if depth > 0:
                raise HotkeyError(f"unterminated block comment near line {line}")
            continue
        if ch == "{":
            tokens.append(Token("lbrace", "{", line))
            index += 1
            continue
        if ch == "}":
            tokens.append(Token("rbrace", "}", line))
            index += 1
            continue
        if ch == ";":
            tokens.append(Token("semi", ";", line))
            index += 1
            continue
        if ch == "=":
            tokens.append(Token("equals", "=", line))
            index += 1
            continue
        if ch == '"':
            start_line = line
            index += 1
            buf: list[str] = []
            closed = False
            while index < length:
                current = text[index]
                if current == "\\":
                    if index + 1 >= length:
                        break
                    nxt = text[index + 1]
                    mapping = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "/": "/"}
                    buf.append(mapping.get(nxt, nxt))
                    index += 2
                    continue
                if current == '"':
                    closed = True
                    index += 1
                    break
                if current == "\n":
                    line += 1
                buf.append(current)
                index += 1
            if not closed:
                raise HotkeyError(f"unterminated string starting on line {start_line}")
            tokens.append(Token("string", "".join(buf), start_line))
            continue
        # Raw string r"..." / r#"..."# (KDL raw strings).
        if ch == "r" and index + 1 < length and text[index + 1] in ('"', "#"):
            probe = index + 1
            hashes = 0
            while probe < length and text[probe] == "#":
                hashes += 1
                probe += 1
            if probe < length and text[probe] == '"':
                start_line = line
                probe += 1
                closing = '"' + "#" * hashes
                end = text.find(closing, probe)
                if end < 0:
                    raise HotkeyError(f"unterminated raw string starting on line {start_line}")
                value = text[probe:end]
                line += value.count("\n")
                tokens.append(Token("string", value, start_line))
                index = end + len(closing)
                continue
        # Plain word: everything up to whitespace or structural punctuation.
        start = index
        while index < length:
            current = text[index]
            if current in ' \t\r\n\f\v{};="':
                break
            if current == "/" and index + 1 < length and text[index + 1] in "/*":
                break
            index += 1
        if index == start:
            # Unknown punctuation (parentheses, brackets, commas): keep as word
            # so chord names with unusual characters survive.
            index += 1
        tokens.append(Token("word", text[start:index], line))
    tokens.append(Token("eof", "", line))
    return tokens


@dataclass
class _Node:
    name: str
    args: list[str] = field(default_factory=list)
    properties: dict[str, str] = field(default_factory=dict)
    children: list["_Node"] = field(default_factory=list)
    line: int = 0


class _Parser:
    def __init__(self, tokens: list[Token]) -> None:
        self.tokens = tokens
        self.index = 0

    def peek(self) -> Token:
        return self.tokens[self.index]

    def take(self) -> Token:
        token = self.tokens[self.index]
        if token.kind != "eof":
            self.index += 1
        return token

    def skip_separators(self) -> None:
        while self.peek().kind in ("newline", "semi"):
            self.take()

    def parse_nodes(self, *, top_level: bool = True, depth: int = 0) -> list[_Node]:
        nodes: list[_Node] = []
        while True:
            self.skip_separators()
            token = self.peek()
            if token.kind == "eof":
                if not top_level:
                    raise HotkeyError(f"missing closing brace before end of config (opened near line {token.line})")
                return nodes
            if token.kind == "rbrace":
                if top_level:
                    # Stray closing brace: skip it rather than guessing.
                    self.take()
                    continue
                self.take()
                return nodes
            if token.kind == "lbrace":
                # Anonymous block (should not occur in binds); skip it.
                self.take()
                self.parse_nodes(top_level=False, depth=depth + 1)
                continue
            node = self.parse_node(depth=depth)
            if node is not None:
                nodes.append(node)

    def parse_node(self, *, depth: int) -> _Node | None:
        token = self.take()
        if token.kind not in ("word", "string"):
            # Unknown token at node position: discard to guarantee progress.
            return None
        node = _Node(name=token.value, line=token.line)
        while True:
            current = self.peek()
            if current.kind in ("eof", "newline", "semi", "rbrace"):
                if current.kind in ("newline", "semi"):
                    self.take()
                return node
            if current.kind == "lbrace":
                self.take()
                node.children = self.parse_nodes(top_level=False, depth=depth + 1)
                return node
            if current.kind == "equals":
                # A dangling property value without a key: skip the `=` and
                # treat the next token as an argument.
                self.take()
                continue
            if current.kind in ("word", "string"):
                value_token = self.take()
                if self.peek().kind == "equals":
                    self.take()
                    value = self.take()
                    node.properties[value_token.value] = value.value
                else:
                    node.args.append(value_token.value)
                continue
            # Any other structural token ends the node's argument list.
            return node


def parse_config_binds(text: str, *, source: str = "config.kdl") -> list[Bind]:
    """Extract every bind from the top-level ``binds`` block(s) of a config."""

    if not isinstance(text, str):
        raise HotkeyError("config text must be a string")
    if len(text.encode("utf-8", "replace")) > MAX_CONFIG_BYTES:
        raise HotkeyError("config file is larger than 512 KiB")
    tokens = _tokenize(text)
    nodes = _Parser(tokens).parse_nodes(top_level=True)
    binds: list[Bind] = []
    for node in nodes:
        if node.name != "binds":
            continue
        for child in node.children:
            chord = sanitize_multiline(child.name, limit=80)
            if not chord or chord.startswith("//"):
                continue
            actions: list[str] = []
            for action in child.children:
                rendered = _format_action(action)
                if rendered:
                    actions.append(rendered)
            if not actions:
                # A bind with an empty body is not useful in a cheat sheet.
                continue
            binds.append(
                Bind(
                    chord=chord,
                    actions=tuple(actions),
                    properties=tuple((str(key), str(value)) for key, value in child.properties.items()),
                    source=source,
                    raw_action="; ".join(actions),
                )
            )
            if len(binds) >= MAX_BINDS:
                return binds
    return binds


def _format_action(node: _Node) -> str:
    parts = [node.name]
    for arg in node.args:
        if any(ch.isspace() or ch in '"{};' for ch in arg):
            escaped = arg.replace("\\", "\\\\").replace('"', '\\"')
            parts.append(f'"{escaped}"')
        else:
            parts.append(arg)
    for key, value in sorted(node.properties.items()):
        parts.append(f"{key}={value}")
    return " ".join(parts).strip()


def _resolve_includes(config_path: Path, text: str) -> list[Path]:
    """Find top-level ``include "file"`` paths relative to the config dir."""

    includes: list[Path] = []
    pattern = re.compile(r'(?m)^\s*include\s+(?:r#")?"([^"]+)"(?:\)?"#)?\s*;?\s*$')
    for match in pattern.finditer(text):
        raw = match.group(1).strip()
        if not raw or raw.startswith("//"):
            continue
        candidate = Path(raw)
        if not candidate.is_absolute():
            candidate = config_path.parent / candidate
        try:
            resolved = candidate.resolve()
        except OSError:
            continue
        # A theme include is layout-only by design and never carries binds;
        # reading it would be harmless but resolving arbitrary includes keeps
        # the cheat sheet honest if a user adds their own binds file.
        includes.append(resolved)
    return includes


def config_paths(config_path: Path | None = None) -> list[Path]:
    """Return the main niri config and top-level includes that exist."""

    main = config_path or (xdg_config_home() / "niri" / "config.kdl")
    paths: list[Path] = [main]
    try:
        text = read_text_bounded(main, max_bytes=MAX_CONFIG_BYTES)
    except CopperError:
        return paths
    seen = {main.resolve() if main.exists() else main}
    queue = _resolve_includes(main, text)
    depth = 0
    while queue and depth < MAX_INCLUDE_DEPTH:
        depth += 1
        next_queue: list[Path] = []
        for candidate in queue:
            try:
                key = candidate.resolve()
            except OSError:
                continue
            if key in seen:
                continue
            seen.add(key)
            if not key.is_file():
                continue
            paths.append(key)
            try:
                included_text = read_text_bounded(key, max_bytes=MAX_CONFIG_BYTES)
            except CopperError:
                continue
            next_queue.extend(_resolve_includes(key, included_text))
        queue = next_queue
    return paths


def load_binds(config_path: Path | None = None) -> tuple[list[Bind], list[str]]:
    """Read binds from the user's config; return (binds, warnings)."""

    binds: list[Bind] = []
    warnings: list[str] = []
    for path in config_paths(config_path):
        try:
            text = read_text_bounded(path, max_bytes=MAX_CONFIG_BYTES)
        except CopperError as exc:
            if path == (config_path or (xdg_config_home() / "niri" / "config.kdl")):
                warnings.append(f"cannot read {path}: {exc.message}")
            continue
        try:
            found = parse_config_binds(text, source=path.name)
        except HotkeyError as exc:
            warnings.append(f"{path.name}: {exc.message}")
            continue
        binds.extend(found)
    # A later bind with the same chord overrides the earlier one in niri;
    # reflect that by keeping the last occurrence but retaining its position.
    deduped: dict[str, Bind] = {}
    order: list[str] = []
    for bind in binds:
        if bind.chord not in deduped:
            order.append(bind.chord)
        deduped[bind.chord] = bind
    return [deduped[chord] for chord in order], warnings


# ---------------------------------------------------------------------------
# Descriptions and categories
# ---------------------------------------------------------------------------

CATEGORY_ORDER = (
    "Launch",
    "Windows",
    "Columns",
    "Workspaces",
    "Monitors",
    "Media & Audio",
    "Capture",
    "Copper Desktop",
    "System",
    "Other",
)

ACTION_DESCRIPTIONS: dict[str, str] = {
    "spawn": "Launch an application",
    "spawn-sh": "Run a shell command",
    "close-window": "Close the focused window",
    "quit": "Exit the Niri session",
    "toggle-overview": "Toggle the workspace overview",
    "toggle-window-floating": "Toggle floating mode for the window",
    "switch-focus-between-floating-and-tiling": "Move focus between floating and tiled windows",
    "toggle-column-tabbed-display": "Switch the column between tabbed and normal display",
    "maximize-column": "Maximize the focused column",
    "fullscreen-window": "Toggle fullscreen for the focused window",
    "expand-column-to-available-width": "Expand the column to the available width",
    "center-column": "Center the focused column",
    "center-visible-columns": "Center all visible columns",
    "set-column-width": "Change the column width by a step",
    "set-window-height": "Change the window height by a step",
    "switch-preset-column-width": "Cycle preset column widths",
    "switch-preset-window-height": "Cycle preset window heights",
    "reset-window-height": "Reset the window height to automatic",
    "focus-column-left": "Focus the column to the left",
    "focus-column-right": "Focus the column to the right",
    "focus-window-down": "Focus the window below",
    "focus-window-up": "Focus the window above",
    "focus-column-first": "Focus the first column",
    "focus-column-last": "Focus the last column",
    "move-column-left": "Move the column to the left",
    "move-column-right": "Move the column to the right",
    "move-window-down": "Move the window down within its column",
    "move-window-up": "Move the window up within its column",
    "move-column-to-first": "Move the column to the first position",
    "move-column-to-last": "Move the column to the last position",
    "consume-or-expel-window-left": "Consume or expel the window to the left",
    "consume-or-expel-window-right": "Consume or expel the window to the right",
    "consume-window-into-column": "Consume the window into the column",
    "expel-window-from-column": "Expel the window from the column",
    "focus-workspace-down": "Switch to the workspace below",
    "focus-workspace-up": "Switch to the workspace above",
    "focus-workspace": "Switch to a specific workspace",
    "move-column-to-workspace-down": "Move the column to the workspace below",
    "move-column-to-workspace-up": "Move the column to the workspace above",
    "move-column-to-workspace": "Move the column to a specific workspace",
    "move-workspace-down": "Reorder the workspace down",
    "move-workspace-up": "Reorder the workspace up",
    "focus-monitor-left": "Focus the monitor to the left",
    "focus-monitor-right": "Focus the monitor to the right",
    "focus-monitor-up": "Focus the monitor above",
    "focus-monitor-down": "Focus the monitor below",
    "move-column-to-monitor-left": "Move the column to the monitor on the left",
    "move-column-to-monitor-right": "Move the column to the monitor on the right",
    "move-column-to-monitor-up": "Move the column to the monitor above",
    "move-column-to-monitor-down": "Move the column to the monitor below",
    "screenshot": "Take a screenshot",
    "screenshot-screen": "Screenshot the focused screen",
    "screenshot-window": "Screenshot the focused window",
    "show-hotkey-overlay": "Show the Niri hotkey overlay",
    "toggle-keyboard-shortcuts-inhibit": "Release or recapture the keyboard",
    "power-off-monitors": "Power off the monitors",
    "suspend": "Suspend the machine",
    "toggle-debug-tint": "Toggle the debug tint overlay",
    "set-proportion": "Set the column proportion",
    "set-column-width": "Set the column width",
    "copper-desktop": "Copper Desktop control centre",
}

COPPER_ACTION_DESCRIPTIONS: dict[str, str] = {
    "panel": "Open the Copper control centre",
    "theme-next": "Switch to the next desktop theme",
    "theme-prev": "Switch to the previous desktop theme",
    "wallpaper-next": "Switch to the next wallpaper",
    "wallpaper-prev": "Switch to the previous wallpaper",
    "notification-center": "Toggle the notification centre",
    "dnd-toggle": "Toggle Do Not Disturb",
    "idle-toggle": "Toggle the idle inhibitor",
    "power-cycle": "Cycle the power profile",
    "lock": "Lock the session",
    "calc": "Open the calculator in kitty",
    "calendar": "Open the calendar agenda in kitty",
    "hotkeys": "Open this cheat sheet in kitty",
    "doctor": "Run the Copper Desktop doctor",
    "volume-up": "Raise the volume",
    "volume-down": "Lower the volume",
    "audio-mute": "Mute or unmute audio",
    "mic-mute": "Mute or unmute the microphone",
    "brightness-up": "Raise the screen brightness",
    "brightness-down": "Lower the screen brightness",
    "media-toggle": "Play or pause media",
    "media-next": "Next track",
    "media-prev": "Previous track",
    "wifi-scan": "Scan for Wi-Fi networks",
    "wifi-toggle": "Turn Wi-Fi on or off",
    "bluetooth-toggle": "Turn Bluetooth on or off",
    "session": "Show session status",
    "screenshot": "Take a screenshot via Niri",
}


def principal_action_name(action: str) -> str:
    return Bind.principal_action_name(action)


def _spawn_target(action: str) -> str:
    match = re.match(r'^spawn(?:-sh)?\s+(?:"((?:[^"\\]|\\.)*)"|(\S+))', action)
    if not match:
        return ""
    if match.group(1) is not None:
        return match.group(1).replace('\\"', '"').replace("\\\\", "\\")
    return match.group(2) or ""


def categorise_bind(bind: Bind) -> str:
    """Assign a bind to a human-friendly cheat-sheet section."""

    action = bind.primary_action
    name = principal_action_name(action)
    target = _spawn_target(action)
    if name in ("spawn", "spawn-sh"):
        lowered = target.lower()
        if "copper-desktop" in lowered or "copper-hub" in lowered or "copper-panel" in lowered:
            return "Copper Desktop"
        if "copper-veil" in lowered:
            return "Copper Desktop"
        if "kitty" in lowered or "foot" in lowered or "fuzzel" in lowered:
            return "Launch"
        if any(token in lowered for token in ("playerctl", "wpctl", "pactl", "brightnessctl", "pamixer")):
            return "Media & Audio"
        if "screenshot" in lowered or "grim" in lowered or "slurp" in lowered:
            return "Capture"
        return "Launch"
    if name in ("screenshot", "screenshot-screen", "screenshot-window"):
        return "Capture"
    if name in (
        "XF86AudioRaiseVolume",
        "XF86AudioLowerVolume",
        "XF86AudioMute",
        "XF86AudioMicMute",
        "XF86AudioPlay",
        "XF86AudioStop",
        "XF86AudioPrev",
        "XF86AudioNext",
    ):
        return "Media & Audio"
    if name in ("quit", "power-off-monitors", "suspend", "show-hotkey-overlay", "toggle-keyboard-shortcuts-inhibit"):
        return "System"
    if "monitor" in name:
        return "Monitors"
    if "workspace" in name:
        return "Workspaces"
    if "column" in name or "window-height" in name:
        return "Columns"
    if any(part in name for part in ("window", "fullscreen", "floating", "overview")):
        return "Windows"
    return "Other"


def describe_bind(bind: Bind) -> str:
    action = bind.primary_action
    name = principal_action_name(action)
    target = _spawn_target(action)
    if name in ("spawn", "spawn-sh"):
        lowered = target.lower()
        if "copper-hub" in lowered or "copper-panel" in lowered or "copper-waybar" in lowered:
            parts = target.split()
            if "action" in parts:
                index = parts.index("action")
                if index + 1 < len(parts):
                    key = parts[index + 1].strip('"')
                    if key in COPPER_ACTION_DESCRIPTIONS:
                        return COPPER_ACTION_DESCRIPTIONS[key]
            if "panel" in lowered:
                return COPPER_ACTION_DESCRIPTIONS["panel"]
            if "theme" in lowered:
                return "Switch themes with Copper Desktop"
            if "wallpaper" in lowered:
                return "Switch wallpapers with Copper Desktop"
            if "calc" in parts:
                return COPPER_ACTION_DESCRIPTIONS["calc"]
            if "calendar" in parts:
                return COPPER_ACTION_DESCRIPTIONS["calendar"]
            if "hotkeys" in parts:
                return COPPER_ACTION_DESCRIPTIONS["hotkeys"]
            if "doctor" in parts:
                return COPPER_ACTION_DESCRIPTIONS["doctor"]
        if "copper-veil" in lowered:
            return "Open the Copper Veil privacy GUI"
        cleaned = sanitize_multiline(target, limit=60)
        return f"Run {cleaned}" if cleaned else "Run a command"
    if name in ACTION_DESCRIPTIONS:
        extra = ""
        if name in ("focus-workspace", "move-column-to-workspace", "set-column-width") and len(action.split()) > 1:
            extra = " " + " ".join(action.split()[1:])
        return ACTION_DESCRIPTIONS[name] + (f" ({extra.strip()})" if extra else "")
    if len(bind.actions) > 1:
        return "Then " + ", ".join(principal_action_name(item) for item in bind.actions[1:])
    cleaned = sanitize_multiline(action, limit=80)
    return cleaned or "Unnamed action"


def _chord_sort_key(chord: str) -> tuple[int, str]:
    modifiers = {"mod": 0, "ctrl": 1, "alt": 2, "shift": 3, "super": 1, "xf86": 4}
    parts = chord.split("+")
    head = parts[0].strip().lower()
    weight = modifiers.get(head, 5)
    return weight, chord.lower()


def search_binds(binds: Iterable[Bind], query: str) -> list[Bind]:
    needle = query.strip().casefold()
    if not needle:
        return list(binds)
    tokens = [token for token in needle.split() if token]
    matches: list[Bind] = []
    for bind in binds:
        haystack = " ".join(
            (bind.chord, bind.raw_action, bind.category, bind.description)
        ).casefold()
        if all(token in haystack for token in tokens):
            matches.append(bind)
    return matches


def format_cheatsheet(
    binds: Iterable[Bind],
    *,
    width: int = 100,
    category: str | None = None,
    highlight: str | None = None,
    color: bool = False,
) -> str:
    """Render binds grouped by category into aligned, width-bounded text."""

    items = list(binds)
    if category:
        wanted = category.strip().casefold()
        items = [bind for bind in items if bind.category.casefold() == wanted]
    if not items:
        return "No matching key bindings."
    grouped: dict[str, list[Bind]] = {}
    for bind in items:
        grouped.setdefault(bind.category, []).append(bind)
    width = max(48, min(int(width), 160))
    chord_width = min(28, max(16, max((display_width(b.chord) for b in items), default=16) + 1))
    out: list[str] = []
    needle = (highlight or "").strip().casefold()
    for section in CATEGORY_ORDER:
        section_binds = grouped.get(section)
        if not section_binds:
            continue
        section_binds.sort(key=lambda item: (_chord_sort_key(item.chord), item.description.lower()))
        header = f"── {section} " + "─" * max(0, width - display_width(section) - 4)
        out.append(header[:width] if not _has_wide(header) else header)
        for bind in section_binds:
            marks: list[str] = []
            if bind.prop("repeat").lower() == "false":
                marks.append("no-repeat")
            if bind.prop("allow-when-locked").lower() == "true":
                marks.append("locked")
            if bind.prop("cooldown-ms"):
                marks.append(f"cooldown {bind.prop('cooldown-ms')}ms")
            suffix = f"  [{', '.join(marks)}]" if marks else ""
            chord_cell = pad(bind.chord, chord_width)
            desc_width = max(10, width - chord_width - 2 - display_width(suffix))
            desc = truncate(bind.description, desc_width)
            line = f"  {chord_cell}  {desc}{suffix}"
            if color and needle and needle in line.casefold():
                line = f"\x1b[1;33m{line}\x1b[0m"
            out.append(line)
        out.append("")
    return "\n".join(out).rstrip()


def _has_wide(text: str) -> bool:
    return display_width(text) != len(text)


def format_compact_table(binds: Iterable[Bind], *, width: int = 100) -> str:
    """A denser two-column layout used by the panel's help view."""

    rows = sorted(binds, key=lambda item: (_chord_sort_key(item.chord), item.category))
    if not rows:
        return "No key bindings."
    width = max(50, int(width))
    column_width = max(24, (width - 4) // 2)
    chord_width = min(22, max((display_width(row.chord) for row in rows), default=14) + 1)
    cells: list[list[str]] = []
    for row in rows:
        text = f"{pad(row.chord, chord_width)} {truncate(row.description, column_width - chord_width - 1)}"
        cells.append([text])
    lines: list[str] = []
    for index in range(0, len(cells), 2):
        left = cells[index][0]
        if index + 1 < len(cells):
            right = cells[index + 1][0]
            lines.append(pad(left, column_width) + "  " + right)
        else:
            lines.append(left)
    return "\n".join(lines)


def cheatsheet_json(binds: Iterable[Bind]) -> str:
    return json.dumps([bind.as_dict() for bind in binds], indent=2, ensure_ascii=False) + "\n"


def category_counts(binds: Iterable[Bind]) -> list[tuple[str, int]]:
    counts: dict[str, int] = {}
    for bind in binds:
        counts[bind.category] = counts.get(bind.category, 0) + 1
    return [(name, counts[name]) for name in CATEGORY_ORDER if name in counts]
