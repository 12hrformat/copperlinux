"""Wallpaper discovery and switching for the Niri session.

The image ships its wallpapers in ``/usr/share/copper/wallpapers``.  Users can
add their own to ``~/Pictures/Wallpapers`` or ``~/Pictures``.  Switching runs
``swaybg`` directly with an argv list, replacing only an existing ``swaybg``
process by exact name, and records the choice in settings so the next theme
or wallpaper cycle continues from where the user left off.
"""

from __future__ import annotations

import os
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable

from .core import (
    CopperError,
    display_path,
    ensure_dir,
    expand_home,
    have,
    home_dir,
    run,
    sanitize_multiline,
    xdg_state_home,
)
from .settings import Settings, load_settings

WALLPAPER_MODES = ("fill", "fit", "stretch", "center", "tile")
IMAGE_EXTENSIONS = frozenset({".png", ".jpg", ".jpeg", ".webp", ".bmp"})
MAX_WALLPAPERS = 500
MAX_IMAGE_BYTES = 64 * 1024 * 1024
SYSTEM_WALLPAPER_DIR = Path("/usr/share/copper/wallpapers")


@dataclass(frozen=True)
class Wallpaper:
    path: Path
    name: str
    directory: Path
    size: int

    def as_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "path": str(self.path),
            "display_path": display_path(self.path),
            "directory": str(self.directory),
            "size": self.size,
        }


def state_path() -> Path:
    return xdg_state_home() / "copper-desktop" / "wallpaper.json"


def wallpaper_directories() -> list[Path]:
    override = os.environ.get("COPPER_WALLPAPER_DIRS", "").strip()
    if override:
        raw = [entry for entry in override.split(os.pathsep) if entry.strip()]
        return [expand_home(entry) for entry in raw]
    return [
        SYSTEM_WALLPAPER_DIR,
        home_dir() / "Pictures" / "Wallpapers",
        home_dir() / "Pictures",
    ]


def _candidate_files(directory: Path) -> list[Path]:
    try:
        if not directory.is_dir():
            return []
        entries = list(directory.iterdir())
    except OSError:
        return []
    files: list[Path] = []
    for entry in sorted(entries, key=lambda item: item.name.lower()):
        try:
            if entry.suffix.lower() not in IMAGE_EXTENSIONS:
                continue
            if not entry.is_file():
                continue
            size = entry.stat().st_size
        except OSError:
            continue
        if size <= 0 or size > MAX_IMAGE_BYTES:
            continue
        files.append(entry)
        if len(files) >= MAX_WALLPAPERS:
            break
    return files


def list_wallpapers() -> list[Wallpaper]:
    """List image files in the configured wallpaper directories."""

    found: list[Wallpaper] = []
    seen: set[Path] = set()
    for directory in wallpaper_directories():
        for path in _candidate_files(directory):
            try:
                key = path.resolve()
            except OSError:
                key = path
            if key in seen:
                continue
            seen.add(key)
            try:
                size = path.stat().st_size
            except OSError:
                continue
            found.append(
                Wallpaper(
                    path=path,
                    name=sanitize_multiline(path.stem, limit=64) or path.name,
                    directory=directory,
                    size=size,
                )
            )
            if len(found) >= MAX_WALLPAPERS:
                return found
    return found


def _resolve_candidate(spec: str, wallpapers: list[Wallpaper]) -> Wallpaper:
    text = spec.strip()
    if not text:
        raise CopperError("wallpaper name or path is empty", code="empty-wallpaper")
    if text.isdigit():
        index = int(text) - 1
        if 0 <= index < len(wallpapers):
            return wallpapers[index]
        raise CopperError(
            f"wallpaper index {text} is out of range (1..{len(wallpapers)})",
            code="wallpaper-range",
        )
    lowered = text.lower()
    for item in wallpapers:
        if item.path.name.lower() == lowered or item.path.stem.lower() == lowered:
            return item
    candidate = expand_home(text)
    if not candidate.is_absolute():
        for directory in wallpaper_directories():
            for possible in (directory / text, directory / f"{text}.png", directory / f"{text}.jpg"):
                if possible.is_file():
                    candidate = possible
                    break
            if candidate.is_file():
                break
    try:
        if not candidate.is_file():
            raise CopperError(f"wallpaper not found: {text}", code="wallpaper-not-found")
        size = candidate.stat().st_size
    except OSError as exc:
        raise CopperError(f"cannot read wallpaper {text}: {exc}", code="wallpaper-not-found") from exc
    if candidate.suffix.lower() not in IMAGE_EXTENSIONS:
        raise CopperError(
            f"unsupported wallpaper format {candidate.suffix or '(none)'}",
            code="wallpaper-format",
        )
    if size <= 0:
        raise CopperError(f"wallpaper is empty: {text}", code="wallpaper-empty")
    if size > MAX_IMAGE_BYTES:
        raise CopperError(f"wallpaper is larger than {MAX_IMAGE_BYTES // (1024 * 1024)} MiB", code="wallpaper-too-large")
    return Wallpaper(
        path=candidate,
        name=sanitize_multiline(candidate.stem, limit=64) or candidate.name,
        directory=candidate.parent,
        size=size,
    )


def resolve_wallpaper(spec: str) -> Wallpaper:
    return _resolve_candidate(spec, list_wallpapers())


def current_wallpaper(settings: Settings | None = None) -> Wallpaper | None:
    active = settings if settings is not None else load_settings()
    raw = str(active.get("wallpaper.path") or "").strip()
    if not raw:
        return None
    path = expand_home(raw)
    try:
        if not path.is_file():
            return None
        stat = path.stat()
    except OSError:
        return None
    return Wallpaper(
        path=path,
        name=sanitize_multiline(path.stem, limit=64) or path.name,
        directory=path.parent,
        size=stat.st_size,
    )


