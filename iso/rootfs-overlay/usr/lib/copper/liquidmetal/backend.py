"""Safe, testable adapter between LiquidMetal and Copper's Ingot package manager.

Ingot remains the authority for repository trust, package integrity, dependency
handling, file ownership, transactions, and recovery. This module is a narrow
adapter for Ingot's documented CLI contract; it never invokes a shell.
"""
from __future__ import annotations

from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import threading
from typing import Callable, Iterable

PACKAGE_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}\Z")
SHA256_RE = re.compile(r"[a-fA-F0-9]{64}\Z")
VERSION_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.+:~_-]{0,127}\Z")
SAFE_TEXT_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
INGOT_PATH = Path("/usr/bin/ingot")
PKEXEC_PATH = Path("/usr/bin/pkexec")


class LiquidMetalError(RuntimeError):
    """An expected, user-displayable application or Ingot error."""

    def __init__(self, message: str, code: str = "operation-failed") -> None:
        super().__init__(message)
        self.code = code


@dataclass(frozen=True)
class Package:
    name: str
    category: str
    version: str = ""
    description: str = ""
    size: int | None = None
    depends: tuple[str, ...] = ()
    sha256: str = ""
    installed: bool = False
    update_available: bool = False


@dataclass(frozen=True)
class MutationResult:
    action: str
    package: str | None
    returncode: int
    output: str

    @property
    def ok(self) -> bool:
        return self.returncode == 0


@dataclass(frozen=True)
class UpdateCheck:
    updates: tuple[Package, ...]
    checked: int
    total: int
    errors: tuple[str, ...]
    installed: tuple[tuple[str, str], ...]


@dataclass(frozen=True)
class _CapturedProcess:
    returncode: int
    stdout: bytes
    stderr: bytes
    stdout_truncated: bool = False
    stderr_truncated: bool = False


def _clean_text(value: object, limit: int = 500) -> str:
    if not isinstance(value, str):
        return ""
    value = SAFE_TEXT_RE.sub("", value).strip()
    return value[:limit]


def parse_index_json(raw: str) -> dict[str, str]:
    """Validate the name -> category JSON object emitted by ingot index."""
    try:
        value = json.loads(raw)
    except (TypeError, json.JSONDecodeError) as exc:
        raise LiquidMetalError("The signed package index was not valid JSON.", "bad-index") from exc
    if not isinstance(value, dict) or not value or len(value) > 20000:
        raise LiquidMetalError("The package index has an unexpected structure.", "bad-index")

    result: dict[str, str] = {}
    for name, category in value.items():
        if not isinstance(name, str) or not PACKAGE_RE.fullmatch(name):
            continue
        if not isinstance(category, str):
            continue
        result[name] = _clean_text(category, 64) or "other"

    if not result:
        raise LiquidMetalError("The verified package index contains no usable packages.", "empty-index")
    return result


def parse_package_info(raw: str, expected_name: str, category: str = "other") -> Package:
    """Validate one JSON package page emitted by ingot info NAME."""
    if not isinstance(expected_name, str) or not PACKAGE_RE.fullmatch(expected_name):
        raise LiquidMetalError("Invalid package name.", "invalid-package")
    try:
        value = json.loads(raw)
    except (TypeError, json.JSONDecodeError) as exc:
        raise LiquidMetalError(f"Ingot returned invalid metadata for {expected_name}.", "bad-metadata") from exc
    if not isinstance(value, dict):
        raise LiquidMetalError(f"Ingot returned invalid metadata for {expected_name}.", "bad-metadata")

    name = value.get("name")
    version = value.get("version")
    digest = value.get("sha256")
    if name != expected_name:
        raise LiquidMetalError(f"Package metadata identity mismatch for {expected_name}.", "metadata-mismatch")
    if not isinstance(version, str) or not VERSION_RE.fullmatch(version):
        raise LiquidMetalError(f"Package {expected_name} has an invalid version.", "bad-metadata")
    if not isinstance(digest, str) or not SHA256_RE.fullmatch(digest):
        raise LiquidMetalError(f"Package {expected_name} has an invalid SHA-256 digest.", "bad-metadata")

    size = value.get("size")
    if isinstance(size, bool) or not isinstance(size, int) or size < 0 or size > 4 * 1024**3:
        size = None

    raw_depends = value.get("depends", [])
    if not isinstance(raw_depends, list):
        raw_depends = []
    depends: list[str] = []
    for item in raw_depends:
        if isinstance(item, str) and PACKAGE_RE.fullmatch(item) and item not in depends:
            depends.append(item)
        if len(depends) >= 128:
            break

    return Package(
        name=name,
        category=_clean_text(value.get("category"), 64) or _clean_text(category, 64) or "other",
        version=version,
        description=_clean_text(value.get("description") or value.get("summary"), 500),
        size=size,
        depends=tuple(depends),
        sha256=digest.lower(),
    )


