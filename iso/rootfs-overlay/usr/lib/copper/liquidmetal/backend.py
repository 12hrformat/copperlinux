"""Safe, testable adapter between LiquidMetal and Copper's Ingot package manager.

The UI never parses shell command output itself and never invokes a shell.
Read operations use Ingot's signature-verifying commands; mutations are handed
back to Ingot, which remains the only component allowed to change the system.
"""
from __future__ import annotations

from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
from typing import Callable, Iterable

PACKAGE_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}\Z")
SHA256_RE = re.compile(r"[a-fA-F0-9]{64}\Z")
VERSION_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.+:~_-]{0,127}\Z")
SAFE_TEXT_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")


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
    errors: tuple[str, ...]


def _clean_text(value: object, limit: int = 500) -> str:
    if not isinstance(value, str):
        return ""
    value = SAFE_TEXT_RE.sub("", value).strip()
    return value[:limit]


def parse_index_json(raw: str) -> dict[str, str]:
    """Validate the simple name -> category object returned by `ingot index`."""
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
        category = _clean_text(category, 64) or "other"
        result[name] = category
    if not result:
        raise LiquidMetalError("The verified package index contains no usable packages.", "empty-index")
    return result


def parse_package_info(raw: str, expected_name: str, category: str = "other") -> Package:
    """Validate one package page returned by `ingot info`."""
    if not PACKAGE_RE.fullmatch(expected_name):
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
    depends = tuple(
        item for item in raw_depends
        if isinstance(item, str) and PACKAGE_RE.fullmatch(item)
    )[:128]
    return Package(
        name=name,
        category=_clean_text(value.get("category"), 64) or category,
        version=version,
        description=_clean_text(value.get("description") or value.get("summary"), 500),
        size=size,
        depends=depends,
        sha256=digest.lower(),
    )


def parse_installed_output(raw: str) -> list[tuple[str, str]]:
    """Parse the stable two-column output of `ingot list`."""
    packages: list[tuple[str, str]] = []
    seen: set[str] = set()
    for line in raw.splitlines():
        line = line.strip()
        if not line or line.lower().startswith("ingot:"):
            continue
        fields = line.split(None, 1)
        if len(fields) != 2:
            continue
        name, version = fields
        if PACKAGE_RE.fullmatch(name) and VERSION_RE.fullmatch(version) and name not in seen:
            packages.append((name, version))
            seen.add(name)
    return sorted(packages, key=lambda item: item[0].casefold())


def parse_inspect_output(raw: str, expected_name: str) -> tuple[str, str]:
    """Extract the installed version and digest from `ingot inspect`."""
    version = ""
    digest = ""
    for line in raw.splitlines():
        line = line.strip()
        match = re.match(r"^ingot:\s+([^\s]+)\s+([^\s]+)$", line)
        if match and match.group(1) == expected_name:
            version = match.group(2)
        match = re.match(r"^sha256:\s*([a-fA-F0-9]{64})$", line)
        if match:
            digest = match.group(1).lower()
    if not version or not VERSION_RE.fullmatch(version) or not digest:
        raise LiquidMetalError(f"Installed record for {expected_name} is missing or damaged.", "bad-installed-record")
    return version, digest