def _stop_existing_swaybg() -> str | None:
    if not have("pkill"):
        return None
    # Exact process name only: never touch unrelated desktop processes.
    result = run(["pkill", "-x", "swaybg"], timeout=2.0)
    if result.ok or result.returncode == 1:
        return None
    return result.first_line


def _start_swaybg(path: Path, mode: str) -> int | None:
    argv = ["swaybg", "-i", str(path), "-m", mode]
    try:
        process = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
        )
    except FileNotFoundError as exc:
        raise CopperError("swaybg is not installed", code="missing-swaybg") from exc
    except OSError as exc:
        raise CopperError(f"could not start swaybg: {exc}", code="swaybg-failed") from exc
    # A binary that dies immediately (bad image, no Wayland display) should be
    # reported now rather than leaving the desktop with a silent gap.
    time.sleep(0.08)
    status = process.poll()
    if status is not None and status != 0:
        raise CopperError(f"swaybg exited immediately with status {status}", code="swaybg-failed")
    return process.pid


def apply_wallpaper(
    spec: str | None = None,
    *,
    mode: str | None = None,
    settings: Settings | None = None,
    notify_user: bool = False,
) -> dict[str, Any]:
    """Switch the live wallpaper and remember the choice."""

    active = settings if settings is not None else load_settings()
    if spec is None:
        current = current_wallpaper(active)
        if current is None:
            wallpapers = list_wallpapers()
            if not wallpapers:
                raise CopperError("no wallpapers found", code="no-wallpapers")
            item = wallpapers[0]
        else:
            item = current
    else:
        item = resolve_wallpaper(spec)

    selected_mode = (mode or str(active.get("wallpaper.mode") or "fill")).strip().lower()
    if selected_mode not in WALLPAPER_MODES:
        raise CopperError(
            f"wallpaper mode must be one of: {', '.join(WALLPAPER_MODES)}",
            code="invalid-mode",
        )
    if not have("swaybg"):
        raise CopperError(
            "swaybg is not installed; install the niri session components first",
            code="missing-swaybg",
        )

    warnings: list[str] = []
    stop_error = _stop_existing_swaybg()
    if stop_error:
        warnings.append(f"could not stop the previous swaybg: {stop_error}")
    pid = _start_swaybg(item.path, selected_mode)

    old_path = str(active.get("wallpaper.path") or "")
    active.set("wallpaper.path", str(item.path))
    active.set("wallpaper.mode", selected_mode)
    active.save()

    try:
        ensure_dir(state_path().parent, 0o700)
        from .core import atomic_write_text
        import json

        atomic_write_text(
            state_path(),
            json.dumps(
                {"path": str(item.path), "mode": selected_mode, "pid": pid},
                indent=2,
                sort_keys=True,
            )
            + "\n",
            mode=0o600,
        )
    except CopperError as exc:
        warnings.append(f"could not record wallpaper state: {exc.message}")

    if notify_user:
        from .core import notify

        notify("Wallpaper changed", item.name, icon="preferences-desktop-wallpaper")
    return {
        "wallpaper": item.as_dict(),
        "mode": selected_mode,
        "pid": pid,
        "previous": old_path or None,
        "warnings": warnings,
    }


def cycle_wallpaper(
    step: int = 1,
    *,
    settings: Settings | None = None,
    notify_user: bool = False,
) -> dict[str, Any]:
    wallpapers = list_wallpapers()
    if not wallpapers:
        raise CopperError("no wallpapers found", code="no-wallpapers")
    active = settings if settings is not None else load_settings()
    current = current_wallpaper(active)
    current_key = None
    if current is not None:
        try:
            current_key = current.path.resolve()
        except OSError:
            current_key = current.path
    index = -1
    for position, item in enumerate(wallpapers):
        try:
            key = item.path.resolve()
        except OSError:
            key = item.path
        if key == current_key:
            index = position
            break
    delta = 1 if int(step) >= 0 else -1
    if index < 0:
        target_index = 0 if delta > 0 else len(wallpapers) - 1
    else:
        target_index = (index + delta) % len(wallpapers)
    target = wallpapers[target_index]
    result = apply_wallpaper(str(target.path), settings=active, notify_user=notify_user)
    result["index"] = target_index + 1
    result["count"] = len(wallpapers)
    return result


def update_wallpaper_mode(mode: str, *, settings: Settings | None = None) -> dict[str, Any]:
    value = mode.strip().lower()
    if value not in WALLPAPER_MODES:
        raise CopperError(
            f"wallpaper mode must be one of: {', '.join(WALLPAPER_MODES)}",
            code="invalid-mode",
        )
    active = settings if settings is not None else load_settings()
    active.set("wallpaper.mode", value)
    active.save()
    return {"mode": value, "restart_required": True}


def format_wallpaper_list(wallpapers: Iterable[Wallpaper], current: Wallpaper | None = None) -> str:
    current_path = None
    if current is not None:
        try:
            current_path = current.path.resolve()
        except OSError:
            current_path = current.path
    rows: list[str] = []
    for index, item in enumerate(wallpapers, start=1):
        try:
            key = item.path.resolve()
        except OSError:
            key = item.path
        marker = "*" if key == current_path else " "
        size = f"{item.size / 1024:.0f} KiB"
        rows.append(f"{marker} {index:>2}. {item.name[:40]:<40} {display_path(item.path):<48} {size:>10}")
    return "\n".join(rows) if rows else "No wallpapers found."