def parse_installed_output(raw: str) -> list[tuple[str, str]]:
    """Parse the two-column ingot list output without accepting extra fields."""
    packages: list[tuple[str, str]] = []
    seen: set[str] = set()
    for line in raw.splitlines():
        line = line.strip()
        if not line or line.lower().startswith("ingot:"):
            continue
        fields = line.split()
        if len(fields) != 2:
            continue
        name, version = fields
        if PACKAGE_RE.fullmatch(name) and VERSION_RE.fullmatch(version) and name not in seen:
            packages.append((name, version))
            seen.add(name)
    return sorted(packages, key=lambda item: item[0].casefold())


def parse_inspect_output(raw: str, expected_name: str) -> tuple[str, str]:
    """Read the version and SHA from the header fields of ingot inspect NAME.

    Keep the exact indentation emitted by Ingot. File paths in the manifest are
    printed below the header with deeper indentation and must never be mistaken
    for metadata fields.
    """
    if not isinstance(expected_name, str) or not PACKAGE_RE.fullmatch(expected_name):
        raise LiquidMetalError("Invalid package name.", "invalid-package")

    version = ""
    digest = ""
    digest_count = 0
    for line in raw.splitlines():
        match = re.fullmatch(r"ingot:\s+([^\s]+)\s+([^\s]+)", line)
        if match and match.group(1) == expected_name:
            version = match.group(2)
        # Current Ingot prints exactly two leading spaces before this header.
        match = re.fullmatch(r"  sha256:\s*([a-fA-F0-9]{64})", line)
        if match:
            digest = match.group(1).lower()
            digest_count += 1

    if not version or not VERSION_RE.fullmatch(version) or digest_count != 1:
        raise LiquidMetalError(
            f"Installed record for {expected_name} is missing, ambiguous, or damaged.",
            "bad-installed-record",
        )
    return version, digest


def find_updates(
    installed: Iterable[tuple[str, str, str]],
    remote: dict[str, Package],
) -> tuple[Package, ...]:
    """Return installed packages whose verified payload digest changed."""
    updates: list[Package] = []
    for name, _current_version, current_sha in installed:
        package = remote.get(name)
        if package is None:
            continue
        # Ingot's updater intentionally keys replacement on the verified
        # payload SHA, not the display version. A version-only bump whose
        # bytes are identical is not an update Ingot would apply.
        if current_sha.lower() != package.sha256.lower():
            updates.append(Package(
                name=package.name,
                category=package.category,
                version=package.version,
                description=package.description,
                size=package.size,
                depends=package.depends,
                sha256=package.sha256,
                installed=True,
                update_available=True,
            ))
    return tuple(sorted(updates, key=lambda item: item.name.casefold()))


