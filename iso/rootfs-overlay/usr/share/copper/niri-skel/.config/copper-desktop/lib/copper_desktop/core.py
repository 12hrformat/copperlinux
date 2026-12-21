"""Shared primitives for Copper Desktop.

This module owns the rules every other module relies on:

* external commands are always argv lists, bounded by a timeout, with a
  scrubbed, explicit environment where one is needed;
* user paths come from ``HOME`` and the XDG base-directory variables, never
  from hard-coded assumptions about the login name;
* state and configuration writes are atomic and stay inside the user's own
  directories;
* text shown in notifications or terminal panels is stripped of terminal
  control sequences first.

It deliberately has no imports outside the Python standard library.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

APP_NAME = "Copper Desktop"
APP_ID = "copper-desktop"
VERSION = "1.0.0"

DEFAULT_COMMAND_TIMEOUT = 6.0
MAX_TEXT_BYTES = 512 * 1024
MAX_DISPLAY_CHARS = 240

_ANSI_RE = re.compile(
    r"(?:\x1b\][^\x07\x1b]*(?:\x07|\x1b\\))|(?:\x1b\[[0-?]*[ -/]*[@-~])|(?:\x1b[@-_])"
)
_CONTROL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
_SLUG_RE = re.compile(r"[^a-z0-9]+")


class CopperError(Exception):
    """A user-facing failure with an optional machine-readable code."""

    def __init__(self, message: str, *, code: str | None = None) -> None:
        super().__init__(message)
        self.message = message
        self.code = code or "error"

    def __str__(self) -> str:
        return self.message


@dataclass(frozen=True)
class CommandResult:
    """The bounded outcome of one argv-list command."""

    argv: tuple[str, ...]
    returncode: int
    stdout: str = ""
    stderr: str = ""
    missing: bool = False
    timed_out: bool = False

    @property
    def ok(self) -> bool:
        return self.returncode == 0 and not self.missing and not self.timed_out

    @property
    def output(self) -> str:
        """Combined, stripped stdout and stderr for error messages."""

        parts = [part.strip() for part in (self.stdout, self.stderr) if part.strip()]
        return "\n".join(parts)

    @property
    def first_line(self) -> str:
        for line in self.output.splitlines():
            cleaned = sanitize_multiline(line, limit=200)
            if cleaned:
                return cleaned
        if self.missing:
            return f"{self.argv[0] if self.argv else 'command'} is not installed"
        if self.timed_out:
            return f"{self.argv[0] if self.argv else 'command'} timed out"
        return f"exit status {self.returncode}"

    def as_dict(self, *, include_output: bool = False) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "ok": self.ok,
            "argv": list(self.argv),
            "returncode": self.returncode,
            "missing": self.missing,
            "timed_out": self.timed_out,
        }
        if include_output:
            payload["stdout"] = self.stdout
            payload["stderr"] = self.stderr
        else:
            payload["detail"] = self.first_line
        return payload


def _trim_output(text: str | bytes | None, limit: int = 256 * 1024) -> str:
    if text is None:
        return ""
    if isinstance(text, bytes):
        text = text.decode("utf-8", "replace")
    if len(text) > limit:
        return text[:limit]
    return text


def run(
    argv: Sequence[str],
    *,
    timeout: float = DEFAULT_COMMAND_TIMEOUT,
    input_text: str | None = None,
    env: Mapping[str, str] | None = None,
    cwd: str | os.PathLike[str] | None = None,
    merge_env: bool = True,
) -> CommandResult:
    """Run an external command without a shell and capture bounded output.

    ``FileNotFoundError`` is not an exception here: a missing optional desktop
    tool is a normal condition on a minimal image, and callers get a result
    with ``missing=True`` so they can choose a helpful message.
    """

    args = [str(arg) for arg in argv]
    if not args or not args[0]:
        return CommandResult((), 127, missing=True)
    for arg in args:
        if "\x00" in arg:
            return CommandResult(tuple(args), 126, stderr="NUL byte in argument")

    if env is None:
        child_env = None if merge_env else {}
    elif merge_env:
        child_env = os.environ.copy()
        child_env.update({str(k): str(v) for k, v in env.items()})
    else:
        child_env = {str(k): str(v) for k, v in env.items()}

    call_timeout = max(0.2, float(timeout))
    try:
        completed = subprocess.run(
            args,
            input=input_text,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL if input_text is None else None,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=call_timeout,
            env=child_env,
            cwd=None if cwd is None else str(cwd),
            check=False,
        )
    except FileNotFoundError:
        return CommandResult(tuple(args), 127, missing=True)
    except PermissionError as exc:
        return CommandResult(tuple(args), 126, stderr=str(exc))
    except subprocess.TimeoutExpired as exc:
        stdout = _trim_output(exc.stdout)
        stderr = _trim_output(exc.stderr)
        if not stderr:
            stderr = f"timed out after {call_timeout:g}s"
        return CommandResult(tuple(args), 124, stdout, stderr, timed_out=True)
    except OSError as exc:
        return CommandResult(tuple(args), 126, stderr=str(exc))

    return CommandResult(
        tuple(args),
        int(completed.returncode),
        _trim_output(completed.stdout),
        _trim_output(completed.stderr),
    )


def have(program: str) -> bool:
    """Return whether ``program`` resolves to an executable."""

    if not program:
        return False
    if "/" in program or "\\" in program:
        path = Path(program)
        return path.is_file() and os.access(path, os.X_OK)
    return shutil.which(program) is not None


def which(program: str, fallback: str | None = None) -> str | None:
    """Return the absolute path for ``program`` or ``fallback``."""

    found = shutil.which(program)
    if found:
        return found
    if fallback and have(fallback):
        return fallback
    return None


def first_available(*programs: str) -> str | None:
    for program in programs:
        if have(program):
            return program
    return None


def home_dir() -> Path:
    raw = os.environ.get("HOME", "").strip()
    if raw:
        return Path(raw)
    return Path.home()


def xdg_config_home() -> Path:
    raw = os.environ.get("XDG_CONFIG_HOME", "").strip()
    if raw and os.path.isabs(raw):
        return Path(raw)
    return home_dir() / ".config"


def xdg_cache_home() -> Path:
    raw = os.environ.get("XDG_CACHE_HOME", "").strip()
    if raw and os.path.isabs(raw):
        return Path(raw)
    return home_dir() / ".cache"


def xdg_data_home() -> Path:
    raw = os.environ.get("XDG_DATA_HOME", "").strip()
    if raw and os.path.isabs(raw):
        return Path(raw)
    return home_dir() / ".local" / "share"


def xdg_state_home() -> Path:
    raw = os.environ.get("XDG_STATE_HOME", "").strip()
    if raw and os.path.isabs(raw):
        return Path(raw)
    return home_dir() / ".local" / "state"


def runtime_dir() -> Path:
    """Return the session runtime directory, without creating it."""

    raw = os.environ.get("XDG_RUNTIME_DIR", "").strip()
    if raw:
        return Path(raw)
    try:
        uid = os.getuid()
    except AttributeError:
        uid = 0
    return Path(f"/run/user/{uid}")


def suite_root() -> Path:
    """Return the directory holding this suite's shipped assets.

    In the image this is ``~/.config/copper-desktop``.  Tests and portable
    checkouts can point ``COPPER_DESKTOP_ROOT`` at another copy.
    """

    override = os.environ.get("COPPER_DESKTOP_ROOT", "").strip()
    if override:
        return Path(override)
    return Path(__file__).resolve().parents[2]


def suite_config_dir() -> Path:
    return xdg_config_home() / APP_ID


def suite_cache_dir() -> Path:
    return xdg_cache_home() / APP_ID


def suite_state_dir() -> Path:
    return xdg_state_home() / APP_ID


def ensure_dir(path: Path, mode: int = 0o700) -> Path:
    """Create a private directory when missing and return it."""

    path.mkdir(parents=True, exist_ok=True)
    try:
        if path.name == APP_ID or str(path).startswith(str(suite_config_dir())):
            os.chmod(path, mode)
        elif path.parent == suite_config_dir() or str(path).startswith(str(suite_state_dir())):
            os.chmod(path, mode)
    except OSError:
        pass
    return path


def expand_home(value: str) -> Path:
    text = value.strip()
    if text == "~":
        return home_dir()
    if text.startswith("~/"):
        return home_dir() / text[2:]
    if text.startswith("~\\"):
        return home_dir() / text[2:]
    return Path(text)


def display_path(path: Path | str) -> str:
    """Abbreviate a path under the user's home with ``~``."""

    candidate = Path(path)
    home = home_dir()
    try:
        rel = candidate.resolve().relative_to(home.resolve())
    except (OSError, ValueError):
        return str(candidate)
    return "~" if str(rel) == "." else f"~/{rel.as_posix()}"


