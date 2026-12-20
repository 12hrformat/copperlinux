#!/usr/bin/env python3
"""Check ELF runtime dependencies against a staged root filesystem."""
import argparse
import os
import posixpath
import re
import subprocess
import sys
from pathlib import Path


def rooted(root, name):
    """Resolve image symlinks within the image, including absolute links."""
    parts = posixpath.normpath("/" + name.lstrip("/")).split("/")[1:]
    resolved = []
    links = 0
    while parts:
        part = parts.pop(0)
        if part in ("", "."):
            continue
        if part == "..":
            if resolved:
                resolved.pop()
            continue
        path = root.joinpath(*resolved, part)
        if path.is_symlink():
            links += 1
            if links > 40:
                return None
            target = os.readlink(path)
            if target.startswith("/"):
                resolved = []
            parts = target.split("/") + parts
        else:
            resolved.append(part)
    path = root.joinpath(*resolved)
    return path if path.is_file() else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--require", action="append", default=[],
                        help="library loaded at runtime with dlopen")
    parser.add_argument("binaries", nargs="+")
    args = parser.parse_args()
    root = args.root.resolve()
    dirs = ["/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu",
            "/lib64", "/usr/lib64", "/lib", "/usr/lib",
            "/usr/local/lib"]
    errors = []
    pending = []
    seen = set()

    def find_lib(name, search, owner):
        candidates = [name] if "/" in name else [
            posixpath.join(d, name) for d in search]
        for candidate in candidates:
            path = rooted(root, candidate)
            if path:
                pending.append((candidate, path))
                return
        errors.append(f"{owner}: missing {name}")

    for binary in args.binaries:
        path = rooted(root, binary)
        if path:
            pending.append((binary, path))
        else:
            errors.append(f"missing executable {binary}")
    for lib in args.require:
        find_lib(lib, dirs, "runtime")

    while pending:
        name, path = pending.pop()
        if path in seen:
            continue
        seen.add(path)
        try:
            result = subprocess.run(["readelf", "-d", "-l", str(path)],
                                    capture_output=True, text=True,
                                    env={**os.environ, "LC_ALL": "C"})
        except FileNotFoundError:
            print("runtime check: readelf is required", file=sys.stderr)
            return 1
        if result.returncode:
            errors.append(f"{name}: readelf could not read ELF")
            continue
        output = result.stdout
        interp = re.search(r"Requesting program interpreter: ([^\]]+)", output)
        if interp and not rooted(root, interp.group(1)):
            errors.append(f"{name}: missing interpreter {interp.group(1)}")
        search = []
        for entry in re.findall(r"\((?:RUNPATH|RPATH)\).*?\[([^\]]*)\]", output):
            for directory in entry.split(":"):
                directory = directory.replace("${ORIGIN}", posixpath.dirname(name))
                directory = directory.replace("$ORIGIN", posixpath.dirname(name))
                if directory.startswith("/"):
                    search.append(directory)
        for lib in re.findall(r"\(NEEDED\).*?\[([^\]]+)\]", output):
            find_lib(lib, search + dirs, name)
    if errors:
        print("\n".join(dict.fromkeys(errors)), file=sys.stderr)
        return 1
    print(f"runtime libraries: {len(seen)} ELF files resolve")
    return 0


if __name__ == "__main__":
    sys.exit(main())