class IngotClient:
    """A bounded, shell-free interface to the installed Ingot executable."""

    READ_TIMEOUT = 150
    MUTATION_TIMEOUT = 1800
    MAX_OUTPUT = 2 * 1024 * 1024
    MAX_ERROR_OUTPUT = 64 * 1024

    def __init__(
        self,
        ingot_path: str | Path = INGOT_PATH,
        pkexec_path: str | Path | None = PKEXEC_PATH,
        *,
        is_root: bool | None = None,
    ) -> None:
        self.ingot_path = str(ingot_path)
        # Never resolve pkexec from the user's PATH. It is part of the
        # privileged boundary and comes from the OS-owned system location.
        self.pkexec_path = str(pkexec_path) if pkexec_path is not None else None
        self._is_root = (hasattr(os, "geteuid") and os.geteuid() == 0) if is_root is None else is_root

    @staticmethod
    def _environment() -> dict[str, str]:
        # Do not forward caller-controlled loader, Python, Ingot test or
        # repository overrides into the privileged package-manager process.
        return {
            "PATH": "/usr/sbin:/usr/bin:/sbin:/bin",
            "LC_ALL": "C",
            "LANG": "C",
        }

    @staticmethod
    def _drain(stream: object, limit: int, result: dict[str, object]) -> None:
        """Drain a subprocess pipe while retaining only its bounded tail."""
        retained = bytearray()
        truncated = False
        try:
            while True:
                chunk = stream.read(65536)  # type: ignore[attr-defined]
                if not chunk:
                    break
                retained.extend(chunk)
                if len(retained) > limit:
                    del retained[:len(retained) - limit]
                    truncated = True
        except (OSError, ValueError):
            # The process may have been terminated while a pipe was draining.
            pass
        result["data"] = bytes(retained)
        result["truncated"] = truncated

    @staticmethod
    def _terminate(proc: subprocess.Popen[bytes]) -> None:
        """Stop the whole process group, including helpers spawned by Ingot."""
        if os.name == "posix":
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                pass
        elif proc.poll() is None:
            try:
                proc.terminate()
            except OSError:
                pass

        try:
            proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass

        # A child may outlive its parent while retaining a pipe descriptor.
        # Kill any remaining members of the private process group as well.
        if os.name == "posix":
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
        elif proc.poll() is None:
            try:
                proc.kill()
            except OSError:
                pass
        try:
            proc.wait(timeout=3)
        except (OSError, subprocess.TimeoutExpired):
            pass

    def _run_bounded(
        self,
        argv: list[str],
        timeout: int,
        *,
        combine_stderr: bool = False,
    ) -> _CapturedProcess:
        """Run without a shell and cap retained output while it is produced."""
        try:
            proc = subprocess.Popen(
                argv,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT if combine_stderr else subprocess.PIPE,
                env=self._environment(),
                start_new_session=(os.name == "posix"),
                close_fds=True,
            )
        except OSError as exc:
            raise LiquidMetalError(f"Could not start {Path(argv[0]).name}: {exc}", "spawn-failed") from exc

        stdout_state: dict[str, object] = {}
        stderr_state: dict[str, object] = {}

        def close_pipes() -> None:
            for pipe in (proc.stdout, proc.stderr):
                if pipe is not None:
                    try:
                        pipe.close()
                    except OSError:
                        pass

        assert proc.stdout is not None
        readers = [
            threading.Thread(
                target=self._drain,
                args=(proc.stdout, self.MAX_OUTPUT, stdout_state),
                name="liquidmetal-stdout",
                daemon=True,
            )
        ]
        if not combine_stderr:
            assert proc.stderr is not None
            readers.append(threading.Thread(
                target=self._drain,
                args=(proc.stderr, self.MAX_ERROR_OUTPUT, stderr_state),
                name="liquidmetal-stderr",
                daemon=True,
            ))

        for reader in readers:
            reader.start()

        try:
            returncode = proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired as exc:
            self._terminate(proc)
            for reader in readers:
                reader.join(timeout=3)
            close_pipes()
            raise LiquidMetalError("Ingot timed out before the operation completed.", "timeout") from exc
        except BaseException:
            self._terminate(proc)
            for reader in readers:
                reader.join(timeout=3)
            close_pipes()
            raise

        for reader in readers:
            reader.join(timeout=3)
        if any(reader.is_alive() for reader in readers):
            self._terminate(proc)
            for reader in readers:
                reader.join(timeout=3)
            if any(reader.is_alive() for reader in readers):
                close_pipes()
                raise LiquidMetalError(
                    "Ingot left an output process running after it exited.",
                    "orphaned-output-process",
                )
        close_pipes()

        stdout = stdout_state.get("data", b"")
        stderr = stderr_state.get("data", b"")
        if combine_stderr:
            stderr = b""
            stderr_truncated = False
        else:
            stderr_truncated = bool(stderr_state.get("truncated", False))

        return _CapturedProcess(
            returncode=returncode,
            stdout=stdout if isinstance(stdout, bytes) else b"",
            stderr=stderr if isinstance(stderr, bytes) else b"",
            stdout_truncated=bool(stdout_state.get("truncated", False)),
            stderr_truncated=stderr_truncated,
        )

    def _read(self, *arguments: str) -> str:
        if not Path(self.ingot_path).is_file():
            raise LiquidMetalError(f"Ingot was not found at {self.ingot_path}.", "ingot-missing")

        result = self._run_bounded([self.ingot_path, *arguments], self.READ_TIMEOUT)
        # stdout contains the structured package data and must be complete.
        # stderr is diagnostic only; retain a bounded tail and report it if
        # Ingot fails, but do not reject a valid response for verbose warnings.
        if result.stdout_truncated:
            raise LiquidMetalError(
                "Ingot returned more package data than LiquidMetal can safely process.",
                "output-too-large",
            )
        if result.returncode != 0:
            detail_bytes = result.stderr or result.stdout
            detail = detail_bytes.decode("utf-8", errors="replace")
            if result.stderr_truncated:
                detail = "[Earlier error output omitted.] " + detail
            detail = _clean_text(detail, 700)
            raise LiquidMetalError(detail or f"Ingot exited with status {result.returncode}.", "ingot-error")
        return result.stdout.decode("utf-8", errors="replace")

    def catalog(self) -> dict[str, str]:
        return parse_index_json(self._read("index"))

    def package_info(self, name: str, category: str = "other") -> Package:
        if not isinstance(name, str) or not PACKAGE_RE.fullmatch(name):
            raise LiquidMetalError("Invalid package name.", "invalid-package")
        return parse_package_info(self._read("info", name), name, category)

    def installed(self) -> list[tuple[str, str]]:
        return parse_installed_output(self._read("list"))

    def check_updates(
        self,
        on_progress: Callable[[int, int, str], None] | None = None,
    ) -> UpdateCheck:
        installed = self.installed()
        total = len(installed)
        checked = 0
        comparable: list[tuple[str, str, str]] = []
        errors: list[str] = []
        remote: dict[str, Package] = {}

        for name, current_version in installed:
            try:
                installed_version, installed_sha = parse_inspect_output(self._read("inspect", name), name)
                package = self.package_info(name)
                comparable.append((name, installed_version or current_version, installed_sha))
                remote[name] = package
            except LiquidMetalError as exc:
                errors.append(f"{name}: {exc}")
            finally:
                checked += 1
                if on_progress:
                    on_progress(checked, total, name)

        return UpdateCheck(
            updates=find_updates(comparable, remote),
            checked=checked,
            total=total,
            errors=tuple(errors),
            installed=tuple(installed),
        )

    def mutation_argv(self, action: str, name: str | None = None) -> list[str]:
        if action not in {"install", "remove", "update"}:
            raise LiquidMetalError("That package operation is not supported.", "invalid-action")
        if action == "update":
            if name is not None and (not isinstance(name, str) or not PACKAGE_RE.fullmatch(name)):
                raise LiquidMetalError("Invalid package name.", "invalid-package")
        elif name is None or not isinstance(name, str) or not PACKAGE_RE.fullmatch(name):
            raise LiquidMetalError("Choose a valid package first.", "invalid-package")

        argv = [self.ingot_path, action]
        if name is not None:
            argv.append(name)
        if self._is_root:
            return argv

        if (
            not self.pkexec_path
            or not Path(self.pkexec_path).is_absolute()
            or not Path(self.pkexec_path).is_file()
            or not os.access(self.pkexec_path, os.X_OK)
        ):
            raise LiquidMetalError(
                "The trusted Polkit executable is unavailable at /usr/bin/pkexec.",
                "pkexec-missing",
            )
        return [self.pkexec_path, *argv]

    def mutate(
        self,
        action: str,
        name: str | None = None,
        *,
        on_output: Callable[[str], None] | None = None,
    ) -> MutationResult:
        argv = self.mutation_argv(action, name)
        result = self._run_bounded(argv, self.MUTATION_TIMEOUT, combine_stderr=True)

        output = result.stdout.decode("utf-8", errors="replace")
        lines = [_clean_text(line, 4000) for line in output.splitlines()]
        lines = [line for line in lines if line][-500:]
        if result.stdout_truncated:
            lines.insert(0, "[Earlier output omitted to keep the activity log bounded.]")
        if on_output:
            for line in lines:
                on_output(line)

        return MutationResult(
            action=action,
            package=name,
            returncode=result.returncode,
            output="\n".join(lines),
        )


__all__ = [
    "INGOT_PATH",
    "PKEXEC_PATH",
    "IngotClient",
    "LiquidMetalError",
    "MutationResult",
    "Package",
    "UpdateCheck",
    "find_updates",
    "parse_index_json",
    "parse_inspect_output",
    "parse_installed_output",
    "parse_package_info",
]