def sanitize_multiline(text: str, limit: int = MAX_DISPLAY_CHARS) -> str:
    """Strip ANSI/control characters from a single display line."""

    cleaned = _ANSI_RE.sub("", str(text))
    cleaned = cleaned.replace("\r", " ").replace("\n", " ").replace("\t", " ")
    cleaned = _CONTROL_RE.sub("", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    if len(cleaned) > limit:
        return cleaned[: max(0, limit - 1)].rstrip() + "…"
    return cleaned


def sanitize_block(text: str, limit: int = 4096) -> str:
    """Strip terminal escapes while retaining safe line structure."""

    cleaned = _ANSI_RE.sub("", str(text))
    cleaned = cleaned.replace("\r\n", "\n").replace("\r", "\n")
    cleaned = _CONTROL_RE.sub("", cleaned).replace("\t", "    ")
    cleaned = "\n".join(line.rstrip() for line in cleaned.split("\n"))
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned).strip("\n")
    if len(cleaned) > limit:
        return cleaned[: max(0, limit - 1)].rstrip() + "…"
    return cleaned


def display_width(text: str) -> int:
    """A small width estimator that ignores combining marks."""

    import unicodedata

    width = 0
    for ch in text:
        if unicodedata.combining(ch):
            continue
        width += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return width


