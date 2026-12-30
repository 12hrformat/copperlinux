from __future__ import annotations

import os
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BACKEND = ROOT / "iso/rootfs-overlay/usr/lib/copper/liquidmetal"
import sys
sys.path.insert(0, str(BACKEND))

from backend import (  # noqa: E402
    IngotClient,
    LiquidMetalError,
    find_updates,
    parse_index_json,
    parse_inspect_output,
    parse_installed_output,
    parse_package_info,
)


DIGEST_A = "a" * 64
DIGEST_B = "b" * 64


class CatalogTests(unittest.TestCase):
    def test_index_parses_signed_index_shape(self) -> None:
        index = parse_index_json('{"neovim":"developer","mpv":"multimedia"}')
        self.assertEqual(index, {"neovim": "developer", "mpv": "multimedia"})

    def test_index_rejects_invalid_or_empty_catalog(self) -> None:
        for raw in ("not json", "[]", "{}", '{"../escape":"other"}'):
            with self.subTest(raw=raw), self.assertRaises(LiquidMetalError):
                parse_index_json(raw)

    def test_index_drops_invalid_records_but_keeps_valid_ones(self) -> None:
        index = parse_index_json('{"good-tool":"system","../bad":"other","ignored":4}')
        self.assertEqual(index, {"good-tool": "system"})

    def test_package_metadata_is_identity_and_digest_checked(self) -> None:
        raw = (
            '{"name":"neovim","version":"0.9.5-6ubuntu2","category":"developer",'
            '"description":"Text editor","size":1024,"sha256":"' + DIGEST_A + '",'
            '"depends":["ncurses-base","bad/name"]}'
        )
        package = parse_package_info(raw, "neovim", "fallback")
        self.assertEqual(package.name, "neovim")
        self.assertEqual(package.version, "0.9.5-6ubuntu2")
        self.assertEqual(package.category, "developer")
        self.assertEqual(package.description, "Text editor")
        self.assertEqual(package.size, 1024)
        self.assertEqual(package.sha256, DIGEST_A)
        self.assertEqual(package.depends, ("ncurses-base",))

    def test_package_metadata_rejects_mismatched_identity_or_bad_hash(self) -> None:
        wrong_name = '{"name":"other","version":"1.0","sha256":"' + DIGEST_A + '"}'
        bad_hash = '{"name":"neovim","version":"1.0","sha256":"not-a-hash"}'
        for raw in (wrong_name, bad_hash, "[]"):
            with self.subTest(raw=raw), self.assertRaises(LiquidMetalError):
                parse_package_info(raw, "neovim")

    def test_package_metadata_bounds_size_and_description(self) -> None:
        raw = (
            '{"name":"alpha","version":"1.0","sha256":"' + DIGEST_A +
            '","size":99999999999,"description":"' + ("x" * 900) + '"}'
        )
        package = parse_package_info(raw, "alpha")
        self.assertIsNone(package.size)
        self.assertLessEqual(len(package.description), 500)


class InstalledStateTests(unittest.TestCase):
    def test_installed_list_parses_and_sorts(self) -> None:
        result = parse_installed_output("mpv 0.37.0\nneovim 0.9.5\ningot: nothing installed\n")
        self.assertEqual(result, [("mpv", "0.37.0"), ("neovim", "0.9.5")])

    def test_inspect_extracts_version_and_sha(self) -> None:
        raw = "ingot: neovim 0.9.5\n  url: https://example.invalid/pkg\n  sha256: " + DIGEST_A
        self.assertEqual(parse_inspect_output(raw, "neovim"), ("0.9.5", DIGEST_A))

    def test_inspect_rejects_damaged_record(self) -> None:
        with self.assertRaises(LiquidMetalError):
            parse_inspect_output("ingot: neovim 0.9.5\n  sha256: broken", "neovim")

    def test_update_detection_compares_version_and_digest(self) -> None:
        remote = {
            "neovim": parse_package_info(
                '{"name":"neovim","version":"1.0","sha256":"' + DIGEST_B + '"}',
                "neovim",
                "developer",
            ),
            "mpv": parse_package_info(
                '{"name":"mpv","version":"2.0","sha256":"' + DIGEST_A + '"}',
                "mpv",
                "multimedia",
            ),
        }
        updates = find_updates(
            [("neovim", "0.9", DIGEST_A), ("mpv", "2.0", DIGEST_A)],
            remote,
        )
        self.assertEqual([package.name for package in updates], ["neovim"])
        self.assertTrue(updates[0].update_available)
        # Version-only changes with identical bytes are not updateable by
        # Ingot and must not produce a misleading Update action.
        version_only = parse_package_info(
            '{"name":"mpv","version":"9.0","sha256":"' + DIGEST_A + '"}',
            "mpv",
            "multimedia",
        )
        self.assertEqual(
            find_updates([("mpv", "1.0", DIGEST_A)], {"mpv": version_only}),
            (),
        )


