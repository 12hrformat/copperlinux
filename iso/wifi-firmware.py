#!/usr/bin/env python3
"""Stage firmware declared by built-in wireless drivers into the initramfs.

The kernel has no loadable modules in Copper, so wireless drivers probe before
the live initramfs has mounted the real root filesystem.  Firmware must be
inside the initramfs and under the exact name the kernel asks for; compressed
firmware keeps its .zst or .xz suffix because the firmware loader tries those
suffixes itself.  Metadata comes from the freshly built kernel's
modules.builtin.modinfo so a driver can only ask for firmware this build
knows about.

Only Python's standard library is used: the helper runs on the build host.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import shutil
import stat
import sys
from pathlib import Path

WIRELESS_PREFIXES = ("drivers/net/wireless/", "net/wireless/")
COMPRESSED_SUFFIXES = ("", ".zst", ".xz")

# Only hardware-independent firmware is mandatory. Chipset firmware is
# discovered from the built-in drivers' modules.builtin.modinfo metadata.
CRITICAL_FIRMWARE = (
    "regulatory.db",
    "regulatory.db.p7s",
)


class FirmwareError(Exception):
    """A malformed input or incomplete firmware selection."""


def validate_relative(name: str) -> str:
    """Validate a firmware path as a safe relative path inside a firmware root."""

    if not isinstance(name, str) or not name:
        raise FirmwareError("empty firmware name")
    if name.startswith("/"):
        raise FirmwareError(f"firmware name is absolute: {name!r}")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in name):
        raise FirmwareError(f"firmware name contains control characters: {name!r}")
    parts = name.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise FirmwareError(f"firmware name has an unsafe path component: {name!r}")
    return name


def parse_modinfo(path: Path) -> tuple[dict[str, str], dict[str, list[str]]]:
    """Read NUL-separated modules.builtin.modinfo records."""

    try:
        raw = path.read_bytes()
    except OSError as exc:
        raise FirmwareError(f"cannot read {path}: {exc}") from exc
    if not raw:
        raise FirmwareError(f"metadata file is empty: {path}")

    records = raw.split(b"\0")
    if records and records[-1] == b"":
        records.pop()
    if not records:
        raise FirmwareError(f"metadata file has no records: {path}")

    files: dict[str, str] = {}
    firmware: dict[str, list[str]] = {}
    for index, raw_record in enumerate(records, 1):
        if not raw_record:
            raise FirmwareError(f"metadata record {index} is empty")
        try:
            record = raw_record.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise FirmwareError(f"metadata record {index} is not UTF-8") from exc
        if "=" not in record:
            raise FirmwareError(f"metadata record {index} has no '='")
        key, value = record.split("=", 1)
        if key.count(".") != 1:
            raise FirmwareError(f"metadata record {index} key is not module.field: {key!r}")
        module, field = key.split(".", 1)
        if not module or not field:
            raise FirmwareError(f"metadata record {index} has an empty key part: {key!r}")
        if any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in key):
            raise FirmwareError(f"metadata record {index} has an unsafe key: {key!r}")
        if field == "file":
            if module in files and files[module] != value:
                raise FirmwareError(f"conflicting file records for module {module}")
            files[module] = value
        elif field == "firmware":
            if not value:
                raise FirmwareError(f"module {module} declares an empty firmware name")
            firmware.setdefault(module, []).append(value)

    if not files:
        raise FirmwareError(f"metadata file has no module.file records: {path}")
    return files, firmware


def resolve_regular(root_real: Path, rel: str) -> Path | None:
    """Resolve a relative path inside root; return only a contained regular file."""

    candidate = root_real / rel
    try:
        real = candidate.resolve(strict=True)
        real.relative_to(root_real)
    except (OSError, RuntimeError, ValueError):
        return None
    try:
        mode = real.stat().st_mode
    except OSError:
        return None
    if not stat.S_ISREG(mode):
        return None
    return real


def find_exact(roots: list[Path], name: str) -> tuple[str, Path] | None:
    for root in roots:
        for suffix in COMPRESSED_SUFFIXES:
            rel = name + suffix
            real = resolve_regular(root, rel)
            if real is not None:
                return rel, real
    return None


def find_wildcard(roots: list[Path], pattern: str) -> list[tuple[str, Path]]:
    selected: dict[str, Path] = {}
    for root in roots:
        for suffix in COMPRESSED_SUFFIXES:
            target_pattern = pattern + suffix
            for match in sorted(glob.iglob(str(root / target_pattern), recursive=False)):
                match_path = Path(match)
                try:
                    rel = match_path.relative_to(root).as_posix()
                except ValueError:
                    continue
                validate_relative(rel)
                if rel in selected:
                    continue
                real = resolve_regular(root, rel)
                if real is None:
                    continue
                selected[rel] = real
    return [(rel, selected[rel]) for rel in sorted(selected)]


def copy_payload(dest: Path, rel: str, source: Path) -> int:
    """Copy one firmware file with fixed safe permissions and return its size."""

    if dest.is_symlink():
        raise FirmwareError(f"destination firmware root is a symlink: {dest}")
    try:
        dest.mkdir(mode=0o755, parents=True, exist_ok=True)
    except OSError as exc:
        raise FirmwareError(f"cannot create destination {dest}: {exc}") from exc
    if not dest.is_dir():
        raise FirmwareError(f"destination firmware root is not a directory: {dest}")

    parts = Path(rel).parts
    current = dest
    for part in parts[:-1]:
        current = current / part
        if current.is_symlink():
            raise FirmwareError(f"destination component is a symlink: {current}")
        if not current.exists():
            try:
                current.mkdir(mode=0o755)
            except OSError as exc:
                raise FirmwareError(f"cannot create directory {current}: {exc}") from exc
        elif not current.is_dir():
            raise FirmwareError(f"destination component is not a directory: {current}")

    target = dest / rel
    if target.is_symlink() or (target.exists() and not target.is_file()):
        raise FirmwareError(f"destination path is not a regular file: {target}")
    try:
        shutil.copyfile(source, target)
        os.chmod(target, 0o644)
        return target.stat().st_size
    except OSError as exc:
        raise FirmwareError(f"cannot copy {source} to {target}: {exc}") from exc


def stage_firmware(
    modinfo: Path,
    root_paths: list[Path],
    dest: Path,
    report_path: Path | None = None,
) -> dict[str, object]:
    files, firmware = parse_modinfo(modinfo)

    roots: list[Path] = []
    for root in root_paths:
        try:
            real = root.resolve(strict=True)
        except OSError as exc:
            raise FirmwareError(f"firmware root is unavailable: {root}: {exc}") from exc
        if not real.is_dir():
            raise FirmwareError(f"firmware root is not a directory: {root}")
        roots.append(real)
    if not roots:
        raise FirmwareError("no firmware roots were supplied")

    wireless_modules = {
        module for module, source in files.items() if source.startswith(WIRELESS_PREFIXES)
    }
    if not wireless_modules:
        raise FirmwareError(
            "metadata has no built-in wireless modules under "
            + " or ".join(WIRELESS_PREFIXES)
        )
    declared = sorted(
        {name for module in wireless_modules for name in firmware.get(module, [])}
    )
    if not declared:
        raise FirmwareError("built-in wireless modules declare no firmware")

    selected: dict[str, Path] = {}
    missing: list[str] = []

    # The regulatory database and its signature are image-wide inputs, not
    # module firmware declarations. cfg80211 commonly declares regulatory.db
    # but does not declare regulatory.db.p7s in modules.builtin.modinfo.
    # Add both when present; the common missing_critical check below fails
    # closed if either is absent.
    for critical in CRITICAL_FIRMWARE:
        hit = find_exact(roots, critical)
        if hit is not None:
            rel, source = hit
            selected.setdefault(rel, source)

    for name in declared:
        validate_relative(name)
        if any(ch in name for ch in "*?["):
            hits = find_wildcard(roots, name)
            if not hits:
                missing.append(name)
            for rel, source in hits:
                selected.setdefault(rel, source)
        else:
            hit = find_exact(roots, name)
            if hit is None:
                missing.append(name)
            else:
                rel, source = hit
                validate_relative(rel)
                selected.setdefault(rel, source)

    if not selected:
        raise FirmwareError("no declared wireless firmware exists in the firmware roots")

    satisfied: set[str] = set()
    for rel in selected:
        for critical in CRITICAL_FIRMWARE:
            if rel in tuple(critical + suffix for suffix in COMPRESSED_SUFFIXES):
                satisfied.add(critical)
    missing_critical = [critical for critical in CRITICAL_FIRMWARE if critical not in satisfied]
    if missing_critical:
        raise FirmwareError(
            "required wireless firmware is missing: " + ", ".join(missing_critical)
        )

    copied: dict[str, int] = {}
    for rel in sorted(selected):
        copied[rel] = copy_payload(dest, rel, selected[rel])

    report: dict[str, object] = {
        "modules": len(wireless_modules),
        "declared": len(declared),
        "missing": missing,
        "copied": len(copied),
        "bytes": sum(copied.values()),
        "files": sorted(copied),
    }
    if report_path is not None:
        try:
            report_path.parent.mkdir(parents=True, exist_ok=True)
            report_path.write_text(
                json.dumps(report, indent=2, sort_keys=True) + "\n",
                encoding="utf-8",
            )
        except OSError as exc:
            raise FirmwareError(f"cannot write report {report_path}: {exc}") from exc
    return report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--modinfo", required=True, type=Path)
    parser.add_argument(
        "--firmware-root",
        action="append",
        required=True,
        dest="roots",
        type=Path,
        help="firmware root searched in order; may be repeated",
    )
    parser.add_argument("--dest", required=True, type=Path)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args(argv)

    try:
        report = stage_firmware(args.modinfo, args.roots, args.dest, args.report)
    except FirmwareError as exc:
        print(f"wifi-firmware: {exc}", file=sys.stderr)
        return 1
    print(
        "wifi-firmware: staged {copied} files ({bytes} bytes) for {modules} "
        "built-in wireless modules; {missing} declared names unavailable".format(
            copied=report["copied"],
            bytes=report["bytes"],
            modules=report["modules"],
            missing=len(report["missing"]),  # type: ignore[arg-type]
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