def truncate(text: str, width: int, ellipsis: str = "…") -> str:
    """Truncate ``text`` to a display width without splitting wide glyphs."""

    if width <= 0:
        return ""
    if display_width(text) <= width:
        return text
    if width <= display_width(ellipsis):
        return ellipsis[:width]
    out: list[str] = []
    used = 0
    target = width - display_width(ellipsis)
    import unicodedata

    for ch in text:
        step = 0 if unicodedata.combining(ch) else (
            2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        )
        if used + step > target:
            break
        out.append(ch)
        used += step
    return "".join(out).rstrip() + ellipsis


def pad(text: str, width: int, align: str = "left") -> str:
    """Pad display text to ``width`` columns with simple alignment."""

    fitted = truncate(text, width)
    gap = max(0, width - display_width(fitted))
    if align == "right":
        return " " * gap + fitted
    if align == "center":
        left = gap // 2
        return " " * left + fitted + " " * (gap - left)
    return fitted + " " * gap


def read_text_bounded(path: Path, max_bytes: int = MAX_TEXT_BYTES) -> str:
    """Read a UTF-8 text file, refusing unexpectedly large inputs."""

    try:
        stat = path.stat()
    except FileNotFoundError as exc:
        raise CopperError(f"{path} does not exist", code="not-found") from exc
    except OSError as exc:
        raise CopperError(f"cannot read {path}: {exc}", code="read-error") from exc
    if stat.st_size > max_bytes:
        raise CopperError(
            f"{path} is too large ({stat.st_size} bytes; limit {max_bytes})",
            code="too-large",
        )
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        raise CopperError(f"cannot read {path}: {exc}", code="read-error") from exc


def read_json(path: Path, default: Any = None) -> Any:
    """Read JSON from ``path``, returning ``default`` when absent or invalid."""

    try:
        raw = read_text_bounded(path, max_bytes=256 * 1024)
    except CopperError:
        return default
    try:
        return json.loads(raw)
    except (ValueError, TypeError):
        return default


def atomic_write_text(
    path: Path,
    text: str,
    *,
    mode: int = 0o644,
    preserve_mode: bool = False,
) -> Path:
    """Atomically replace ``path`` with UTF-8 ``text``.

    The temporary file lives in the destination directory so ``os.replace``
    is a rename on the same filesystem.  Existing symlinks are replaced, not
    followed, so a symlink planted in a user-writable directory cannot turn
    this into an arbitrary-file write.
    """

    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    target_mode = mode
    if preserve_mode:
        try:
            target_mode = path.stat(follow_symlinks=False).st_mode & 0o777
        except OSError:
            target_mode = mode
    fd = -1
    tmp_name = ""
    try:
        fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            fd = -1
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        try:
            os.chmod(tmp_name, target_mode)
        except OSError:
            pass
        os.replace(tmp_name, path)
        tmp_name = ""
    except OSError as exc:
        raise CopperError(f"cannot write {path}: {exc}", code="write-error") from exc
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        if tmp_name:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
    return path


def write_json(path: Path, payload: Any, *, mode: int = 0o600) -> Path:
    text = json.dumps(payload, indent=2, ensure_ascii=False, sort_keys=True) + "\n"
    return atomic_write_text(path, text, mode=mode)


def append_once(path: Path, marker: str, addition: str, *, mode: int = 0o644) -> bool:
    """Append ``addition`` when ``marker`` is not already in the file.

    Returns True when the file was changed.  The write is atomic and preserves
    the existing file mode.  The marker is matched as a literal line fragment
    so re-running an installer step is harmless.
    """

    try:
        current = path.read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        current = ""
    except OSError as exc:
        raise CopperError(f"cannot read {path}: {exc}", code="read-error") from exc
    if marker in current:
        return False
    if current and not current.endswith("\n"):
        current += "\n"
    if current and not current.endswith("\n\n"):
        current += "\n"
    updated = current + addition
    if not updated.endswith("\n"):
        updated += "\n"
    atomic_write_text(path, updated, mode=mode, preserve_mode=True)
    return True


def slugify(text: str, *, fallback: str = "item") -> str:
    slug = _SLUG_RE.sub("-", str(text).strip().lower()).strip("-")
    return slug or fallback


def valid_identifier(value: str) -> bool:
    return bool(_NAME_RE.match(value or "")) and len(value) <= 64


