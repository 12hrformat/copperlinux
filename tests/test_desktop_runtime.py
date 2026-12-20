import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
CHECK = REPO / "iso/check-runtime-libs.py"
OVERLAY = REPO / "iso/rootfs-overlay"


class DesktopRuntimeTests(unittest.TestCase):
    def test_fastfetch_defaults(self):
        config = OVERLAY / "etc/xdg/fastfetch/config.jsonc"
        text = "\n".join(line for line in config.read_text(encoding="utf-8").splitlines()
                         if not line.lstrip().startswith("//"))
        logo = json.loads(text)["logo"]
        self.assertEqual(logo["type"], "file")
        self.assertEqual(logo["source"], "/usr/share/copper/fastfetch-logo.txt")
        self.assertTrue((OVERLAY / logo["source"].lstrip("/")).read_text().strip())

    def test_hyprland_runtime_manifest_matches_lock(self):
        archives = {}
        lock = REPO / "iso/hyprland-runtime.lock"
        for line in lock.read_text(encoding="utf-8").splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            archive, digest, url = line.split()
            self.assertNotIn(archive, archives)
            self.assertRegex(digest, r"^[0-9a-f]{64}$")
            self.assertTrue(url.startswith("https://"))
            self.assertEqual(url.rsplit("/", 1)[-1], archive)
            archives[archive] = digest
        self.assertTrue(archives)
        packages = {}
        manifest = OVERLAY / "usr/share/copper/hyprland-runtime.packages"
        for line in manifest.read_text(encoding="utf-8").splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            package, probe = line.split()
            self.assertNotIn(package, packages)
            self.assertTrue(probe.startswith("/"))
            self.assertTrue(any(a == package or a.startswith(package + "-") for a in archives),
                            f"no locked payload for runtime package {package}")
            packages[package] = probe
        self.assertTrue(packages)
        matched = {a for package in packages for a in archives
                   if a == package or a.startswith(package + "-")}
        self.assertEqual(set(archives) - matched,
                         {"hyprland-0.57.2-1ppa3.tar.gz"})

    def test_desktop_apps_are_staged_for_offline_start(self):
        locked = {}
        for lock in ("hyprland-runtime.lock", "desktop-apps.lock"):
            for line in (REPO / "iso" / lock).read_text(encoding="utf-8").splitlines():
                if not line.strip() or line.lstrip().startswith("#"):
                    continue
                archive, digest, url = line.split()
                self.assertNotIn(archive, locked)
                self.assertRegex(digest, r"^[0-9a-f]{64}$")
                self.assertTrue(url.startswith("https://"))
                self.assertEqual(url.rsplit("/", 1)[-1], archive)
                locked[archive] = digest
        for desktop in ("niri-apps", "xfce-apps"):
            for line in (OVERLAY / "etc/copper" / desktop).read_text().splitlines():
                fields = line.split()
                if len(fields) == 3 and not fields[0].startswith("#") and fields[2] == "ingot":
                    self.assertTrue(any(a.startswith(fields[0] + "-") for a in locked),
                                    f"{desktop}: {fields[0]} is not staged")

    @unittest.skipUnless(shutil.which("cc") and shutil.which("readelf") and os.name == "posix",
                         "requires a Linux compiler and readelf")
    def test_indirect_dependencies_and_image_symlinks(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            lib = root / "usr/lib/x86_64-linux-gnu"
            lib.mkdir(parents=True)
            (root / "usr/bin").mkdir()
            (root / "second.c").write_text("int second(void) { return 1; }")
            (root / "first.c").write_text("extern int second(void); int first(void) { return second(); }")
            (root / "main.c").write_text("extern int first(void); int entry(void) { return first(); }")
            def cc(*args):
                subprocess.run(["cc", *map(str, args)], check=True, capture_output=True)
            cc("-nostdlib", "-fPIC", "-shared", "-Wl,-soname,libsecond.so.1",
               root / "second.c", "-o", lib / "libsecond.so.1.real")
            second_link = lib / "libsecond.so.1"
            second_link.symlink_to("libsecond.so.1.real")
            cc("-nostdlib", "-fPIC", "-shared", "-Wl,-soname,libfirst.so.1",
               root / "first.c", "-L" + str(lib), "-l:libsecond.so.1.real",
               "-o", lib / "libfirst.so.1")
            cc("-nostdlib", "-Wl,--no-dynamic-linker,-e,entry", root / "main.c",
               "-L" + str(lib), "-l:libfirst.so.1", "-Wl,-rpath-link," + str(lib),
               "-o", root / "usr/bin/demo")
            second_link.unlink()
            second_link.symlink_to("/usr/lib/x86_64-linux-gnu/libsecond.so.1.real")
            def check(*args):
                return subprocess.run(["python3", str(CHECK), "--root", str(root),
                                       *args, "/usr/bin/demo"], capture_output=True, text=True)
            self.assertEqual(check().returncode, 0)
            (lib / "libsecond.so.1.real").unlink()
            result = check()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("libsecond.so.1", result.stderr)
            result = check("--require", "libmissing-dlopen.so.0")
            self.assertIn("libmissing-dlopen.so.0", result.stderr)


if __name__ == "__main__":
    unittest.main()