def find_updates(
    installed: Iterable[tuple[str, str, str]],
    remote: dict[str, Package],
) -> tuple[Package, ...]:
    """Return installed packages whose verified payload digest changed."""
    updates = []
    for name, current_version, current_sha in installed:
        package = remote.get(name)
        if package is None:
            continue
        # Ingot's updater intentionally keys replacement on the verified
        # payload SHA, not the display version. Reporting a version-only bump
        # would offer an Update button that Ingot correctly treats as a no-op.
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

    def __init__(
        self,
        ingot_path: str | Path = "/usr/bin/ingot",
        pkexec_path: str | Path | None = None,
        *,
        is_root: bool | None = None,
    ) -> None:
        self.ingot_path = str(ingot_path)
        self.pkexec_path = str(pkexec_path) if pkexec_path else shutil.which("pkexec")
        self._is_root = (hasattr(os, "geteuid") and os.geteuid() == 0) if is_root is None else is_root

    @staticmethod
    def _environment() -> dict[str, str]:
        # Ingot is a privileged package writer. Give it a deliberately small
        # environment so PATH, loader, Python and test overrides from the GUI
        # session cannot influence the privileged process. Repository trust
        # settings come only from Ingot's root-owned /etc/ingot.conf.
        return {
            "PATH": "/usr/sbin:/usr/bin:/sbin:/bin",
            "LC_ALL": "C",
            "LANG": "C",
        }

    def _read(self, *arguments: str) -> str:
        if not Path(self.ingot_path).is_file():
            raise LiquidMetalError("Ingot is not installed at /usr/bin/ingot.", "ingot-missing")
        try:
            result = subprocess.run(
                [self.ingot_path, *arguments],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
                env=self._environment(),
                timeout=self.READ_TIMEOUT,
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            raise LiquidMetalError("Ingot timed out while contacting the signed repository.", "timeout") from exc
        except OSError as exc:
            raise LiquidMetalError(f"Could not start Ingot: {exc}", "ingot-unavailable") from exc
        if len(result.stdout) > self.MAX_OUTPUT or len(result.stderr) > self.MAX_OUTPUT:
            raise LiquidMetalError("Ingot returned more data than LiquidMetal can safely display.", "output-too-large")
        if result.returncode != 0:
            detail = _clean_text(result.stderr or result.stdout, 700)
            raise LiquidMetalError(detail or f"Ingot exited with status {result.returncode}.", "ingot-error")
        return result.stdout

    def catalog(self) -> dict[str, str]:
        return parse_index_json(self._read("index"))

    def package_info(self, name: str, category: str = "other") -> Package:
        if not PACKAGE_RE.fullmatch(name):
            raise LiquidMetalError("Invalid package name.", "invalid-package")
        return parse_package_info(self._read("info", name), name, category)

    def installed(self) -> list[tuple[str, str]]:
        return parse_installed_output(self._read("list"))

    def check_updates(self) -> UpdateCheck:
        installed = self.installed()
        checked: list[tuple[str, str, str]] = []
        errors: list[str] = []
        remote: dict[str, Package] = {}
        for name, current_version in installed:
            try:
                installed_version, installed_sha = parse_inspect_output(self._read("inspect", name), name)
                current_version = installed_version or current_version
                package = self.package_info(name)
                checked.append((name, current_version, installed_sha))
                remote[name] = package
            except LiquidMetalError as exc:
                errors.append(f"{name}: {exc}")
        return UpdateCheck(
            updates=find_updates(checked, remote),
            checked=len(checked),
            errors=tuple(errors),
        )

    def mutation_argv(self, action: str, name: str | None = None) -> list[str]:
        if action not in {"install", "remove", "update"}:
            raise LiquidMetalError("That package operation is not supported.", "invalid-action")
        if action == "update":
            if name is not None and not PACKAGE_RE.fullmatch(name):
                raise LiquidMetalError("Invalid package name.", "invalid-package")
        elif name is None or not PACKAGE_RE.fullmatch(name):
            raise LiquidMetalError("Choose a valid package first.", "invalid-package")
        argv = [self.ingot_path, action]
        if name is not None:
            argv.append(name)
        if self._is_root:
            return argv
        if not self.pkexec_path or not Path(self.pkexec_path).is_file():
            raise LiquidMetalError("The Polkit authentication tool (pkexec) is unavailable.", "pkexec-missing")
        return [self.pkexec_path, *argv]

    def mutate(
        self,
        action: str,
        name: str | None = None,
        *,
        on_output: Callable[[str], None] | None = None,
    ) -> MutationResult:
        argv = self.mutation_argv(action, name)
        # A temporary file avoids a pipe deadlock and prevents unbounded
        # stdout accumulation while a long transaction runs.
        with tempfile.TemporaryFile(mode="w+b") as output_file:
            try:
                proc = subprocess.Popen(
                    argv,
                    stdin=subprocess.DEVNULL,
                    stdout=output_file,
                    stderr=subprocess.STDOUT,
                    env=self._environment(),
                    start_new_session=(os.name == "posix"),
                    close_fds=True,
                )
            except OSError as exc:
                raise LiquidMetalError(f"Could not start the package operation: {exc}", "spawn-failed") from exc

            try:
                returncode = proc.wait(timeout=self.MUTATION_TIMEOUT)
            except subprocess.TimeoutExpired as exc:
                self._terminate(proc)
                raise LiquidMetalError("The package operation exceeded its 30-minute safety limit.", "timeout") from exc
            except BaseException:
                self._terminate(proc)
                raise

            output_file.flush()
            output_size = output_file.tell()
            truncated = output_size > self.MAX_OUTPUT
            output_file.seek(max(0, output_size - self.MAX_OUTPUT))
            stdout = output_file.read(self.MAX_OUTPUT).decode("utf-8", errors="replace")

        output = [_clean_text(line, 4000) for line in stdout.splitlines()]
        output = [line for line in output if line][-500:]
        if truncated:
            output.insert(0, "[Earlier output omitted to keep the activity log bounded.]")
        if on_output:
            for line in output:
                on_output(line)
        return MutationResult(
            action=action,
            package=name,
            returncode=returncode,
            output="\n".join(output),
        )

    @staticmethod
    def _terminate(proc: subprocess.Popen[bytes]) -> None:
        if proc.poll() is not None:
            return
        try:
            if os.name == "posix":
                os.killpg(proc.pid, signal.SIGTERM)
            else:
                proc.terminate()
            proc.wait(timeout=3)
        except (OSError, subprocess.TimeoutExpired):
            try:
                if os.name == "posix":
                    os.killpg(proc.pid, signal.SIGKILL)
                else:
                    proc.kill()
            except OSError:
                pass
            try:
                proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                pass
