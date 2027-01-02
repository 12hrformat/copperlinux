"""Safe, read-only discovery and validation of desktop applications for Veil.

This module never executes discovered files. It parses freedesktop desktop
entries without a shell, classifies regular ELF/AppImage/script files, and
returns bounded metadata for the UI and the future privileged staging API.
"""

import configparser
import io
import os
import re
import shlex
import shutil
import stat
from dataclasses import dataclass
from pathlib import Path

MAX_EXECUTABLE_BYTES = 512 * 1024 * 1024
MAX_DESKTOP_BYTES = 256 * 1024
MAX_DESKTOP_ENTRIES = 4096
MAX_FIELD_LENGTH = 4096
_FIELD_CODES = frozenset("fFuUick")
_NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,254}", re.ASCII)


class ApplicationError(ValueError):
    """A discovered application is malformed or outside supported bounds."""


@dataclass(frozen=True)
class Application:
    app_id: str
    name: str
    kind: str
    path: str
    argv: tuple
    comment: str = ""
    source: str = ""


def _bounded_text(value, label, maximum=MAX_FIELD_LENGTH):
    if not isinstance(value, str) or not value or len(value) > maximum:
        raise ApplicationError("invalid %s" % label)
    if any(ord(ch) < 32 and ch not in "\t" for ch in value):
        raise ApplicationError("control character in %s" % label)
    return value


def _desktop_exec(value):
    """Tokenize Desktop Entry Exec without invoking a shell.

    The desktop-entry specification has its own quoting rules. shlex is used
    only for conservative token boundaries; shell operators are never run.
    Unsupported field codes and empty executable names are rejected.
    """
    value = _bounded_text(value, "Exec", 8192)
    try:
        words = shlex.split(value, posix=True)
    except ValueError as exc:
        raise ApplicationError("malformed desktop Exec: %s" % exc) from None
    if not words or len(words) > 128:
        raise ApplicationError("desktop Exec has invalid argument count")
    result = []
    for word in words:
        if len(word) > MAX_FIELD_LENGTH or "\x00" in word:
            raise ApplicationError("desktop Exec argument is too long")
        i = 0
        while i < len(word):
            if word[i] == "%":
                if i + 1 >= len(word) or word[i + 1] not in _FIELD_CODES:
                    raise ApplicationError("unsupported desktop Exec field code")
                i += 2
            else:
                i += 1
        result.append(word)
    if not result[0] or result[0].startswith("%"):
        raise ApplicationError("desktop Exec has no executable")
    if result[0].startswith("-"):
        raise ApplicationError("desktop Exec executable cannot be an option")
    return tuple(result)


def _resolve_executable(command, search_path=None):
    if "/" in command:
        candidate = os.path.abspath(command)
        return candidate if os.path.isfile(candidate) and os.access(candidate, os.X_OK) else None
    return shutil.which(command, path=search_path)


def parse_desktop_entry(path, search_path=None, app_id=None):
    """Parse one .desktop file and return an Application or None if hidden."""
    path = os.path.abspath(os.fspath(path))
    try:
        info = os.lstat(path)
    except OSError as exc:
        raise ApplicationError("cannot inspect desktop entry: %s" % exc) from None
    if not stat.S_ISREG(info.st_mode) or info.st_size > MAX_DESKTOP_BYTES:
        raise ApplicationError("desktop entry is not a bounded regular file")
    parser = configparser.ConfigParser(interpolation=None, strict=True, delimiters=("="))
    parser.optionxform = str
    flags = os.O_RDONLY | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
        try:
            opened = os.fstat(fd)
            if not stat.S_ISREG(opened.st_mode) or opened.st_size > MAX_DESKTOP_BYTES:
                raise ApplicationError("desktop entry changed during inspection")
            chunks = []
            remaining = MAX_DESKTOP_BYTES + 1
            while remaining:
                chunk = os.read(fd, min(65536, remaining))
                if not chunk:
                    break
                chunks.append(chunk)
                remaining -= len(chunk)
            raw = b"".join(chunks)
            if len(raw) > MAX_DESKTOP_BYTES:
                raise ApplicationError("desktop entry exceeds size limit")
        finally:
            os.close(fd)
        parser.read_file(io.StringIO(raw.decode("utf-8", "strict")))
    except ApplicationError:
        raise
    except (OSError, UnicodeError, configparser.Error) as exc:
        raise ApplicationError("cannot parse desktop entry: %s" % exc) from None
    if not parser.has_section("Desktop Entry"):
        raise ApplicationError("missing Desktop Entry group")
    entry = parser["Desktop Entry"]
    if entry.get("Type") != "Application" or entry.get("Hidden", "false").lower() == "true":
        return None
    if entry.get("NoDisplay", "false").lower() == "true":
        return None
    name = _bounded_text(entry.get("Name", ""), "application name", 256)
    command = _desktop_exec(entry.get("Exec", ""))
    try_exec = entry.get("TryExec", "")
    if try_exec and _resolve_executable(try_exec, search_path) is None:
        return None
    executable = _resolve_executable(command[0], search_path)
    if executable is None:
        return None
    app_id = app_id or os.path.basename(path)
    if not _NAME_RE.fullmatch(app_id):
        raise ApplicationError("desktop entry identifier is not safe")
    return Application(app_id, name, "desktop", executable, command,
                       entry.get("Comment", "")[:512], path)


