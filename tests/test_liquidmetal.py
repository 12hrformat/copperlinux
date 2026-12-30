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


class DynamicCompatibilityTests(unittest.TestCase):
    """Guard the adapter against silent changes to Ingot's real CLI contract."""

    INGOT_SOURCE = (ROOT / "iso/rootfs-overlay/usr/bin/ingot").read_text(encoding="utf-8")

    def test_inspect_file_path_cannot_be_mistaken_for_sha_header(self) -> None:
        raw = "ingot: demo 1.0\n    sha256: " + DIGEST_A + "\n"
        with self.assertRaises(LiquidMetalError):
            parse_inspect_output(raw, "demo")

    def test_installed_parser_rejects_extra_columns(self) -> None:
        self.assertEqual(
            parse_installed_output("good 1.0\nmalformed 2.0 extra\n"),
            [("good", "1.0")],
        )

    def test_pkexec_default_is_not_resolved_from_user_path(self) -> None:
        client = IngotClient(is_root=False)
        self.assertEqual(client.pkexec_path, "/usr/bin/pkexec")

    def test_read_output_is_bounded_while_process_is_running(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "noisy-ingot"
            fake.write_text(
                f"#!{sys.executable}\nimport sys\nsys.stdout.write('x' * 3000000)\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            client = IngotClient(ingot_path=str(fake), is_root=True)
            with self.assertRaises(LiquidMetalError) as caught:
                client._read("index")
            self.assertEqual(caught.exception.code, "output-too-large")

    def test_successful_read_ignores_bounded_diagnostic_stderr(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "noisy-stderr-ingot"
            fake.write_text(
                f"#!{sys.executable}\nimport sys\n"
                "sys.stdout.write('{\\\"demo\\\":\\\"utility\\\"}')\n"
                "sys.stderr.write('warning ' * 30000)\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            client = IngotClient(ingot_path=str(fake), is_root=True)
            self.assertEqual(client.catalog(), {"demo": "utility"})

    def test_read_timeout_terminates_child_process_group(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "slow-ingot"
            fake.write_text("#!/bin/sh\nsleep 30\n", encoding="utf-8")
            fake.chmod(0o755)
            client = IngotClient(ingot_path=str(fake), is_root=True)
            client.READ_TIMEOUT = 0.1
            with self.assertRaises(LiquidMetalError) as caught:
                client._read("index")
            self.assertEqual(caught.exception.code, "timeout")

    def test_update_check_reports_partial_progress_and_current_installed_state(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "fake-ingot"
            fake.write_text(
                "#!/bin/sh\n"
                "case \"$1\" in\n"
                "  list) printf 'demo 1.0\\nsame 1.0\\n' ;;\n"
                "  inspect)\n"
                "    case \"$2\" in\n"
                f"      demo) printf 'ingot: demo 1.0\\n  url: https://example.invalid/demo\\n  sha256: {DIGEST_A}\\n' ;;\n"
                f"      same) printf 'ingot: same 1.0\\n  url: https://example.invalid/same\\n  sha256: {DIGEST_B}\\n' ;;\n"
                "    esac ;;\n"
                "  info)\n"
                "    case \"$2\" in\n"
                f"      demo) printf '{{\"name\":\"demo\",\"version\":\"2.0\",\"sha256\":\"{DIGEST_B}\"}}\\n' ;;\n"
                f"      same) printf '{{\"name\":\"same\",\"version\":\"2.0\",\"sha256\":\"{DIGEST_B}\"}}\\n' ;;\n"
                "    esac ;;\n"
                "  *) exit 2 ;;\n"
                "esac\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            progress: list[tuple[int, int, str]] = []
            result = IngotClient(ingot_path=str(fake), is_root=True).check_updates(
                on_progress=lambda done, total, name: progress.append((done, total, name))
            )

        self.assertEqual((result.checked, result.total), (2, 2))
        self.assertEqual(result.installed, (("demo", "1.0"), ("same", "1.0")))
        self.assertEqual([item.name for item in result.updates], ["demo"])
        self.assertEqual(progress, [(1, 2, "demo"), (2, 2, "same")])

    def test_ingot_read_command_contract_is_explicitly_guarded(self) -> None:
        source = self.INGOT_SOURCE
        self.assertIn('fetch_verified_meta "$_idx_tmp" "$_idx_repo/iso/copper/pkg/index.json"', source)
        self.assertIn('if ! cat "$_idx_tmp"; then', source)
        self.assertIn('meta=$(fetch_meta "$name") || return 1', source)
        self.assertIn('  cat "$meta"', source)
        self.assertIn('echo "ingot: $name $(mf_ver "$mf")"', source)
        self.assertIn('echo "  sha256: $(mf_sha "$mf")"', source)
        self.assertIn('echo "$(basename "$mf" .installed) $(mf_ver "$mf")"', source)
        self.assertIn('index)      [ $# -eq 1 ] || { usage; exit 1; }; cmd_index ;;', source)
        self.assertIn('info)       [ $# -eq 2 ] || { usage; exit 1; }; cmd_info "$2" ;;', source)
        self.assertIn('list)       [ $# -eq 1 ] || { usage; exit 1; }; cmd_list ;;', source)
        self.assertIn('inspect)    [ $# -eq 2 ] || { usage; exit 1; }; cmd_inspect "$2" ;;', source)
        self.assertIn('update)     if [ $# -eq 1 ]; then cmd_update; else shift; bulk cmd_update "$@"; fi ;;', source)


if __name__ == "__main__":
    unittest.main()
