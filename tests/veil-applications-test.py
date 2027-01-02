import os
import stat
import tempfile
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "iso" / "veil" / "ui"))
import applications


class ApplicationDiscoveryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def write(self, name, data, mode=0o700):
        path = self.root / name
        path.write_bytes(data)
        path.chmod(mode)
        return str(path)

    def desktop(self, name, content):
        path = self.root / name
        path.write_text(content, encoding="utf-8")
        path.chmod(0o600)
        return str(path)

    def test_desktop_entry_is_parsed_without_shell(self):
        path = self.desktop("sample.desktop", "[Desktop Entry]\nType=Application\nName=Sample\nExec=/bin/echo hello\n")
        app = applications.parse_desktop_entry(path)
        self.assertEqual(app.kind, "desktop")
        self.assertEqual(app.argv, ("/bin/echo", "hello"))

    def test_hidden_desktop_entry_is_ignored(self):
        path = self.desktop("hidden.desktop", "[Desktop Entry]\nType=Application\nName=Hidden\nExec=/bin/true\nHidden=true\n")
        self.assertIsNone(applications.parse_desktop_entry(path))

    def test_nodisplay_entry_is_ignored(self):
        path = self.desktop("hidden.desktop", "[Desktop Entry]\nType=Application\nName=Hidden\nExec=/bin/true\nNoDisplay=true\n")
        self.assertIsNone(applications.parse_desktop_entry(path))

    def test_unknown_exec_field_code_is_rejected(self):
        with self.assertRaises(applications.ApplicationError):
            applications._desktop_exec("/bin/echo %Z")

    def test_supported_exec_field_code_is_retained(self):
        self.assertEqual(applications._desktop_exec("/bin/echo %f"), ("/bin/echo", "%f"))

    def test_malformed_exec_quotes_are_rejected(self):
        with self.assertRaises(applications.ApplicationError):
            applications._desktop_exec('/bin/echo "unterminated')

    def test_exec_does_not_expand_shell_operators(self):
        argv = applications._desktop_exec("/bin/echo hello;touch /tmp/no")
        self.assertEqual(argv[0], "/bin/echo")
        self.assertEqual(argv, ("/bin/echo", "hello;touch", "/tmp/no"))

    def test_desktop_entry_must_be_regular(self):
        path = self.desktop("entry.desktop", "[Desktop Entry]\nType=Application\nName=Sample\nExec=/bin/true\n")
        link = self.root / "link.desktop"
        link.symlink_to(path)
        with self.assertRaises(applications.ApplicationError):
            applications.parse_desktop_entry(str(link))

    def test_desktop_entry_size_is_bounded(self):
        path = self.desktop("large.desktop", "[Desktop Entry]\n" + "#" * (applications.MAX_DESKTOP_BYTES + 1))
        with self.assertRaises(applications.ApplicationError):
            applications.parse_desktop_entry(path)

    def test_elf_binary_is_classified(self):
        path = self.write("program", b"\x7fELF" + b"\x00" * 100)
        self.assertEqual(applications.inspect_executable(path).kind, "elf")

    def test_appimage_type2_is_classified(self):
        header = bytearray(b"\x7fELF" + b"\x00" * 32)
        header[8:11] = b"AI\x02"
        path = self.write("program.AppImage", bytes(header))
        self.assertEqual(applications.inspect_executable(path).kind, "appimage")

    def test_script_is_classified(self):
        path = self.write("program.py", b"#!/usr/bin/python3\nprint('ok')\n")
        self.assertEqual(applications.inspect_executable(path).kind, "script")

    def test_non_executable_is_rejected(self):
        path = self.write("program", b"\x7fELF" + b"\x00" * 100, 0o600)
        with self.assertRaises(applications.ApplicationError):
            applications.inspect_executable(path)

    def test_symlink_executable_is_rejected(self):
        target = self.write("target", b"\x7fELF" + b"\x00" * 100)
        link = self.root / "link"
        link.symlink_to(target)
        with self.assertRaises(applications.ApplicationError):
            applications.inspect_executable(str(link))

    def test_setuid_executable_is_rejected(self):
        path = self.write("program", b"\x7fELF" + b"\x00" * 100, 0o4700)
        with self.assertRaises(applications.ApplicationError):
            applications.inspect_executable(path)

    def test_unknown_file_type_is_rejected(self):
        path = self.write("text", b"not executable")
        with self.assertRaises(applications.ApplicationError):
            applications.inspect_executable(path)

    def test_empty_or_oversized_exec_rejected(self):
        for value in ("", "/bin/true " + "x" * 9000):
            with self.assertRaises(applications.ApplicationError):
                applications._desktop_exec(value)

    def test_discovery_returns_sorted_apps(self):
        root = self.root / "applications"
        root.mkdir()
        for filename in ("z.desktop", "a.desktop"):
            (root / filename).write_text("[Desktop Entry]\nType=Application\nName=" + filename + "\nExec=/bin/true\n", encoding="utf-8")
        found = applications.discover_desktop_entries(data_home=str(self.root), data_dirs=[])
        self.assertEqual([item.app_id for item in found], ["a.desktop", "z.desktop"])

    def test_nested_desktop_ids_are_unique_and_freedesktop_style(self):
        root = self.root / "applications"
        nested = root / "utilities"
        nested.mkdir(parents=True)
        (nested / "sample.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Nested\nExec=/bin/true\n",
            encoding="utf-8",
        )
        found = applications.discover_desktop_entries(data_home=str(self.root), data_dirs=[])
        self.assertEqual(found[0].app_id, "utilities-sample.desktop")

    def test_missing_tryexec_hides_entry(self):
        path = self.desktop("missing.desktop", "[Desktop Entry]\nType=Application\nName=Missing\nExec=/bin/true\nTryExec=missing-copper-veil-test\n")
        self.assertIsNone(applications.parse_desktop_entry(path))

    def test_invalid_type_is_ignored(self):
        path = self.desktop("link.desktop", "[Desktop Entry]\nType=Link\nName=Link\nURL=https://example.invalid\n")
        self.assertIsNone(applications.parse_desktop_entry(path))


if __name__ == "__main__":
    unittest.main(verbosity=2)