def inspect_executable(path):
    """Classify a single candidate without following a symlink or executing it."""
    path = os.path.abspath(os.fspath(path))
    try:
        info = os.lstat(path)
    except OSError as exc:
        raise ApplicationError("cannot inspect application: %s" % exc) from None
    if not stat.S_ISREG(info.st_mode):
        raise ApplicationError("application must be a regular non-symlink file")
    if info.st_size < 4 or info.st_size > MAX_EXECUTABLE_BYTES:
        raise ApplicationError("application size is outside supported bounds")
    if not (info.st_mode & 0o111):
        raise ApplicationError("application is not marked executable")
    if info.st_mode & (stat.S_ISUID | stat.S_ISGID):
        raise ApplicationError("setuid/setgid applications are not supported")
    flags = os.O_RDONLY | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
        try:
            opened = os.fstat(fd)
            if not stat.S_ISREG(opened.st_mode):
                raise ApplicationError("application changed during inspection")
            if opened.st_size < 4 or opened.st_size > MAX_EXECUTABLE_BYTES:
                raise ApplicationError("application size changed during inspection")
            if opened.st_mode & (stat.S_ISUID | stat.S_ISGID):
                raise ApplicationError("setuid/setgid applications are not supported")
            header = os.read(fd, 4096)
        finally:
            os.close(fd)
    except ApplicationError:
        raise
    except OSError as exc:
        raise ApplicationError("cannot read application header: %s" % exc) from None
    if header.startswith(b"\x7fELF"):
        kind = "appimage" if header[8:11] == b"AI\x02" else "elf"
        return Application(os.path.basename(path), os.path.basename(path), kind,
                           path, (path,), source=path)
    if header.startswith(b"#!"):
        line = header.split(b"\n", 1)[0][2:].decode("utf-8", "strict").strip()
        if not line or len(line) > 256:
            raise ApplicationError("invalid script interpreter line")
        try:
            interpreter = shlex.split(line, posix=True)
        except ValueError:
            raise ApplicationError("malformed script interpreter line") from None
        if not interpreter or not interpreter[0].startswith("/"):
            raise ApplicationError("script interpreter must be an absolute path")
        if not os.path.isfile(interpreter[0]) or not os.access(interpreter[0], os.X_OK):
            raise ApplicationError("script interpreter is unavailable")
        return Application(os.path.basename(path), os.path.basename(path),
                           "script", path, (path,), source=path)
    raise ApplicationError("unsupported file: expected ELF binary or shebang script")


def discover_desktop_entries(data_home=None, data_dirs=None, search_path=None):
    """Discover visible applications from bounded XDG application directories."""
    home = data_home or os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
    dirs = list(data_dirs) if data_dirs is not None else os.environ.get(
        "XDG_DATA_DIRS", "/usr/local/share:/usr/share").split(":")
    roots = [os.path.join(home, "applications")]
    roots.extend(os.path.join(item, "applications") for item in dirs if item)
    found = {}
    visited = 0
    for root in roots:
        if not os.path.isdir(root) or os.path.islink(root):
            continue
        for current, dirs_here, files_here in os.walk(root, followlinks=False):
            dirs_here[:] = sorted(d for d in dirs_here if not os.path.islink(os.path.join(current, d)))
            for filename in sorted(files_here):
                if not filename.endswith(".desktop"):
                    continue
                visited += 1
                if visited > MAX_DESKTOP_ENTRIES:
                    raise ApplicationError("desktop entry discovery limit exceeded")
                path = os.path.join(current, filename)
                relative = os.path.relpath(path, root).replace(os.sep, "-")
                try:
                    app = parse_desktop_entry(path, search_path, app_id=relative)
                except ApplicationError:
                    continue
                if app is not None:
                    found.setdefault(app.app_id, app)
    return tuple(found[key] for key in sorted(found))