def parse_bool(value: Any, *, default: bool | None = None) -> bool:
    """Parse common truthy/falsey spellings without surprising coercion."""

    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)) and value in (0, 1):
        return bool(value)
    if isinstance(value, str):
        lowered = value.strip().lower()
        if lowered in ("1", "true", "yes", "on", "enable", "enabled"):
            return True
        if lowered in ("0", "false", "no", "off", "disable", "disabled"):
            return False
    if default is not None:
        return default
    raise CopperError(f"expected a boolean, got {value!r}", code="invalid-value")


def clamp(value: float, low: float, high: float) -> float:
    return max(low, min(high, value))


def safe_int(value: Any, *, default: int = 0, low: int | None = None, high: int | None = None) -> int:
    try:
        number = int(str(value).strip())
    except (TypeError, ValueError):
        number = default
    if low is not None:
        number = max(low, number)
    if high is not None:
        number = min(high, number)
    return number


def format_bytes(count: float | int) -> str:
    size = float(count)
    units = ("B", "KiB", "MiB", "GiB", "TiB")
    index = 0
    while abs(size) >= 1024.0 and index < len(units) - 1:
        size /= 1024.0
        index += 1
    if index == 0:
        return f"{int(size)} {units[index]}"
    return f"{size:.1f} {units[index]}"


def format_age(seconds: float) -> str:
    total = max(0, int(seconds))
    if total < 60:
        return f"{total}s"
    if total < 3600:
        return f"{total // 60}m"
    if total < 86400:
        return f"{total // 3600}h {(total % 3600) // 60}m"
    return f"{total // 86400}d {(total % 86400) // 3600}h"


def split_nonempty(text: str, *, separator: str | None = None) -> list[str]:
    lines = text.split(separator) if separator is not None else text.splitlines()
    return [line.strip() for line in lines if line.strip()]


def unique(items: Iterable[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for item in items:
        if item not in seen:
            seen.add(item)
            out.append(item)
    return out


def iter_chunks(items: Sequence[Any], size: int) -> Iterable[Sequence[Any]]:
    step = max(1, int(size))
    for index in range(0, len(items), step):
        yield items[index : index + step]


def pid_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def read_pid(path: Path) -> int | None:
    try:
        raw = path.read_text(encoding="utf-8").strip()
    except OSError:
        return None
    if not raw.isdigit():
        return None
    pid = int(raw)
    return pid if pid_alive(pid) else None


def process_args(pid: int) -> list[str]:
    """Read another process's argv from procfs when available."""

    try:
        raw = Path(f"/proc/{int(pid)}/cmdline").read_bytes()
    except OSError:
        return []
    return [part.decode("utf-8", "replace") for part in raw.split(b"\x00") if part]


def read_os_release() -> dict[str, str]:
    fields: dict[str, str] = {}
    for path in (Path("/etc/os-release"), Path("/usr/lib/os-release")):
        try:
            text = read_text_bounded(path, max_bytes=64 * 1024)
        except CopperError:
            continue
        for line in text.splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            if re.match(r"^[A-Z_][A-Z0-9_]*$", key):
                fields[key] = value
        if fields:
            break
    return fields


def notify(
    summary: str,
    body: str = "",
    *,
    urgency: str = "normal",
    icon: str | None = None,
    expire_ms: int | None = None,
    replace_id: int | None = None,
) -> bool:
    """Send a desktop notification if ``notify-send`` is available.

    Failures are deliberately silent for callers that merely report the
    outcome of a hotkey action; the command itself already returned its
    result.  Text is sanitised so a media title cannot inject escapes.
    """

    if not have("notify-send"):
        return False
    clean_summary = sanitize_multiline(summary, limit=120)
    if not clean_summary:
        return False
    argv = ["notify-send", "--app-name", APP_NAME]
    if urgency in ("low", "normal", "critical"):
        argv += ["--urgency", urgency]
    if icon and valid_identifier(icon.replace(".", "-")):
        argv += ["--icon", icon]
    if expire_ms is not None:
        argv += ["--expire-time", str(max(0, min(int(expire_ms), 600_000)))]
    if replace_id is not None:
        argv += ["--replace-id", str(max(1, int(replace_id)))]
    argv.append(clean_summary)
    clean_body = sanitize_block(body, limit=512) if body else ""
    if clean_body:
        argv.append(clean_body)
    result = run(argv, timeout=2.0)
    return result.ok or result.returncode == 124


def mask_secret(value: str) -> str:
    """Mask a passphrase/SSID for logs, keeping a hint of its length."""

    text = str(value)
    if not text:
        return ""
    if len(text) <= 2:
        return "•" * len(text)
    return text[0] + "•" * (len(text) - 2) + text[-1]


def now_ms() -> int:
    return int(time.time() * 1000)