class ClientSafetyTests(unittest.TestCase):
    def test_mutation_arguments_are_allowlisted_and_shell_free(self) -> None:
        client = IngotClient(ingot_path="/usr/bin/ingot", is_root=True)
        self.assertEqual(client.mutation_argv("install", "neovim"), ["/usr/bin/ingot", "install", "neovim"])
        self.assertEqual(client.mutation_argv("update"), ["/usr/bin/ingot", "update"])
        for action, name in (
            ("run", "neovim"),
            ("install", "../escape"),
            ("remove", "bad;touch-owned"),
            ("update", "../escape"),
        ):
            with self.subTest(action=action, name=name), self.assertRaises(LiquidMetalError):
                client.mutation_argv(action, name)

    def test_unprivileged_mutations_require_pkexec(self) -> None:
        client = IngotClient(ingot_path="/usr/bin/ingot", pkexec_path=None, is_root=False)
        client.pkexec_path = None
        with self.assertRaises(LiquidMetalError) as caught:
            client.mutation_argv("install", "neovim")
        self.assertEqual(caught.exception.code, "pkexec-missing")

    def test_mutation_runs_argv_without_shell_and_returns_result(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "fake-ingot"
            fake.write_text(
                "#!/bin/sh\nprintf 'operation: %s %s\\n' \"$1\" \"$2\"\nexit 0\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            client = IngotClient(ingot_path=str(fake), is_root=True)
            result = client.mutate("install", "neovim")
            self.assertTrue(result.ok)
            self.assertIn("operation: install neovim", result.output)

    def test_mutation_output_is_bounded_without_pipe_deadlock(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "noisy-ingot"
            fake.write_text(
                f"#!{sys.executable}\nimport sys\nsys.stdout.write('x' * 3000000)\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            client = IngotClient(ingot_path=str(fake), is_root=True)
            result = client.mutate("install", "neovim")
            self.assertTrue(result.ok)
            self.assertIn("Earlier output omitted", result.output)
            self.assertLess(len(result.output), 10000)

    def test_mutation_timeout_terminates_its_process_group(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "slow-ingot"
            fake.write_text(
                "#!/bin/sh\nsleep 30\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            client = IngotClient(ingot_path=str(fake), is_root=True)
            client.MUTATION_TIMEOUT = 0.1
            with self.assertRaises(LiquidMetalError) as caught:
                client.mutate("install", "neovim")
            self.assertEqual(caught.exception.code, "timeout")

    def test_environment_drops_ingot_test_overrides(self) -> None:
        old_root = os.environ.get("INGOT_ROOT")
        old_key = os.environ.get("INGOT_TEST_PUBKEY")
        try:
            os.environ["INGOT_ROOT"] = "/tmp/not-the-system"
            os.environ["INGOT_TEST_PUBKEY"] = "/tmp/untrusted.pem"
            env = IngotClient._environment()
            self.assertNotIn("INGOT_ROOT", env)
            self.assertNotIn("INGOT_TEST_PUBKEY", env)
            self.assertEqual(env["LC_ALL"], "C")
        finally:
            if old_root is None:
                os.environ.pop("INGOT_ROOT", None)
            else:
                os.environ["INGOT_ROOT"] = old_root
            if old_key is None:
                os.environ.pop("INGOT_TEST_PUBKEY", None)
            else:
                os.environ["INGOT_TEST_PUBKEY"] = old_key


if __name__ == "__main__":
    unittest.main()
