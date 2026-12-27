"""Unit tests for the Copper Desktop Niri suite.

Exercises the library directly (no compositor, daemons or network needed) in
throwaway HOME/XDG trees.  Stdlib only; run with::

    PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s tests -p test_niri_desktop.py
"""

from __future__ import annotations

import ast
import datetime
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True

REPO = Path(__file__).resolve().parents[1]
SKEL = REPO / "iso" / "rootfs-overlay" / "usr" / "share" / "copper" / "niri-skel" / ".config"
SUITE = SKEL / "copper-desktop"
sys.path.insert(0, str(SUITE / "lib"))

from copper_desktop import (  # noqa: E402
    actions,
    audio,
    bluetooth,
    calc,
    calendar,
    core,
    desktop_services,
    doctor,
    hardware,
    hotkeys,
    network,
    panel,
    quick_settings,
    quick_settings_gtk,
    session,
    settings,
    themes,
    waybar,
)
from copper_desktop.core import CommandResult, CopperError  # noqa: E402
from copper_desktop.settings import Field, Settings  # noqa: E402


class IsolatedEnvTestCase(unittest.TestCase):
    """Base case with a private HOME/XDG tree and cleared session overrides."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="copper-test-")
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.home = self.tmp / "home"
        env = {
            "HOME": str(self.home),
            "XDG_CONFIG_HOME": str(self.home / ".config"),
            "XDG_CACHE_HOME": str(self.home / ".cache"),
            "XDG_DATA_HOME": str(self.home / ".local" / "share"),
            "XDG_STATE_HOME": str(self.home / ".local" / "state"),
            "XDG_RUNTIME_DIR": str(self.tmp / "run"),
        }
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)
        for key in (
            "COPPER_DESKTOP_ROOT",
            "COPPER_THEME",
            "COPPER_WALLPAPER",
            "WAYLAND_DISPLAY",
            "NIRI_SOCKET",
            "DBUS_SESSION_BUS_ADDRESS",
        ):
            os.environ.pop(key, None)
        for rel in (
            "home/.config",
            "home/.cache",
            "home/.local/share",
            "home/.local/state",
            "run",
        ):
            (self.tmp / rel).mkdir(parents=True, exist_ok=True)
        os.chmod(self.tmp / "run", 0o700)

    def symlink_or_skip(self, source: Path, target: Path) -> None:
        try:
            os.symlink(source, target)
        except (OSError, NotImplementedError) as exc:  # pragma: no cover
            self.skipTest(f"symlinks unavailable: {exc}")


# ---------------------------------------------------------------------------
# Themes
# ---------------------------------------------------------------------------


def theme_document(
    *,
    overrides: dict[str, str | None] | None = None,
    extra_meta: list[str] | None = None,
    fragment: str | None = None,
) -> str:
    meta: dict[str, str | None] = {
        "id": "test-theme",
        "name": "Test Theme",
        "description": "A theme used by unit tests.",
        "accent": "#7aa2f7",
        "background": "#1a1b26",
        "foreground": "#c0caf5",
        "surface": "#24283b",
        "muted": "#6b76a8",
        "success": "#9ece6a",
        "warning": "#e0af68",
        "danger": "#f7768e",
    }
    if overrides:
        meta.update(overrides)
    lines = [f"// @{key} {value}" for key, value in meta.items() if value is not None]
    lines.extend(extra_meta or [])
    body = fragment if fragment is not None else (
        "layout {\n"
        "    focus-ring {\n"
        "        width 2\n"
        '        active-color "#7aa2f7"\n'
        '        inactive-color "#3b4261"\n'
        "    }\n"
        "    border {\n"
        "        on\n"
        "        width 1\n"
        '        active-color "#7aa2f7"\n'
        '        inactive-color "#3b4261"\n'
        "    }\n"
        "}\n"
    )
    return "\n".join(lines) + "\n" + body


class ThemeValidationTests(unittest.TestCase):
    def test_valid_fragment_passes(self) -> None:
        fragment = (
            "layout {\n"
            "    focus-ring {\n"
            "        width 2\n"
            '        active-color "#7aa2f7"\n'
            "    }\n"
            "}\n"
        )
        self.assertIsNone(themes.validate_theme_fragment(fragment))

    def test_malformed_fragments_are_rejected(self) -> None:
        cases = {
            "empty": "",
            "wrong top-level": 'spawn "rm -rf /" {}\n',
            "spawn inside layout": 'layout {\n    spawn "rm -rf /"\n}\n',
            "second layout block": (
                "layout {\n    focus-ring {\n        width 2\n    }\n}\n"
                "layout {\n    border {\n        on\n    }\n}\n"
            ),
            "slashdash": (
                "layout {\n    focus-ring {\n        width 2\n"
                "        /- gaps 8\n    }\n}\n"
            ),
            "unbalanced braces": "layout {\n    focus-ring {\n        width 2\n    }\n",
            "no focus-ring or border": "layout {\n    gaps 8\n}\n",
            "unexpected character": "layout {\n    focus-ring {\n        width $2\n    }\n}\n",
            "unknown token": "layout {\n    focus-ring {\n        frobnicate 2\n    }\n}\n",
            "unterminated string": 'layout {\n    focus-ring {\n        active-color "#7aa2f7\n    }\n}\n',
            "newline in string": 'layout {\n    focus-ring {\n        active-color "a\nb"\n    }\n}\n',
            "unsupported escape": 'layout {\n    focus-ring {\n        active-color "\\q"\n    }\n}\n',
            "nested too deep": (
                "layout { focus-ring { shadow { a { b { c { d { e { } } } } } } } }\n"
            ),
            "nul": "layout {\n    focus-ring {\n        width 2\n    }\n}\n\x00",
        }
        for label, fragment in cases.items():
            with self.subTest(label=label):
                with self.assertRaises(themes.ThemeError):
                    themes.validate_theme_fragment(fragment)

    def test_oversized_fragment_and_document_are_rejected(self) -> None:
        with self.assertRaises(themes.ThemeError):
            themes.validate_theme_fragment("layout { focus-ring { x " + "1" * (themes.MAX_THEME_BYTES + 4) + " } }\n")
        with self.assertRaises(themes.ThemeError):
            themes.parse_theme_text("x" * (themes.MAX_THEME_BYTES + 1))

    def test_parse_valid_theme_document(self) -> None:
        theme = themes.parse_theme_text(theme_document())
        self.assertEqual(theme.id, "test-theme")
        self.assertEqual(theme.name, "Test Theme")
        self.assertEqual(theme.variant, "dark")
        self.assertEqual(theme.order, 100)
        self.assertEqual(theme.accent, "#7aa2f7")
        self.assertEqual(theme.danger, "#f7768e")
        self.assertTrue(theme.text.endswith("\n"))
        self.assertNotIn("\r", theme.text)
        payload = theme.as_dict(include_text=True)
        self.assertEqual(payload["id"], "test-theme")
        self.assertIn("kdl", payload)
        self.assertNotIn("kdl", theme.as_dict())

    def test_metadata_problems_are_rejected(self) -> None:
        cases = {
            "missing name": theme_document(overrides={"name": None}),
            "missing description": theme_document(overrides={"description": None}),
            "bad id": theme_document(overrides={"id": "Bad ID"}),
            "short id": theme_document(overrides={"id": "a"}),
            "bad accent": theme_document(overrides={"accent": "blue"}),
            "short color": theme_document(overrides={"background": "#123"}),
            "bad variant": theme_document(overrides={"variant": "neon"}),
            "bad order": theme_document(overrides={"order": "soon"}),
            "duplicate metadata": theme_document(extra_meta=["// @id other-theme"]),
            "long name": theme_document(overrides={"name": "N" * 65}),
            "long description": theme_document(overrides={"description": "D" * 241}),
        }
        for label, text in cases.items():
            with self.subTest(label=label):
                with self.assertRaises(themes.ThemeError):
                    themes.parse_theme_text(text)

    def test_explicit_order_and_light_variant(self) -> None:
        theme = themes.parse_theme_text(
            theme_document(overrides={"order": "7", "variant": "light"})
        )
        self.assertEqual(theme.order, 7)
        self.assertEqual(theme.variant, "light")


class ThemeCatalogTests(IsolatedEnvTestCase):
    def test_shipped_themes_verify_and_pass_contrast(self) -> None:
        summary = themes.verify_shipped_themes()
        self.assertEqual(summary["count"], 10)
        self.assertEqual(len(summary["themes"]), 10)
        self.assertIn("tokyo-night", summary["themes"])
        ordered = themes.sorted_themes()
        self.assertEqual(ordered[0].id, "tokyo-night")
        for theme in ordered:
            with self.subTest(theme=theme.id):
                report = themes.theme_accessibility(theme)
                self.assertEqual(report["problems"], [])
                self.assertTrue(report["passes_aa_body"])
                self.assertGreaterEqual(report["foreground_background"], 4.5)
                self.assertGreaterEqual(report["accent_background"], 3.0)
                self.assertGreaterEqual(report["muted_surface"], 3.0)
                self.assertEqual(report["theme"], theme.id)

    def test_unknown_theme_lookup_is_a_typed_error(self) -> None:
        with self.assertRaises(themes.ThemeError) as caught:
            themes.get_theme("does-not-exist")
        self.assertEqual(caught.exception.code, "unknown-theme")
        self.assertIn("tokyo-night", caught.exception.message)

    def test_discover_reports_broken_user_theme_and_loads_valid_override(self) -> None:
        user_dir = themes.user_theme_dir()
        user_dir.mkdir(parents=True, exist_ok=True)
        (user_dir / "broken.kdl").write_text("// @id broken\nlayout { spawn x }\n", encoding="utf-8")
        found, warnings = themes.discover_themes()
        self.assertEqual(len(found), 10)
        self.assertTrue(any("broken.kdl" in warning for warning in warnings))
        (user_dir / "custom.kdl").write_text(
            theme_document(overrides={"id": "custom", "name": "Custom", "order": "5"}),
            encoding="utf-8",
        )
        found, _ = themes.discover_themes()
        self.assertIn("custom", found)
        self.assertEqual(themes.sorted_themes(found)[0].id, "custom")
        self.assertEqual(found["custom"].source, "user:custom.kdl")
        self.assertTrue(all(theme.order != 5 for theme in found.values() if theme.id != "custom"))

    def test_contrast_math(self) -> None:
        self.assertAlmostEqual(themes.contrast_ratio("#ffffff", "#000000"), 21.0, places=5)
        self.assertAlmostEqual(themes.contrast_ratio("#000000", "#000000"), 1.0, places=5)
        self.assertEqual(themes.relative_luminance("#000000"), 0.0)
        self.assertAlmostEqual(themes.relative_luminance("#ffffff"), 1.0, places=5)
        self.assertEqual(themes.hex_to_rgb("#7aa2f7"), (0x7A, 0xA2, 0xF7))
        with self.assertRaises(themes.ThemeError):
            themes.hex_to_rgb("#12345")
        with self.assertRaises(themes.ThemeError):
            themes.hex_to_rgb("blue")

    def test_gtk_roles_and_generated_css(self) -> None:
        theme = themes.get_theme("tokyo-night")
        roles = theme.gtk_roles()
        expected_roles = {
            "copper_accent",
            "copper_bg",
            "copper_fg",
            "copper_surface",
            "copper_muted",
            "copper_success",
            "copper_warning",
            "copper_danger",
            "copper_urgent",
            "copper_border",
        }
        self.assertEqual(set(roles), expected_roles)
        self.assertEqual(roles["copper_accent"], theme.accent)
        self.assertEqual(roles["copper_border"], theme.muted)
        css = themes.render_gtk_colors(theme)
        self.assertIn(f"from theme {theme.id}", css)
        for role, value in roles.items():
            self.assertIn(f"@define-color {role} {value};", css)
        preview = "\n".join(themes.theme_preview_lines(theme))
        self.assertIn(theme.name, preview)
        listing = themes.format_theme_list(themes.sorted_themes(), current="tokyo-night")
        self.assertIn("* tokyo-night", listing)


class ThemeApplyTests(IsolatedEnvTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.niri_dir = themes.niri_config_dir()
        self.niri_dir.mkdir(parents=True, exist_ok=True)
        self.config = self.niri_dir / "config.kdl"
        self.config.write_text("layout {\n    gaps 8\n}\n", encoding="utf-8")

    def test_apply_wires_once_and_regenerates_palettes(self) -> None:
        active = Settings()
        result = themes.apply_theme(
            "nord",
            settings=active,
            wire=True,
            reload=False,
            notify_user=False,
        )
        self.assertEqual(result["theme"]["id"], "nord")
        self.assertTrue(result["include_present"])
        self.assertTrue(result["wired_now"])
        self.assertTrue(result["waybar_colors"])
        self.assertTrue(result["swaync_colors"])
        self.assertEqual(result["warnings"], [])
        config_text = self.config.read_text(encoding="utf-8")
        self.assertEqual(config_text.count(themes.INCLUDE_STATEMENT), 1)
        self.assertTrue(config_text.startswith("layout {\n    gaps 8\n}\n"))
        nord = themes.get_theme("nord")
        self.assertEqual(themes.active_theme_path().read_text(encoding="utf-8"), nord.text)
        expected_css = themes.render_gtk_colors(nord)
        self.assertEqual((themes.waybar_config_dir() / "colors.css").read_text(encoding="utf-8"), expected_css)
        self.assertEqual((themes.swaync_config_dir() / "colors.css").read_text(encoding="utf-8"), expected_css)
        self.assertEqual(active.get("theme.id"), "nord")
        self.assertEqual(Settings(active.path).get("theme.id"), "nord")
        self.assertEqual(themes.current_theme_id(active), "nord")

        again = themes.apply_theme(
            "nord",
            settings=active,
            wire=True,
            reload=False,
            notify_user=False,
        )
        self.assertFalse(again["wired_now"])
        self.assertTrue(again["include_present"])
        self.assertEqual(self.config.read_text(encoding="utf-8").count(themes.INCLUDE_STATEMENT), 1)

    def test_no_wire_leaves_config_alone_and_warns(self) -> None:
        active = Settings()
        result = themes.apply_theme(
            "dracula",
            settings=active,
            wire=False,
            reload=False,
            notify_user=False,
        )
        self.assertEqual(result["theme"]["id"], "dracula")
        self.assertFalse(result["include_present"])
        self.assertFalse(result["wired_now"])
        self.assertTrue(any("copper-theme.kdl" in warning for warning in result["warnings"]))
        self.assertEqual(self.config.read_text(encoding="utf-8"), "layout {\n    gaps 8\n}\n")
        self.assertTrue(themes.active_theme_path().is_file())

    def test_sync_flags_can_skip_palette_files(self) -> None:
        active = Settings()
        result = themes.apply_theme(
            "nord",
            settings=active,
            wire=False,
            sync_waybar=False,
            sync_swaync=False,
            reload=False,
            notify_user=False,
        )
        self.assertFalse(result["waybar_colors"])
        self.assertFalse(result["swaync_colors"])
        self.assertFalse((themes.waybar_config_dir() / "colors.css").exists())
        self.assertFalse((themes.swaync_config_dir() / "colors.css").exists())

    def test_cycle_theme_wraps_around_in_display_order(self) -> None:
        active = Settings()
        themes.apply_theme("tokyo-night", settings=active, wire=False, reload=False, notify_user=False)
        nxt = themes.cycle_theme(1, settings=active, wire=False, notify_user=False)
        self.assertEqual(nxt["previous"], "tokyo-night")
        self.assertEqual(nxt["theme"]["id"], "catppuccin-mocha")
        prev = themes.cycle_theme(-1, settings=active, wire=False, notify_user=False)
        self.assertEqual(prev["theme"]["id"], "tokyo-night")

    def test_unknown_theme_apply_does_not_write(self) -> None:
        active = Settings()
        with self.assertRaises(themes.ThemeError) as caught:
            themes.apply_theme("nope", settings=active, reload=False, notify_user=False)
        self.assertEqual(caught.exception.code, "unknown-theme")
        self.assertFalse(themes.active_theme_path().exists())

    def test_wire_refuses_symlinked_config(self) -> None:
        target = self.tmp / "real-config.kdl"
        target.write_text("layout {\n}\n", encoding="utf-8")
        self.config.unlink()
        self.symlink_or_skip(target, self.config)
        active = Settings()
        result = themes.apply_theme(
            "nord",
            settings=active,
            wire=True,
            reload=False,
            notify_user=False,
        )
        self.assertFalse(result["wired_now"])
        self.assertFalse(result["include_present"])
        self.assertTrue(self.config.is_symlink())
        self.assertEqual(target.read_text(encoding="utf-8"), "layout {\n}\n")

    def test_wire_helpers_and_include_detection(self) -> None:
        self.assertFalse(themes.config_includes_theme())
        self.assertTrue(themes.wire_theme_include(self.config))
        self.assertTrue(themes.config_includes_theme())
        self.assertFalse(themes.wire_theme_include(self.config))
        self.assertEqual(themes.wire_theme_include(self.tmp / "missing.kdl"), False)
        other = self.tmp / "other.kdl"
        other.write_text("layout {\n}\n", encoding="utf-8")
        self.assertFalse(themes.config_includes_theme(other))
        self.assertTrue(themes.wire_theme_include(other))
        self.assertTrue(themes.config_includes_theme(other))
        self.assertFalse(themes.wire_theme_include(other))
        self.assertEqual(other.read_text(encoding="utf-8").count(themes.INCLUDE_STATEMENT), 1)

    def test_invalid_active_file_falls_back_to_settings(self) -> None:
        active = Settings()
        active.set("theme.id", "nord")
        active_path = themes.active_theme_path()
        active_path.parent.mkdir(parents=True, exist_ok=True)
        active_path.write_text("not a theme\n", encoding="utf-8")
        self.assertEqual(themes.current_theme_id(active), "nord")


# ---------------------------------------------------------------------------
# Settings, core I/O and atomic writes
# ---------------------------------------------------------------------------


class SettingsTests(IsolatedEnvTestCase):
    def test_field_coercion(self) -> None:
        step = settings.FIELDS["waybar.audio_step"]
        self.assertEqual(step.coerce("10"), 10)
        self.assertEqual(step.coerce(3), 3)
        for bad, code in ((0, "out-of-range"), (26, "out-of-range"), ("abc", "invalid-int"), (True, "invalid-int")):
            with self.subTest(value=bad):
                with self.assertRaises(CopperError) as caught:
                    step.coerce(bad)
                self.assertEqual(caught.exception.code, code)

        choice = settings.FIELDS["wallpaper.mode"]
        self.assertEqual(choice.coerce(" FIT "), "fit")
        with self.assertRaises(CopperError) as caught:
            choice.coerce("diagonal")
        self.assertEqual(caught.exception.code, "invalid-choice")

        boolean = settings.FIELDS["panel.compact"]
        for truthy in ("yes", "ON", "1", True, 1):
            self.assertIs(boolean.coerce(truthy), True)
        for falsey in ("no", "OFF", "0", False, 0):
            self.assertIs(boolean.coerce(falsey), False)
        with self.assertRaises(CopperError) as caught:
            boolean.coerce("maybe")
        self.assertEqual(caught.exception.code, "invalid-value")

        iface = settings.FIELDS["waybar.network_interface"]
        self.assertEqual(iface.coerce(" wlan0 "), "wlan0")
        self.assertEqual(iface.coerce("eth0.2"), "eth0.2")
        self.assertEqual(iface.coerce("wlan0+"), "wlan0+")
        self.assertEqual(iface.coerce(""), "")
        with self.assertRaises(CopperError) as caught:
            iface.coerce("x" * 16)
        self.assertEqual(caught.exception.code, "invalid-interface")
        with self.assertRaises(CopperError) as caught:
            iface.coerce("wlan0;rm")
        self.assertEqual(caught.exception.code, "invalid-interface")

        path_field = settings.FIELDS["wallpaper.path"]
        self.assertEqual(path_field.coerce("~/pics/a.png"), "~/pics/a.png")
        for bad in ("a\nb", "a\rb", "a\x00b", "x" * 261):
            with self.subTest(path=repr(bad[:12])):
                with self.assertRaises(CopperError) as caught:
                    path_field.coerce(bad)
                self.assertEqual(caught.exception.code, "invalid-path")

        text = settings.FIELDS["waybar.separator"]
        self.assertEqual(text.coerce("  |  "), "|")
        with self.assertRaises(CopperError) as caught:
            text.coerce("a\x07b")
        self.assertEqual(caught.exception.code, "invalid-text")
        with self.assertRaises(CopperError) as caught:
            text.coerce("x" * 9)
        self.assertEqual(caught.exception.code, "too-long")

        unknown = Field("x", "bogus", 0, "unknown kind")
        with self.assertRaises(CopperError) as caught:
            unknown.coerce("1")
        self.assertEqual(caught.exception.code, "schema-error")

    def test_coerce_for_cli_and_metadata(self) -> None:
        self.assertIs(settings.coerce_for_cli("true", settings.FIELDS["panel.compact"]), True)
        self.assertEqual(settings.coerce_for_cli("12", settings.FIELDS["waybar.audio_step"]), 12)
        self.assertEqual(settings.FIELDS["wallpaper.mode"].as_dict()["choices"], ["fill", "fit", "stretch", "center", "tile"])
        self.assertEqual(settings.SECTIONS, tuple(sorted(settings.SECTIONS)))
        self.assertIn("theme", settings.SECTIONS)
        self.assertIn("waybar", settings.SECTIONS)

    def test_set_get_save_reload_and_reset(self) -> None:
        path = self.tmp / "settings.json"
        store = Settings(path)
        self.assertEqual(store.get("waybar.audio_step"), 5)
        self.assertIsNone(store.load_error)
        self.assertEqual(store.set("waybar.audio_step", "10"), (5, 10))
        self.assertEqual(store.get("waybar.audio_step"), 10)
        self.assertEqual(store.overrides(), {"waybar.audio_step": 10})
        self.assertEqual(store.set("wallpaper.mode", "FIT"), ("fill", "fit"))
        self.assertEqual(store.set("waybar.network_interface", "wlan0"), ("", "wlan0"))
        saved = store.save()
        self.assertEqual(saved, path)
        self.assertTrue(path.is_file())
        payload = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(payload["version"], 1)
        self.assertEqual(payload["values"]["waybar"]["audio_step"], 10)
        self.assertEqual(payload["values"]["wallpaper"]["mode"], "fit")
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

        reloaded = Settings(path)
        self.assertIsNone(reloaded.load_error)
        self.assertEqual(reloaded.get("waybar.audio_step"), 10)
        self.assertEqual(reloaded.get("wallpaper.mode"), "fit")
        self.assertEqual(reloaded.get("waybar.network_interface"), "wlan0")

        reloaded.reset("waybar.audio_step")
        self.assertEqual(reloaded.get("waybar.audio_step"), 5)
        self.assertEqual(reloaded.get("wallpaper.mode"), "fit")
        reloaded.reset()
        self.assertEqual(reloaded.overrides(), {})

        reloaded.set("theme.id", "nord")
        section = reloaded.section("theme")
        self.assertTrue(section)
        self.assertTrue(all(key.startswith("theme.") for key in section))
        described = reloaded.describe("waybar")
        self.assertTrue(all(item["key"].startswith("waybar.") for item in described))
        self.assertTrue(any(item["key"] == "waybar.audio_step" and item["default"] == 5 for item in described))
        self.assertTrue(all(isinstance(row[0], str) for row in settings.settings_summary(reloaded)))

    def test_invalid_mutations_raise_typed_errors(self) -> None:
        store = Settings(self.tmp / "settings.json")
        for key, value, code in (
            ("bogus.key", "1", "unknown-setting"),
            ("waybar.audio_step", "999", "out-of-range"),
            ("waybar.audio_step", "0", "out-of-range"),
            ("panel.compact", "maybe", "invalid-value"),
            ("wallpaper.mode", "diagonal", "invalid-choice"),
            ("waybar.network_interface", "bad;iface", "invalid-interface"),
        ):
            with self.subTest(key=key, value=value):
                with self.assertRaises(CopperError) as caught:
                    store.set(key, value)
                self.assertEqual(caught.exception.code, code)
        with self.assertRaises(CopperError) as caught:
            store.get("bogus.key")
        self.assertEqual(caught.exception.code, "unknown-setting")
        self.assertEqual(store.get("bogus.key", "fallback"), "fallback")
        with self.assertRaises(CopperError):
            store.reset("bogus.key")
        self.assertEqual(store.values, settings.default_values())

    def test_theme_helpers_and_screenshot_directory(self) -> None:
        store = Settings(self.tmp / "settings.json")
        self.assertEqual(store.theme_id(), "tokyo-night")
        store.set("theme.id", "nord")
        self.assertEqual(store.theme_id(), "nord")
        store.set("theme.id", "Bad Id")
        self.assertEqual(store.theme_id(), "tokyo-night")
        self.assertEqual(store.screenshot_directory(), self.home / "Pictures" / "Screenshots")
        store.set("screenshot.directory", "/var/tmp/shots")
        self.assertEqual(store.screenshot_directory(), Path("/var/tmp/shots"))
        self.assertTrue(settings.effective_bool(store, "theme.notify"))
        self.assertEqual(list(settings.iter_section_keys("panel"))[0], "panel.compact")
        self.assertEqual(settings.unflatten_mapping({"a.b": 1, "a.c": 2}), {"a": {"b": 1, "c": 2}})
        self.assertEqual(settings.flatten_mapping({"a": {"b": 1}}), {"a.b": 1})

    def test_load_tolerates_corrupt_and_partial_files(self) -> None:
        path = self.tmp / "settings.json"

        path.write_text("{not json\n", encoding="utf-8")
        broken = Settings(path)
        self.assertEqual(broken.get("waybar.audio_step"), 5)
        self.assertIsNotNone(broken.load_error)

        path.write_text("[1, 2, 3]\n", encoding="utf-8")
        non_object = Settings(path)
        self.assertEqual(non_object.get("theme.id"), "tokyo-night")
        self.assertIsNotNone(non_object.load_error)

        path.write_text(
            json.dumps(
                {
                    "version": 1,
                    "values": {
                        "theme": {"id": "nord"},
                        "waybar": {"audio_step": 12, "clock_24h": "maybe"},
                        "bogus": {"key": 1},
                    },
                }
            )
            + "\n",
            encoding="utf-8",
        )
        partial = Settings(path)
        self.assertEqual(partial.get("theme.id"), "nord")
        self.assertEqual(partial.get("waybar.audio_step"), 12)
        self.assertEqual(partial.get("waybar.clock_24h"), True)
        self.assertIsNotNone(partial.load_error)
        self.assertIn("bogus.key", partial.load_error)
        self.assertIn("waybar.clock_24h", partial.load_error)

    def test_save_replaces_a_symlink_instead_of_following_it(self) -> None:
        target = self.tmp / "outside.txt"
        target.write_text("untouched\n", encoding="utf-8")
        path = self.tmp / "settings.json"
        self.symlink_or_skip(target, path)
        store = Settings(path)
        store.set("waybar.audio_step", 9)
        store.save()
        self.assertFalse(path.is_symlink())
        self.assertEqual(target.read_text(encoding="utf-8"), "untouched\n")
        self.assertEqual(json.loads(path.read_text(encoding="utf-8"))["values"]["waybar"]["audio_step"], 9)


class CoreIoTests(IsolatedEnvTestCase):
    def test_atomic_write_encoding_modes_and_symlink(self) -> None:
        path = self.tmp / "nested" / "file.txt"
        core.atomic_write_text(path, "héllo\nwörld\n", mode=0o640)
        self.assertEqual(path.read_text(encoding="utf-8"), "héllo\nwörld\n")
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o640)
            os.chmod(path, 0o600)
            core.atomic_write_text(path, "kept\n", preserve_mode=True)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

        target = self.tmp / "target.txt"
        target.write_text("original\n", encoding="utf-8")
        link = self.tmp / "link.txt"
        self.symlink_or_skip(target, link)
        core.atomic_write_text(link, "replacement\n", mode=0o644)
        self.assertFalse(link.is_symlink())
        self.assertEqual(link.read_text(encoding="utf-8"), "replacement\n")
        self.assertEqual(target.read_text(encoding="utf-8"), "original\n")

    def test_append_once_is_idempotent_and_preserves_mode(self) -> None:
        path = self.tmp / "config.kdl"
        path.write_text("layout {\n}", encoding="utf-8")
        if os.name == "posix":
            os.chmod(path, 0o640)
        addition = '\n// copper\ninclude "copper-theme.kdl"\n'
        self.assertTrue(core.append_once(path, 'include "copper-theme.kdl"', addition))
        first = path.read_text(encoding="utf-8")
        self.assertEqual(first.count('include "copper-theme.kdl"'), 1)
        self.assertTrue(first.endswith("\n"))
        self.assertFalse(core.append_once(path, 'include "copper-theme.kdl"', addition))
        self.assertEqual(path.read_text(encoding="utf-8"), first)
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o640)
        fresh = self.tmp / "fresh.txt"
        self.assertTrue(core.append_once(fresh, "marker", "marker\n"))
        self.assertEqual(fresh.read_text(encoding="utf-8"), "marker\n")

    def test_write_json_and_read_json(self) -> None:
        path = self.tmp / "data.json"
        payload = {"name": "café", "items": [1, 2], "nested": {"ok": True}}
        core.write_json(path, payload, mode=0o600)
        text = path.read_text(encoding="utf-8")
        self.assertTrue(text.endswith("\n"))
        self.assertNotIn("\r", text)
        self.assertIn("café", text)
        self.assertEqual(core.read_json(path), payload)
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(core.read_json(self.tmp / "missing.json", default={"x": 1}), {"x": 1})
        bad = self.tmp / "bad.json"
        bad.write_text("{bad", encoding="utf-8")
        self.assertEqual(core.read_json(bad, default="fallback"), "fallback")

    def test_read_text_bounded(self) -> None:
        path = self.tmp / "small.txt"
        path.write_text("line one\nline two\n", encoding="utf-8")
        self.assertEqual(core.read_text_bounded(path, max_bytes=1024), "line one\nline two\n")
        with self.assertRaises(CopperError):
            core.read_text_bounded(path, max_bytes=4)
        with self.assertRaises(CopperError):
            core.read_text_bounded(self.tmp / "missing.txt")


class CoreHelperTests(IsolatedEnvTestCase):
    def test_bool_and_int_parsing(self) -> None:
        for value in ("1", "true", "YES", "on", "enable", "enabled", True, 1):
            self.assertIs(core.parse_bool(value), True)
        for value in ("0", "false", "NO", "off", "disable", "disabled", False, 0):
            self.assertIs(core.parse_bool(value), False)
        with self.assertRaises(CopperError):
            core.parse_bool("maybe")
        self.assertIs(core.parse_bool("maybe", default=True), True)
        self.assertEqual(core.safe_int(" 42 ", low=0, high=100), 42)
        self.assertEqual(core.safe_int("500", low=0, high=100), 100)
        self.assertEqual(core.safe_int("oops", default=7, low=0, high=100), 7)
        self.assertEqual(core.clamp(9, 0, 5), 5)
        self.assertEqual(core.clamp(-1, 0, 5), 0)
        self.assertEqual(core.clamp(2, 0, 5), 2)

    def test_formatting_and_sanitizing(self) -> None:
        self.assertEqual(core.format_bytes(0), "0 B")
        self.assertEqual(core.format_bytes(1024), "1.0 KiB")
        self.assertEqual(core.format_bytes(1536), "1.5 KiB")
        self.assertEqual(core.format_bytes(1024 ** 3), "1.0 GiB")
        self.assertEqual(core.format_age(45), "45s")
        self.assertEqual(core.format_age(90), "1m")
        self.assertEqual(core.format_age(3660), "1h 1m")
        self.assertEqual(core.format_age(90000), "1d 1h")
        self.assertEqual(core.sanitize_multiline("\x1b[31mred\x1b[0m\nnext\x07", limit=40), "red next")
        self.assertEqual(core.sanitize_multiline("abcdefghij", limit=4), "abc…")
        self.assertEqual(core.sanitize_block("a\tb\r\n\r\n\r\n\r\nc\x07"), "a    b\n\nc")
        self.assertEqual(core.sanitize_block("\n\n x \n\n"), " x")

    def test_display_width_truncate_and_pad(self) -> None:
        self.assertEqual(core.display_width("abc"), 3)
        self.assertEqual(core.display_width("a\u0301"), 1)
        self.assertEqual(core.display_width("中"), 2)
        self.assertEqual(core.truncate("hello", 10), "hello")
        self.assertEqual(core.truncate("hello", 4), "hel…")
        self.assertEqual(core.truncate("hello", 0), "")
        self.assertEqual(core.pad("hi", 5), "hi   ")
        self.assertEqual(core.pad("hi", 5, "right"), "   hi")
        self.assertEqual(core.pad("hi", 5, "center"), " hi  ")

    def test_slugs_identifiers_and_collections(self) -> None:
        self.assertEqual(core.slugify("Hello, World!"), "hello-world")
        self.assertEqual(core.slugify("!!!"), "item")
        self.assertEqual(core.slugify("!!!", fallback="x"), "x")
        self.assertTrue(core.valid_identifier("ABC.01-x"))
        self.assertFalse(core.valid_identifier("-abc"))
        self.assertFalse(core.valid_identifier("has space"))
        self.assertFalse(core.valid_identifier("a" * 65))
        self.assertEqual(core.split_nonempty(" a \n\n b "), ["a", "b"])
        self.assertEqual(core.split_nonempty("a,,b", separator=","), ["a", "b"])
        self.assertEqual(core.unique(["a", "b", "a", "c", "b"]), ["a", "b", "c"])
        self.assertEqual([list(chunk) for chunk in core.iter_chunks([1, 2, 3, 4, 5], 2)], [[1, 2], [3, 4], [5]])

    def test_home_expansion(self) -> None:
        self.assertEqual(core.home_dir(), self.home)
        self.assertEqual(core.expand_home("~"), self.home)
        self.assertEqual(core.expand_home("~/Pictures"), self.home / "Pictures")
        self.assertEqual(core.expand_home("/abs/path"), Path("/abs/path"))
        self.assertEqual(core.xdg_config_home(), self.home / ".config")
        self.assertEqual(core.suite_root(), SUITE)
        self.assertTrue(core.display_path(self.home / "x").startswith("~"))


# ---------------------------------------------------------------------------
# Calculator and unit conversion
# ---------------------------------------------------------------------------


class CalcTests(IsolatedEnvTestCase):
    def test_arithmetic_and_functions(self) -> None:
        self.assertEqual(calc.evaluate("2 + 3 * 4").value, 14)
        self.assertEqual(calc.evaluate("(2 + 3) * 4").value, 20)
        result = calc.evaluate("2^10 + sqrt(144)")
        self.assertEqual(result.value, 1036)
        self.assertEqual(result.formatted, "1036")
        self.assertEqual(calc.evaluate("5!").value, 120)
        self.assertEqual(calc.evaluate("comb(5, 2)").value, 10)
        self.assertEqual(calc.evaluate("perm(5, 2)").value, 20)
        self.assertEqual(calc.evaluate("gcd(12, 18)").value, 6)
        self.assertEqual(calc.evaluate("lcm(4, 6)").value, 12)
        self.assertEqual(calc.evaluate("cbrt(27)").value, 3)
        self.assertEqual(calc.evaluate("abs(-3)").value, 3)
        self.assertEqual(calc.evaluate("min(3, 1, 2)").value, 1)
        self.assertEqual(calc.evaluate("max(3, 1, 2)").value, 3)
        self.assertEqual(calc.evaluate("ans + 1", ans=41).value, 42)
        self.assertAlmostEqual(calc.evaluate("2pi").value, 6.283185307179586, places=10)
        self.assertAlmostEqual(calc.evaluate("sin(30)", angle_mode="deg").value, 0.5, places=10)
        self.assertAlmostEqual(calc.evaluate("cos(0)").value, 1.0, places=12)
        self.assertEqual(calc.evaluate("1 // 2").value, 0.0)
        self.assertEqual(calc.evaluate("7 % 4").value, 3)
        self.assertEqual(calc.evaluate("1_000 + 0x10 + 0b10 + 0o10").value, 1026)
        self.assertEqual(calc.format_number(1234567), "1,234,567")
        self.assertEqual(calc.format_number(0.5, grouping=False), "0.5")

    def test_calc_errors(self) -> None:
        cases = {
            "1/0": "division-by-zero",
            "7 // 0": "division-by-zero",
            "": "empty-expression",
            "1 +": "unexpected-end",
            "unknown_function(1)": "unknown-function",
            "unknown_variable": "unknown-name",
        }
        for expression, code in cases.items():
            with self.subTest(expression=expression):
                with self.assertRaises(calc.CalcError) as caught:
                    calc.evaluate(expression)
                self.assertEqual(caught.exception.code, code)
        with self.assertRaises(calc.CalcError) as caught:
            calc.evaluate("1", angle_mode="grad")
        self.assertEqual(caught.exception.code, "invalid-angle-mode")
        with self.assertRaises(calc.CalcError) as caught:
            calc.evaluate("1 + " + "1 + " * 200 + "1")
        self.assertEqual(caught.exception.code, "expression-too-long")
        with self.assertRaises(calc.CalcError):
            calc.evaluate("1 +\n2")
        with self.assertRaises(calc.CalcError):
            calc.evaluate("((1)")

    def test_evaluate_many_collects_errors_and_carries_ans(self) -> None:
        results, errors = calc.evaluate_many(["1+1", "", "# note", "1/0", "ans*3"], ans=5)
        self.assertEqual([item.value for item in results], [2, 6])
        self.assertEqual(len(errors), 1)
        self.assertEqual(errors[0]["expression"], "1/0")
        self.assertEqual(errors[0]["code"], "division-by-zero")
        self.assertIn("error", errors[0])

    def test_unit_definition_roundtrip(self) -> None:
        linear = calc.UnitDef("x", "X", "length", 2.0)
        self.assertEqual(linear.to_base_value(3), 6.0)
        self.assertEqual(linear.from_base_value(6), 3.0)
        fahrenheit = next(unit for unit in calc.list_units("temperature") if unit.symbol == "f")
        self.assertAlmostEqual(fahrenheit.to_base_value(212), 100.0, places=10)
        self.assertAlmostEqual(fahrenheit.from_base_value(100), 212.0, places=10)

    def test_unit_catalogue(self) -> None:
        dims = calc.dimensions()
        for dimension in ("angle", "data", "length", "mass", "rate", "speed", "temperature", "time"):
            self.assertIn(dimension, dims)
        symbols = {unit.symbol for unit in calc.list_units("length")}
        self.assertTrue({"km", "mi", "m", "ft", "cm", "in"} <= symbols)
        self.assertTrue(all(unit.dimension == "length" for unit in calc.list_units("length")))
        symbols_all = {unit.symbol for unit in calc.list_units(None)}
        self.assertTrue(symbols <= symbols_all)
        with self.assertRaises(calc.CalcError):
            calc.format_unit_table("nope")

    def test_conversions(self) -> None:
        distance = calc.convert(10, "km", "mi")
        self.assertEqual(distance["from"], "km")
        self.assertEqual(distance["to"], "mi")
        self.assertEqual(distance["dimension"], "length")
        self.assertAlmostEqual(distance["result"], 6.2137119223733395, places=9)
        self.assertIn("km", calc.format_conversion(distance))
        self.assertIn("mi", calc.format_conversion(distance))
        self.assertIn("=", calc.format_conversion(distance))

        temperature = calc.parse_conversion("100 f to c")
        self.assertEqual(temperature["dimension"], "temperature")
        self.assertAlmostEqual(temperature["result"], 37.77777777777778, places=9)
        self.assertAlmostEqual(calc.convert(0, "c", "k")["result"], 273.15, places=9)
        self.assertAlmostEqual(calc.convert(-40, "f", "c")["result"], -40.0, places=9)
        self.assertAlmostEqual(calc.parse_conversion("1 mi -> km")["result"], 1.609344, places=9)

        for source, target, code in (
            ("km", "nope", "unknown-unit"),
            ("nope", "km", "unknown-unit"),
            ("km", "kg", "dimension-mismatch"),
        ):
            with self.subTest(source=source, target=target):
                with self.assertRaises(calc.CalcError) as caught:
                    calc.convert(1, source, target)
                self.assertEqual(caught.exception.code, code)
        with self.assertRaises(calc.CalcError) as caught:
            calc.parse_conversion("ten km to mi")
        self.assertEqual(caught.exception.code, "syntax-error")
        with self.assertRaises(calc.CalcError):
            calc.convert(float("inf"), "km", "m")

    def test_history_roundtrip_and_reset(self) -> None:
        self.assertEqual(calc.load_history()["entries"], [])
        self.assertEqual(calc.format_history(calc.load_history()), "Calculator history is empty.")
        evaluation = calc.evaluate("1+1")
        doc = calc.record_history(evaluation)
        self.assertEqual(doc["ans"], 2.0)
        self.assertEqual(doc["entries"][-1]["expression"], "1+1")
        loaded = calc.load_history()
        self.assertEqual(loaded["ans"], 2.0)
        self.assertEqual(len(loaded["entries"]), 1)
        self.assertIn("1+1 = 2", calc.format_history(loaded))
        path = calc.history_path()
        self.assertTrue(path.is_file())
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        cleared = calc.clear_history()
        self.assertEqual(cleared["entries"], [])
        self.assertEqual(calc.load_history()["entries"], [])
        path.write_text("{broken", encoding="utf-8")
        self.assertEqual(calc.load_history()["entries"], [])
        self.assertIn("Calculator syntax", calc.HELP_TEXT)
        self.assertIn("sin", calc.HELP_TEXT)


# ---------------------------------------------------------------------------
# Calendar
# ---------------------------------------------------------------------------


class CalendarTests(IsolatedEnvTestCase):
    def _seed(self):
        doc = calendar.load_calendar()
        dentist, doc = calendar.add_event(
            title="Dentist",
            date="2026-12-28",
            time="09:30",
            notes="Bring insurance",
            document=doc,
        )
        standup, doc = calendar.add_event(
            title="Standup",
            date="2026-12-21",
            time="09:00",
            repeat="weekly",
            until="2027-01-11",
            document=doc,
        )
        repeat, doc = calendar.add_event(
            title="Pay rent",
            date="2026-12-01",
            repeat="monthly",
            document=doc,
        )
        return dentist, standup, repeat, doc

    def test_add_event_persists_and_validates(self) -> None:
        dentist, standup, repeat, doc = self._seed()
        self.assertEqual(dentist.id, 1)
        self.assertEqual(standup.id, 2)
        self.assertEqual(repeat.id, 3)
        self.assertEqual(doc.next_id, 4)
        self.assertTrue(calendar.calendar_path().is_file())
        loaded = calendar.load_calendar()
        self.assertEqual(len(loaded.events), 3)
        by_id = {event.id: event for event in loaded.events}
        self.assertEqual(by_id[1].title, "Dentist")
        self.assertEqual(by_id[1].time, "09:30")
        self.assertIsNone(by_id[1].until)
        self.assertEqual(by_id[1].notes, "Bring insurance")
        self.assertEqual(by_id[2].until.isoformat(), "2027-01-11")

        bad_cases = (
            ({"title": "", "date": "2026-12-28"}, "invalid-title"),
            ({"title": "Line\nbreak", "date": "2026-12-28"}, "invalid-title"),
            ({"title": "X", "date": "2026-13-01"}, "invalid-date"),
            ({"title": "X", "date": "2026-12-28", "time": "24:00"}, "invalid-time"),
            ({"title": "X", "date": "2026-12-28", "repeat": "hourly"}, "invalid-repeat"),
            ({"title": "X", "date": "2026-12-28", "repeat": "none", "until": "2027-01-01"}, "invalid-until"),
            ({"title": "X", "date": "2026-12-28", "repeat": "daily", "until": "2026-12-01"}, "invalid-until"),
            ({"title": "X", "date": "2026-12-28", "notes": "bad\x07note"}, "invalid-notes"),
        )
        for kwargs, code in bad_cases:
            with self.subTest(kwargs=kwargs):
                with self.assertRaises(calendar.CalendarError) as caught:
                    calendar.add_event(document=doc, save=False, **kwargs)
                self.assertEqual(caught.exception.code, code)

    def test_repeat_occurrences(self) -> None:
        _dentist, standup, repeat, _doc = self._seed()
        self.assertTrue(standup.occurs_on(calendar.parse_date("2026-12-28")))
        self.assertTrue(standup.occurs_on(calendar.parse_date("2027-01-04")))
        self.assertFalse(standup.occurs_on(calendar.parse_date("2026-12-22")))
        self.assertFalse(standup.occurs_on(calendar.parse_date("2027-01-18")))
        self.assertFalse(standup.occurs_on(calendar.parse_date("2026-12-14")))

        self.assertTrue(repeat.occurs_on(calendar.parse_date("2027-01-01")))
        self.assertTrue(repeat.occurs_on(calendar.parse_date("2027-03-01")))
        self.assertFalse(repeat.occurs_on(calendar.parse_date("2027-01-02")))

        daily, _ = calendar.add_event(title="Daily", date="2026-12-30", repeat="daily", document=calendar.load_calendar(), save=False)
        self.assertTrue(daily.occurs_on(calendar.parse_date("2026-12-30")))
        self.assertTrue(daily.occurs_on(calendar.parse_date("2027-06-01")))
        self.assertFalse(daily.occurs_on(calendar.parse_date("2026-12-29")))

        yearly, _ = calendar.add_event(title="Birthday", date="2024-02-29", repeat="yearly", document=calendar.load_calendar(), save=False)
        self.assertTrue(yearly.occurs_on(calendar.parse_date("2025-02-28")))
        self.assertTrue(yearly.occurs_on(calendar.parse_date("2028-02-29")))
        self.assertFalse(yearly.occurs_on(calendar.parse_date("2025-03-01")))

        single, _ = calendar.add_event(title="Once", date="2026-12-25", document=calendar.load_calendar(), save=False)
        self.assertFalse(single.occurs_on(calendar.parse_date("2026-12-26")))
        self.assertTrue(single.occurs_on(calendar.parse_date("2026-12-25")))

    def test_agenda_search_and_month_rendering(self) -> None:
        self._seed()
        day = calendar.parse_date("2026-12-28")
        titles = [event.title for event in calendar.events_on(day)]
        self.assertEqual(titles, ["Standup", "Dentist"])
        agenda = calendar.format_agenda(day)
        self.assertIn("Standup", agenda)
        self.assertIn("Dentist", agenda)
        self.assertIn("Bring insurance", agenda)
        self.assertIn("28 December 2026", agenda)
        empty_agenda = calendar.format_agenda(calendar.parse_date("2026-12-25"))
        self.assertEqual(empty_agenda.splitlines()[1], "  No events.")

        hits = calendar.search_events("insurance")
        self.assertEqual([event.title for event in hits], ["Dentist"])
        self.assertEqual([event.title for event in calendar.search_events("STANDUP")], ["Standup"])
        self.assertEqual(calendar.search_events("  "), [])
        self.assertEqual(calendar.search_events("zzz-nothing"), [])

        rendered = calendar.render_month(2026, 12, today=calendar.parse_date("2026-12-21"))
        self.assertIn("December 2026", rendered)
        self.assertIn("Mon", rendered)
        self.assertIn("21*", rendered)
        self.assertIn("28", rendered)
        self.assertEqual(rendered.count("*"), 4)
        smart = calendar.render_month(
            2026, 12, today=calendar.parse_date("2026-12-21"), week_start=6, show_week_numbers=False
        )
        self.assertIn("Sun", smart.splitlines()[1])
        self.assertIn("Sat", smart.splitlines()[1])
        no_events = calendar.render_month(2026, 11)
        self.assertEqual(no_events.count("*"), 0)
        summary = calendar.format_month_summary(2026, 12)
        self.assertIn("December 2026:", summary)
        self.assertIn("21: Standup", summary)
        self.assertIn("28: Standup, Dentist", summary)

    def test_upcoming_and_range(self) -> None:
        self._seed()
        start = calendar.parse_date("2026-12-21")
        end = calendar.parse_date("2026-12-28")
        pairs = calendar.events_in_range(start, end)
        by_day: dict[str, list[str]] = {}
        for day, event in pairs:
            by_day.setdefault(day.isoformat(), []).append(event.title)
        self.assertEqual(by_day["2026-12-21"], ["Standup"])
        self.assertEqual(by_day["2026-12-28"], ["Standup", "Dentist"])
        self.assertNotIn("2026-12-22", by_day)
        self.assertEqual(calendar.events_in_range(end, start), [])
        upcoming = calendar.upcoming_events(
            days=8,
            now=datetime.datetime(2026, 12, 21, 8, 0),
        )
        self.assertTrue(upcoming)
        days = {day for day, _event in upcoming}
        self.assertIn(start, days)
        self.assertIn(end, days)
        self.assertNotIn(calendar.parse_date("2026-12-29"), days)
        self.assertTrue(all(start <= day <= calendar.parse_date("2026-12-29") for day in days))

    def test_remove_event_and_no_id_reuse(self) -> None:
        dentist, _standup, _repeat, _doc = self._seed()
        removed, doc = calendar.remove_event(dentist.id)
        self.assertEqual(removed.title, "Dentist")
        self.assertEqual(sorted(event.id for event in doc.events), [2, 3])
        self.assertEqual(len(doc.events), 2)
        new_event, doc = calendar.add_event(title="New", date="2027-01-02", document=doc)
        self.assertEqual(new_event.id, 4)
        with self.assertRaises(calendar.CalendarError) as caught:
            calendar.remove_event(999)
        self.assertEqual(caught.exception.code, "event-not-found")
        with self.assertRaises(calendar.CalendarError) as caught:
            calendar.remove_event(0)
        self.assertEqual(caught.exception.code, "invalid-id")
        with self.assertRaises(calendar.CalendarError):
            calendar.remove_event(True)

    def test_export_and_import_ics(self) -> None:
        _dentist, standup, _repeat, doc = self._seed()
        ics = calendar.export_ics(doc, calendar_name="Copper Test")
        self.assertIn("BEGIN:VCALENDAR", ics)
        self.assertIn("X-WR-CALNAME:Copper Test", ics)
        self.assertIn("BEGIN:VEVENT", ics)
        self.assertIn("UID:copper-1@localhost", ics)
        self.assertIn("DTSTART:20261228T093000", ics)
        self.assertIn("RRULE:FREQ=WEEKLY", ics)
        self.assertIn("X-COPPER-UNTIL:20270111", ics)
        self.assertIn("END:VCALENDAR", ics)
        self.assertIn("\r\n", ics)

        empty = calendar.CalendarDocument((), 1)
        imported = calendar.import_ics(ics, document=empty, save=False)
        self.assertEqual(imported["added"], 3)
        self.assertEqual(imported["skipped"], 0)
        self.assertEqual(imported["total"], 3)
        imported_doc = imported["document"]
        self.assertEqual(len(imported_doc.events), 3)
        self.assertTrue(set(empty.events).isdisjoint(set(imported_doc.events)))
        self.assertEqual(
            sorted(event.title for event in imported_doc.events),
            ["Dentist", "Pay rent", "Standup"],
        )

        malformed = (
            "BEGIN:VCALENDAR\r\nVERSION:2.0\r\n"
            "BEGIN:VEVENT\r\nUID:bad@example.test\r\nSUMMARY:No start\r\nEND:VEVENT\r\n"
            "BEGIN:VEVENT\r\nUID:good@example.test\r\nDTSTART;VALUE=DATE:20270105\r\n"
            "SUMMARY:Imported\\, event\r\nDESCRIPTION:line one\\nline two\r\nEND:VEVENT\r\n"
            "BEGIN:VEVENT\r\nUID:bad2@example.test\r\nDTSTART:not-a-date\r\nSUMMARY:Bad date\r\nEND:VEVENT\r\n"
            "END:VCALENDAR\r\n"
        )
        base = calendar.CalendarDocument((), 1)
        result = calendar.import_ics(malformed, document=base, save=False)
        self.assertEqual(result["added"], 1)
        self.assertEqual(result["skipped"], 2)
        self.assertEqual(result["total"], 1)
        imported_event = result["document"].events[0]
        self.assertEqual(imported_event.title, "Imported, event")
        self.assertEqual(imported_event.date.isoformat(), "2027-01-05")
        self.assertEqual(imported_event.notes, "line one\nline two")

        with self.assertRaises(calendar.CalendarError) as caught:
            calendar.import_ics("x" * (1024 * 1024 + 1), document=base, save=True)
        self.assertEqual(caught.exception.code, "ics-too-large")
        with self.assertRaises(calendar.CalendarError) as caught:
            calendar.import_ics(None, document=base, save=False)  # type: ignore[arg-type]
        self.assertEqual(caught.exception.code, "invalid-ics")

    def test_load_calendar_tolerates_bad_documents(self) -> None:
        path = calendar.calendar_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("{broken", encoding="utf-8")
        doc = calendar.load_calendar()
        self.assertEqual(doc.events, ())
        self.assertEqual(doc.next_id, 1)
        path.write_text(json.dumps([{"id": 1, "title": "List", "date": "2026-12-01"}, {"id": -1, "title": "Bad", "date": "2026-12-01"}]), encoding="utf-8")
        doc = calendar.load_calendar()
        self.assertEqual([event.title for event in doc.events], ["List"])
        self.assertTrue(doc.warnings)
        path.write_text(json.dumps({"events": "nope"}), encoding="utf-8")
        doc = calendar.load_calendar()
        self.assertEqual(doc.events, ())
        self.assertTrue(doc.warnings)

    def test_date_helpers(self) -> None:
        self.assertEqual(calendar.parse_month("2026-12"), (2026, 12))
        self.assertEqual(calendar.shift_month(2026, 1, -2), (2025, 11))
        self.assertEqual(calendar.shift_month(2026, 12, 1), (2027, 1))
        with self.assertRaises(calendar.CalendarError):
            calendar.parse_date("2026/12/01")
        with self.assertRaises(calendar.CalendarError):
            calendar.parse_time("9am")


# ---------------------------------------------------------------------------
# Waybar
# ---------------------------------------------------------------------------


def strip_jsonc(text: str) -> str:
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("//")
    )


class WaybarTests(IsolatedEnvTestCase):
    def test_catalog_matches_module_order_and_actions(self) -> None:
        catalog = waybar.module_catalog()
        self.assertEqual([item["name"] for item in catalog], list(waybar.WAYBAR_MODULES))
        from copper_desktop.actions import ACTIONS
        from copper_desktop.panel import TAB_ORDER

        for item in catalog:
            with self.subTest(module=item["name"]):
                self.assertTrue(item["title"])
                self.assertTrue(item["description"])
                self.assertGreater(item["interval"], 0)
                for field in ("click",):
                    value = item[field]
                    parts = value.split()
                    self.assertTrue(parts, f"{item['name']} has no {field}")
                    if parts[0] == "panel":
                        self.assertEqual(len(parts), 2)
                        self.assertIn(parts[1], TAB_ORDER)
                    else:
                        self.assertIn(parts[0], ACTIONS)
                for field in ("alternate_click", "scroll_up", "scroll_down"):
                    value = item[field]
                    if not value:
                        continue
                    parts = value.split()
                    if parts[0] == "panel":
                        self.assertEqual(len(parts), 2)
                        self.assertIn(parts[1], TAB_ORDER)
                    else:
                        self.assertIn(parts[0], ACTIONS)
        self.assertEqual(len(catalog), 11)
        self.assertEqual(waybar.module_info("audio").click_action, "audio-mute")
        self.assertEqual(waybar.module_info("media").alternate_click_action, "panel dashboard")
        with self.assertRaises(CopperError):
            waybar.module_info("not-a-module")

    def test_shipped_config_matches_specs(self) -> None:
        config = json.loads(strip_jsonc((SKEL / "waybar" / "config.jsonc").read_text(encoding="utf-8")))
        specs = waybar.config_module_specs(settings=Settings(self.tmp / "settings.json"))
        self.assertEqual(set(specs), {f"custom/{name}" for name in waybar.WAYBAR_MODULES})
        for key, spec in specs.items():
            with self.subTest(module=key):
                self.assertIn(key, config)
                self.assertEqual(config[key], spec)
                self.assertTrue(spec["exec"].endswith("copper-waybar " + key.split("/", 1)[1]))
                self.assertEqual(spec["return-type"], "json")
                self.assertIsInstance(spec["interval"], int)
                self.assertGreater(spec["interval"], 0)
                self.assertTrue(spec["on-click"].startswith("~/.config/copper-desktop/bin/copper-hub action "))
        workspaces = config["custom/workspaces"]
        self.assertEqual(workspaces["on-click"], "niri msg action toggle-overview")
        wired = config["modules-left"] + config["modules-center"] + config["modules-right"]
        for module in ("custom/workspaces", "custom/window", "clock", "tray"):
            self.assertIn(module, wired)
        for name in waybar.WAYBAR_MODULES:
            self.assertIn(f"custom/{name}", wired)

    def test_network_module_opens_quick_settings_and_keeps_wifi_toggle(self) -> None:
        info = waybar.module_info("network")
        self.assertEqual(info.click_action, "quick-settings")
        self.assertEqual(info.alternate_click_action, "wifi-toggle")
        self.assertIn("quick settings", info.description.lower())
        config = json.loads(strip_jsonc((SKEL / "waybar" / "config.jsonc").read_text(encoding="utf-8")))
        network_cfg = config["custom/network"]
        self.assertTrue(network_cfg["on-click"].endswith("copper-hub action quick-settings"))
        self.assertTrue(network_cfg["on-click-right"].endswith("copper-hub action wifi-toggle"))
        self.assertIn("quick-settings", actions.ACTIONS)
        self.assertEqual(actions.ACTIONS["quick-settings"].category, "desktop")

    def test_render_module_shape_for_every_module(self) -> None:
        store = Settings(self.tmp / "settings.json")
        for name in waybar.WAYBAR_MODULES:
            with self.subTest(module=name):
                payload = waybar.render_module(name, settings=store)
                self.assertEqual(payload["name"], name)
                for key in ("text", "tooltip", "class", "alt"):
                    self.assertIn(key, payload)
                    self.assertIsInstance(payload[key], str)
                self.assertTrue(payload["class"])
                self.assertTrue(payload["alt"])
                json.loads(waybar.module_json(name, settings=store))
        all_modules = waybar.render_all(settings=store)
        self.assertEqual(list(all_modules), list(waybar.WAYBAR_MODULES))
        self.assertTrue(all(item["name"] == key for key, item in all_modules.items()))
        for name in waybar.WAYBAR_MODULES:
            text = waybar.module_text(all_modules[name])
            self.assertTrue(text)
            self.assertNotIn("\n", text)

    def test_error_payload_shape_and_unknown_module(self) -> None:
        payload = waybar._error_payload("audio", CopperError("wpctl is missing\nwith\nlines"))
        self.assertEqual(payload["name"], "audio")
        self.assertEqual(payload["text"], "")
        self.assertEqual(payload["class"], "unavailable")
        self.assertEqual(payload["alt"], "unavailable")
        self.assertIn("wpctl is missing", payload["tooltip"])
        self.assertNotIn("\n", payload["tooltip"])
        with self.assertRaises(CopperError):
            waybar.render_module("not-a-module", settings=Settings(self.tmp / "settings.json"))


# ---------------------------------------------------------------------------
# Network safety
# ---------------------------------------------------------------------------


class NetworkTests(IsolatedEnvTestCase):
    def test_connect_password_stays_out_of_argv(self) -> None:
        secret = "s3cret-WiFi-pass"
        result = CommandResult(("nmcli",), 0, stdout="Device successfully activated\n")
        with mock.patch.object(network, "have", return_value=True), mock.patch.object(
            network, "run", return_value=result
        ) as runner:
            connected = network.connect_wifi(
                "CopperNet", secret, interface="wlan0", hidden=True
            )
        self.assertEqual(
            runner.call_args.args[0],
            [
                "nmcli",
                "--ask",
                "device",
                "wifi",
                "connect",
                "CopperNet",
                "ifname",
                "wlan0",
                "hidden",
                "yes",
            ],
        )
        self.assertNotIn(secret, " ".join(runner.call_args.args[0]))
        self.assertEqual(runner.call_args.kwargs["input_text"], secret + "\n")
        self.assertGreater(runner.call_args.kwargs["timeout"], 0)
        self.assertTrue(connected["connected"])
        self.assertEqual(connected["ssid"], "CopperNet")
        self.assertEqual(connected["interface"], "wlan0")

    def test_connect_without_password_does_not_use_ask(self) -> None:
        result = CommandResult(("nmcli",), 0, stdout="ok\n")
        with mock.patch.object(network, "have", return_value=True), mock.patch.object(
            network, "run", return_value=result
        ) as runner:
            network.connect_wifi("OpenNet")
        argv = runner.call_args.args[0]
        self.assertEqual(argv, ["nmcli", "device", "wifi", "connect", "OpenNet"])
        self.assertNotIn("--ask", argv)
        self.assertIsNone(runner.call_args.kwargs["input_text"])

    def test_failed_connection_is_reported(self) -> None:
        result = CommandResult(("nmcli",), 10, stderr="Error: Connection activation failed\n")
        with mock.patch.object(network, "have", return_value=True), mock.patch.object(
            network, "run", return_value=result
        ):
            with self.assertRaises(CopperError) as caught:
                network.connect_wifi("CopperNet", "secret")
        self.assertEqual(caught.exception.code, "wifi-connect-failed")
        self.assertNotIn("secret", caught.exception.message)
        with mock.patch.object(network, "have", return_value=False):
            with self.assertRaises(CopperError) as caught:
                network.connect_wifi("CopperNet")
        self.assertEqual(caught.exception.code, "missing-nmcli")

    def test_validation_rejects_bad_inputs_before_running(self) -> None:
        self.assertEqual(network._valid_interface("wlan0+"), "wlan0+")
        self.assertEqual(network._valid_interface("wlx001122334455"), "wlx001122334455")
        cases = (
            ("ssid", dict(ssid=""), "invalid-ssid"),
            ("ssid", dict(ssid="-leading-dash"), "invalid-ssid"),
            ("ssid", dict(ssid="a" * 33), "invalid-ssid"),
            ("ssid", dict(ssid="line\nbreak"), "invalid-ssid"),
            ("password", dict(ssid="Net", password=""), "invalid-password"),
            ("password", dict(ssid="Net", password="bad\npass"), "invalid-password"),
            ("password", dict(ssid="Net", password="a" * 129), "invalid-password"),
            ("interface", dict(ssid="Net", interface="wlan0;rm"), "invalid-interface"),
            ("interface", dict(ssid="Net", interface=".hidden"), "invalid-interface"),
            ("interface", dict(ssid="Net", interface="x" * 16), "invalid-interface"),
        )
        for label, kwargs, code in cases:
            with self.subTest(label=label, kwargs=kwargs):
                with mock.patch.object(network, "have", return_value=True), mock.patch.object(
                    network, "run"
                ) as runner:
                    with self.assertRaises(CopperError) as caught:
                        network.connect_wifi(**kwargs)
                    self.assertEqual(caught.exception.code, code)
                    runner.assert_not_called()

    def _sysfs_fixture(self) -> Path:
        sysfs = self.tmp / "sysfs"
        net = sysfs / "class" / "net"
        net.mkdir(parents=True)
        devices = sysfs / "devices"
        drivers = sysfs / "drivers"
        for path in (
            net / "wlan0",
            net / "wlan1",
            net / "wvlan0",
            net / "vwdrv0",
            net / "plain0",
            net / "dangling",
            devices / "pci0000:00" / "0000:00:14.3" / "net" / "wlan0",
            devices / "pci0000:00" / "0000:00:15.0" / "net" / "wvlan0",
            devices / "pci0000:00" / "0000:00:16.0" / "net" / "vwdrv0",
            devices / "virtual" / "net" / "wlan1",
            drivers / "mt7921e",
            drivers / "virt_wifi",
        ):
            path.mkdir(parents=True)
        self.symlink_or_skip(
            devices / "pci0000:00" / "0000:00:14.3" / "net" / "wlan0", net / "wlan0" / "device"
        )
        self.symlink_or_skip(drivers / "mt7921e", net / "wlan0" / "device" / "driver")
        self.symlink_or_skip(devices / "virtual" / "net" / "wlan1", net / "wlan1" / "device")
        self.symlink_or_skip(
            devices / "pci0000:00" / "0000:00:15.0" / "net" / "wvlan0", net / "wvlan0" / "device"
        )
        self.symlink_or_skip(drivers / "mt7921e", net / "wvlan0" / "device" / "driver")
        self.symlink_or_skip(net / "wlan0", net / "wvlan0" / "lower_wlan0")
        self.symlink_or_skip(
            devices / "pci0000:00" / "0000:00:16.0" / "net" / "vwdrv0", net / "vwdrv0" / "device"
        )
        self.symlink_or_skip(drivers / "virt_wifi", net / "vwdrv0" / "device" / "driver")
        self.symlink_or_skip(sysfs / "devices" / "pci0000:00" / "0000:00:99.0" / "net" / "gone", net / "dangling" / "device")
        return net

    def test_interface_backing_classifies_physical_and_virtual(self) -> None:
        net = self._sysfs_fixture()
        expected = {
            "wlan0": "physical",
            "wlan1": "virtual",  # devices/virtual path (mac80211_hwsim)
            "wvlan0": "virtual",  # virt_wifi inherits the physical lower device
            "vwdrv0": "virtual",  # virt_wifi driver name
            "plain0": "virtual",  # no device link
            "dangling": "virtual",  # dangling device link
            "wlan9": "unknown",  # absent sysfs entry is a fallback
            "wlan0+": "unknown",  # Linux permits plus in interface names
            "x" * 16: "virtual",  # Linux interface names are limited to 15 bytes
            "": "virtual",
            ".": "virtual",
            "..": "virtual",
            ".hidden": "virtual",
            "bad/name": "virtual",
            "bad name": "virtual",
        }
        with mock.patch.object(network, "_SYSFS_NET", net):
            for iface, want in expected.items():
                with self.subTest(iface=iface):
                    self.assertEqual(network._interface_backing(iface), want)

    def test_devices_filters_virtual_wifi(self) -> None:
        net = self._sysfs_fixture()
        raw = [
            network.NetworkDevice("wlan1", "wifi", "disconnected", ""),
            network.NetworkDevice("wvlan0", "wifi", "disconnected", ""),
            network.NetworkDevice("wlan9", "wifi", "disconnected", ""),
            network.NetworkDevice("wlan0", "wifi", "connected", "Home"),
            network.NetworkDevice("eth0", "ethernet", "connected", "Wired"),
        ]
        with mock.patch.object(network, "_SYSFS_NET", net), mock.patch.object(
            network, "_all_devices", return_value=raw
        ):
            devices = network._devices()
        self.assertEqual(
            [device.device for device in devices], ["wlan9", "wlan0", "eth0"]
        )

    def test_scan_and_connect_pin_the_real_interface(self) -> None:
        net = self._sysfs_fixture()
        raw = [
            network.NetworkDevice("wlan1", "wifi", "disconnected", ""),
            network.NetworkDevice("wvlan0", "wifi", "disconnected", ""),
            network.NetworkDevice("wlan0", "wifi", "disconnected", ""),
        ]
        scan_result = CommandResult(
            ("nmcli",),
            0,
            stdout=":CopperNet:80:WPA2:130 Mbit/s:36\n",
        )
        connect_result = CommandResult(
            ("nmcli",), 0, stdout="Device successfully activated\n"
        )
        with mock.patch.object(network, "_SYSFS_NET", net), mock.patch.object(
            network, "have", return_value=True
        ), mock.patch.object(network, "_radio_enabled", return_value=True), mock.patch.object(
            network, "_all_devices", return_value=raw
        ), mock.patch.object(network, "run", return_value=scan_result) as runner:
            networks = network.scan_wifi()
        self.assertEqual([item.ssid for item in networks], ["CopperNet"])
        argv = runner.call_args.args[0]
        self.assertEqual(argv[-2:], ["ifname", "wlan0"])
        self.assertIn("--rescan", argv)

        with mock.patch.object(network, "_SYSFS_NET", net), mock.patch.object(
            network, "have", return_value=True
        ), mock.patch.object(
            network, "_all_devices", return_value=raw
        ), mock.patch.object(network, "run", return_value=connect_result) as runner:
            connected = network.connect_wifi("CopperNet", "s3cret-pass")
        self.assertEqual(
            runner.call_args.args[0],
            [
                "nmcli",
                "--ask",
                "device",
                "wifi",
                "connect",
                "CopperNet",
                "ifname",
                "wlan0",
            ],
        )
        self.assertNotIn("s3cret-pass", " ".join(runner.call_args.args[0]))
        self.assertEqual(connected["interface"], "wlan0")

    def test_scan_and_connect_fall_back_to_unknown_interface(self) -> None:
        net = self._sysfs_fixture()
        raw = [network.NetworkDevice("wlan9", "wifi", "disconnected", "")]
        result = CommandResult(("nmcli",), 0, stdout="")
        with mock.patch.object(network, "_SYSFS_NET", net), mock.patch.object(
            network, "have", return_value=True
        ), mock.patch.object(network, "_radio_enabled", return_value=True), mock.patch.object(
            network, "_all_devices", return_value=raw
        ), mock.patch.object(network, "run", return_value=result) as runner:
            network.scan_wifi(rescan=False)
        self.assertEqual(runner.call_args.args[0][-2:], ["ifname", "wlan9"])
        with mock.patch.object(network, "_SYSFS_NET", net), mock.patch.object(
            network, "have", return_value=True
        ), mock.patch.object(
            network, "_all_devices", return_value=raw
        ), mock.patch.object(network, "run", return_value=result) as runner:
            network.connect_wifi("OpenNet")
        self.assertEqual(runner.call_args.args[0][-2:], ["ifname", "wlan9"])

    def test_virtual_only_and_explicit_virtual_are_rejected(self) -> None:
        net = self._sysfs_fixture()
        virtual_only = [
            network.NetworkDevice("wlan1", "wifi", "disconnected", ""),
            network.NetworkDevice("wvlan0", "wifi", "disconnected", ""),
            network.NetworkDevice("vwdrv0", "wifi", "disconnected", ""),
        ]
        with mock.patch.object(network, "_SYSFS_NET", net), mock.patch.object(
            network, "have", return_value=True
        ), mock.patch.object(network, "_radio_enabled", return_value=True), mock.patch.object(
            network, "_all_devices", return_value=virtual_only
        ), mock.patch.object(network, "run") as runner:
            with self.assertRaises(CopperError) as caught:
                network.scan_wifi()
            self.assertEqual(caught.exception.code, "no-wifi-adapter")
            with self.assertRaises(CopperError) as caught:
                network.connect_wifi("CopperNet")
            self.assertEqual(caught.exception.code, "no-wifi-adapter")
            runner.assert_not_called()

        with mock.patch.object(network, "_SYSFS_NET", net), mock.patch.object(
            network, "have", return_value=True
        ), mock.patch.object(network, "_radio_enabled", return_value=True), mock.patch.object(
            network, "run"
        ) as runner:
            for call in (
                lambda: network.scan_wifi(interface="wlan1"),
                lambda: network.scan_wifi(interface="wvlan0"),
                lambda: network.connect_wifi("CopperNet", interface="wlan1"),
            ):
                with self.assertRaises(CopperError) as caught:
                    call()
                self.assertEqual(caught.exception.code, "virtual-interface")
            runner.assert_not_called()

    def test_network_safe_strips_escapes(self) -> None:
        cleaned = network.network_safe("\x1b[31mred\x1b[0m\x07")
        self.assertEqual(cleaned, "red")
        self.assertLessEqual(len(network.network_safe("x" * 200)), 64)

    def test_network_summary_texts_and_classes(self) -> None:
        def state(**overrides):
            values = dict(
                available=True,
                wifi_enabled=True,
                connected=False,
                kind="",
                interface="",
                connection="",
                devices=(),
                detail="",
            )
            values.update(overrides)
            return network.NetworkState(**values)

        wifi = (network.NetworkDevice("wlan0", "wifi", "disconnected", ""),)
        cases = (
            (
                "unavailable",
                state(available=False, detail="nmcli is not installed"),
                "net off",
                "unavailable",
                "nmcli is not installed",
            ),
            (
                "radio off",
                state(wifi_enabled=False, devices=wifi),
                "wifi off",
                "disabled",
                "Click for quick settings",
            ),
            (
                "wifi disconnected",
                state(devices=wifi),
                "wifi ›",
                "disconnected",
                "right-click toggles Wi-Fi",
            ),
            (
                "no wifi adapter",
                state(devices=(network.NetworkDevice("eth0", "ethernet", "disconnected", ""),)),
                "offline",
                "disconnected",
                "Click for quick settings",
            ),
            (
                "wifi connected",
                state(
                    connected=True,
                    kind="wifi",
                    interface="wlan0",
                    connection="CopperNet",
                    devices=(network.NetworkDevice("wlan0", "wifi", "connected", "CopperNet"),),
                ),
                "wifi CopperNet ›",
                "wifi",
                "quick settings",
            ),
            (
                "wifi connected sanitised",
                state(
                    connected=True,
                    kind="wifi",
                    interface="wlan0",
                    connection="\x1b[31mCopperNet\x1b[0m",
                    devices=(network.NetworkDevice("wlan0", "wifi", "connected", "CopperNet"),),
                ),
                "wifi CopperNet ›",
                "wifi",
                "quick settings",
            ),
            (
                "ethernet connected",
                state(
                    connected=True,
                    kind="ethernet",
                    interface="eth0",
                    connection="Wired",
                    devices=(network.NetworkDevice("eth0", "ethernet", "connected", "Wired"),),
                ),
                "eth ›",
                "ethernet",
                "quick settings",
            ),
            (
                "other link connected",
                state(
                    connected=True,
                    kind="wireguard",
                    interface="wg0",
                    connection="wg0",
                    devices=(network.NetworkDevice("wg0", "wireguard", "connected", "wg0"),),
                ),
                "wireguard ›",
                "ethernet",
                "quick settings",
            ),
        )
        for label, fake, text, css, tooltip in cases:
            with self.subTest(case=label), mock.patch.object(
                network, "network_state", return_value=fake
            ):
                payload = network.network_summary()
                self.assertEqual(payload["text"], text)
                self.assertEqual(payload["class"], css)
                self.assertIn(tooltip, payload["tooltip"])
                self.assertNotIn("\x1b", payload["text"])
                self.assertNotIn("\n", payload["text"])

    def test_network_summary_passes_configured_interface(self) -> None:
        fake = network.NetworkState(True, True, False)
        with mock.patch.object(network, "network_state", return_value=fake) as state:
            network.network_summary("wlan7")
        state.assert_called_once_with("wlan7")


# ---------------------------------------------------------------------------
# Quick settings
# ---------------------------------------------------------------------------


class QuickSettingsTests(IsolatedEnvTestCase):
    def _store(self) -> Settings:
        return Settings(self.tmp / "settings.json")

    def _base_snapshot(self, **overrides) -> quick_settings.QuickSettingsSnapshot:
        values = dict(
            theme_id="tokyo-night",
            network=quick_settings.NetworkQuickState(True, wifi_present=True, wifi_enabled=True),
            bluetooth=quick_settings.BluetoothQuickState(True),
            notifications=quick_settings.NotificationsQuickState(True),
            idle=quick_settings.IdleQuickState(True),
            power=quick_settings.PowerQuickState(True),
            brightness=quick_settings.BrightnessQuickState(True),
            volume=quick_settings.VolumeQuickState(True),
            battery=quick_settings.BatteryQuickState(True),
        )
        values.update(overrides)
        return quick_settings.QuickSettingsSnapshot(**values)

    def test_collect_snapshot_degrades_when_every_backend_fails(self) -> None:
        patches = (
            mock.patch.object(themes, "current_theme_id", side_effect=RuntimeError("theme boom")),
            mock.patch.object(network, "network_state", side_effect=RuntimeError("net boom")),
            mock.patch.object(bluetooth, "bluetooth_state", side_effect=RuntimeError("bt boom")),
            mock.patch.object(desktop_services, "notification_state", side_effect=RuntimeError("notify boom")),
            mock.patch.object(desktop_services, "idle_status", side_effect=RuntimeError("idle boom")),
            mock.patch.object(hardware, "power_profile_state", side_effect=RuntimeError("power boom")),
            mock.patch.object(hardware, "brightness_state", side_effect=RuntimeError("brightness boom")),
            mock.patch.object(audio, "audio_state", side_effect=RuntimeError("audio boom")),
            mock.patch.object(hardware, "battery_state", side_effect=RuntimeError("battery boom")),
        )
        for patcher in patches:
            patcher.start()
            self.addCleanup(patcher.stop)

        snapshot = quick_settings.collect_snapshot(self._store())
        self.assertEqual(snapshot.theme_id, themes.DEFAULT_THEME)
        for part in (
            snapshot.network,
            snapshot.bluetooth,
            snapshot.notifications,
            snapshot.idle,
            snapshot.power,
            snapshot.brightness,
            snapshot.volume,
            snapshot.battery,
        ):
            self.assertFalse(part.available)
        self.assertIn("net boom", snapshot.network.detail)
        self.assertIn("audio boom", snapshot.volume.detail)
        self.assertEqual(snapshot.networks, ())
        self.assertEqual(snapshot.scan_error, "")
        payload = snapshot.as_dict()
        self.assertEqual(payload["app_id"], "copper-quick-settings")
        self.assertEqual(payload["theme"], "tokyo-night")
        self.assertIn("Unavailable", quick_settings.format_snapshot(snapshot))
        for key in (
            "network",
            "bluetooth",
            "notifications",
            "idle",
            "power",
            "brightness",
            "volume",
            "battery",
        ):
            self.assertIn(key, payload)
            self.assertNotIn("\n", str(payload[key].get("detail", "")))

    def test_collect_snapshot_translates_backend_states(self) -> None:
        net_state = network.NetworkState(
            True,
            True,
            True,
            kind="wifi",
            interface="wlan0",
            connection="CopperNet",
            devices=(network.NetworkDevice("wlan0", "wifi", "connected", "CopperNet"),),
        )
        bt_state = bluetooth.BluetoothState(
            True,
            True,
            devices=(
                bluetooth.BluetoothDevice("AA:BB:CC:DD:EE:FF", "Headset", paired=True, connected=True),
            ),
        )
        notify_state = desktop_services.NotificationState(True, 3, True, False)
        idle_state = desktop_services.IdleState(True, True, pid=123, minutes_remaining=15)
        power_state = hardware.PowerProfileState(
            True, "balanced", ("power-saver", "balanced", "performance")
        )
        brightness_state = hardware.BrightnessState(True, percent=65)
        audio_state = audio.AudioState("wpctl", True, 40, True)
        battery_state = hardware.BatteryState(True, True, 15, "discharging", False, 4.5)
        store = self._store()
        store.set("waybar.network_interface", "wlan0")
        with mock.patch.object(
            network, "network_state", return_value=net_state
        ) as network_state, mock.patch.object(
            bluetooth, "bluetooth_state", return_value=bt_state
        ), mock.patch.object(
            desktop_services, "notification_state", return_value=notify_state
        ), mock.patch.object(
            desktop_services, "idle_status", return_value=idle_state
        ), mock.patch.object(
            hardware, "power_profile_state", return_value=power_state
        ), mock.patch.object(
            hardware, "brightness_state", return_value=brightness_state
        ), mock.patch.object(
            audio, "audio_state", return_value=audio_state
        ), mock.patch.object(
            hardware, "battery_state", return_value=battery_state
        ):
            snapshot = quick_settings.collect_snapshot(store)

        network_state.assert_called_once_with("wlan0")
        self.assertEqual(snapshot.theme_id, "tokyo-night")
        self.assertEqual(snapshot.network.status, "CopperNet")
        self.assertEqual(snapshot.network.icon, "network-wireless-signal-excellent-symbolic")
        self.assertTrue(snapshot.network.active)
        self.assertTrue(snapshot.network.wifi_usable)
        self.assertIn("Connected to CopperNet on wlan0", snapshot.network.summary)

        self.assertEqual(snapshot.bluetooth.status, "Headset")
        self.assertEqual(snapshot.bluetooth.connected_name, "Headset")
        self.assertEqual(snapshot.bluetooth.icon, "bluetooth-active-symbolic")
        self.assertIn("Connected to Headset", snapshot.bluetooth.summary)

        self.assertEqual(snapshot.notifications.status, "On")
        self.assertTrue(snapshot.notifications.active)
        self.assertEqual(snapshot.notifications.icon, "notifications-disabled-symbolic")
        self.assertIn("3 waiting", snapshot.notifications.summary)

        self.assertEqual(snapshot.idle.status, "15 min left")
        self.assertTrue(snapshot.idle.enabled)
        idle_dict = snapshot.idle.as_dict()
        self.assertIs(idle_dict["active"], True)
        self.assertNotIn("active_tile", idle_dict)
        self.assertIn("about 15 min", snapshot.idle.summary)

        self.assertEqual(snapshot.power.status, "Balanced")
        self.assertEqual(snapshot.power.icon, "power-profile-balanced-symbolic")
        self.assertIn("power-saver, balanced, performance", snapshot.power.summary)

        self.assertEqual(snapshot.brightness.status, "65%")
        self.assertEqual(snapshot.brightness.percent, 65)
        self.assertEqual(snapshot.volume.status, "Muted")
        self.assertTrue(snapshot.volume.muted)
        self.assertEqual(snapshot.volume.icon, "audio-volume-muted-symbolic")

        self.assertEqual(snapshot.battery.status, "15% · discharging")
        self.assertEqual(snapshot.battery.tone, "warning")
        battery_dict = snapshot.battery.as_dict()
        self.assertEqual(battery_dict["status"], "discharging")
        self.assertEqual(battery_dict["label"], "15% · discharging")
        self.assertEqual(battery_dict["tone"], "warning")
        self.assertIn("Power draw 4.50 W", snapshot.battery.summary)
        self.assertIn("AC adapter: offline", snapshot.battery.summary)

    def test_state_edge_cases_and_snapshot_text(self) -> None:
        entry = quick_settings.WifiEntry.from_network(
            network.WifiNetwork("Cafe", 200, "--", False, "54 Mbit/s", "6")
        )
        self.assertEqual(entry.ssid, "Cafe")
        self.assertEqual(entry.signal, 100)
        self.assertEqual(entry.security, "open")
        self.assertFalse(entry.secured)
        clamped = quick_settings.WifiEntry.from_network(
            network.WifiNetwork("Low", -20, "", True)
        )
        self.assertEqual(clamped.signal, 0)
        self.assertFalse(clamped.secured)
        self.assertTrue(quick_settings.WifiEntry("Net", 50, "WPA2", False).secured)
        self.assertTrue(entry.as_dict()["signal"] == 100)

        unavailable = quick_settings.NetworkQuickState(False, detail="nmcli missing")
        self.assertEqual(unavailable.status, "Unavailable")
        self.assertFalse(unavailable.active)
        self.assertFalse(unavailable.wifi_usable)
        self.assertEqual(unavailable.icon, "network-offline-symbolic")

        radio_off = quick_settings.NetworkQuickState(
            True, wifi_present=True, wifi_enabled=False
        )
        self.assertEqual(radio_off.status, "Off")
        self.assertFalse(radio_off.active)
        self.assertFalse(radio_off.wifi_usable)
        self.assertEqual(radio_off.icon, "network-wireless-offline-symbolic")

        ethernet = quick_settings.NetworkQuickState(
            True,
            wifi_present=True,
            wifi_enabled=True,
            connected=True,
            kind="ethernet",
            interface="eth0",
            connection="Wired",
        )
        self.assertEqual(ethernet.status, "Ethernet connected")
        self.assertTrue(ethernet.active)
        self.assertIn("Connected via ethernet", ethernet.summary)

        no_adapter = quick_settings.NetworkQuickState(True)
        self.assertEqual(no_adapter.status, "No adapter")
        self.assertIn("No Wi-Fi adapter", no_adapter.summary)

        self.assertEqual(
            quick_settings.BatteryQuickState(True, True, 5, "discharging").tone, "critical"
        )
        self.assertEqual(
            quick_settings.BatteryQuickState(True, True, 5, "charging").tone, "charging"
        )
        self.assertEqual(
            quick_settings.BatteryQuickState(True, True, 80, "full").tone, "charging"
        )
        self.assertEqual(quick_settings.BatteryQuickState(True, False).tone, "normal")
        ac = quick_settings.BatteryQuickState(True, False, detail="No battery (AC power)")
        self.assertEqual(ac.status, "AC power")
        self.assertEqual(ac.icon, "battery-symbolic")

        off_idle = quick_settings.IdleQuickState(True, False)
        self.assertEqual(off_idle.status, "Off")
        self.assertFalse(off_idle.enabled)
        self.assertEqual(
            quick_settings.IdleQuickState(False, detail="no systemd-inhibit").status,
            "Unavailable",
        )

        snapshot = self._base_snapshot(
            networks=(entry, quick_settings.WifiEntry("Home", 70, "WPA2", True)),
        )
        text = quick_settings.format_snapshot(snapshot)
        self.assertTrue(text.startswith("Copper quick settings — tokyo-night"))
        self.assertIn("Wi-Fi networks (2):", text)
        self.assertIn("* Home", text)
        self.assertIn("- Cafe", text)
        error_snapshot = self._base_snapshot(scan_error="nmcli is missing")
        self.assertIn("Wi-Fi scan: nmcli is missing", quick_settings.format_snapshot(error_snapshot))

    def test_scan_and_connect_pin_interface_and_password(self) -> None:
        store = self._store()
        store.set("waybar.network_interface", "wlan0")
        found = [
            network.WifiNetwork("CopperNet", 80, "WPA2", True, "130 Mbit/s", "36"),
            network.WifiNetwork("OpenCafe", 55, "", False, "54 Mbit/s", "6"),
            network.WifiNetwork("", 30, "open", False),
        ]
        with mock.patch.object(network, "scan_wifi", return_value=found) as scanner:
            entries = quick_settings.scan_networks(settings=store)
        scanner.assert_called_once_with(rescan=True, interface="wlan0")
        self.assertEqual([item.ssid for item in entries], ["CopperNet", "OpenCafe"])
        self.assertTrue(entries[0].secured)
        self.assertTrue(entries[0].in_use)
        self.assertFalse(entries[1].secured)

        with mock.patch.object(network, "scan_wifi", return_value=found) as scanner:
            quick_settings.scan_networks(rescan=False, interface="wlan1", settings=store)
        scanner.assert_called_once_with(rescan=False, interface="wlan1")

        snapshot = self._base_snapshot()
        with mock.patch.object(
            quick_settings,
            "scan_networks",
            side_effect=CopperError("scan boom\nsecond line", code="wifi-scan-failed"),
        ):
            degraded = quick_settings.with_scan(snapshot, settings=store)
        self.assertEqual(degraded.networks, ())
        self.assertIn("scan boom", degraded.scan_error)
        self.assertNotIn("\n", degraded.scan_error)
        self.assertEqual(snapshot.scan_error, "")

        with mock.patch.object(
            quick_settings, "scan_networks", return_value=tuple(entries)
        ):
            scanned = quick_settings.with_scan(snapshot, settings=store)
        self.assertEqual(len(scanned.networks), 2)
        self.assertEqual(scanned.scan_error, "")

        with mock.patch.object(
            network, "connect_wifi", return_value={"connected": True}
        ) as connect:
            result = quick_settings.connect_network(store, "CopperNet", "s3cret-pass")
        self.assertTrue(result["connected"])
        connect.assert_called_once_with("CopperNet", "s3cret-pass", interface="wlan0")
        with mock.patch.object(
            network, "connect_wifi", return_value={"connected": True}
        ) as connect:
            quick_settings.connect_network(store, "OpenCafe", None)
        connect.assert_called_once_with("OpenCafe", None, interface="wlan0")
        with mock.patch.object(
            network, "disconnect_wifi", return_value={"connected": False}
        ) as disconnect:
            quick_settings.disconnect_network(store)
        disconnect.assert_called_once_with("wlan0")

    def test_actions_delegate_to_backends(self) -> None:
        store = self._store()
        store.set("idle.default_minutes", 20)
        with mock.patch.object(network, "set_wifi_enabled", return_value={"wifi_enabled": True}) as fn:
            quick_settings.set_wifi(store, True)
            fn.assert_called_once_with(True)
        with mock.patch.object(
            bluetooth, "set_bluetooth_power", return_value={"powered": True}
        ) as fn:
            quick_settings.set_bluetooth(store, True)
            fn.assert_called_once_with(True)
        with mock.patch.object(desktop_services, "set_dnd", return_value={"dnd": True}) as fn:
            quick_settings.set_dnd(store, True)
            fn.assert_called_once_with(True)
        with mock.patch.object(
            desktop_services, "idle_status", return_value=desktop_services.IdleState(True, False)
        ), mock.patch.object(
            desktop_services, "start_idle_inhibitor", return_value={"active": True}
        ) as start, mock.patch.object(
            desktop_services, "stop_idle_inhibitor", return_value={"active": False}
        ) as stop:
            quick_settings.set_idle(store, True)
            start.assert_called_once_with(20)
            quick_settings.set_idle(store, False)
            stop.assert_called_once_with()
        with mock.patch.object(
            desktop_services,
            "idle_status",
            return_value=desktop_services.IdleState(False, False, detail="no systemd-inhibit"),
        ):
            with self.assertRaises(CopperError) as caught:
                quick_settings.set_idle(store, True)
        self.assertEqual(caught.exception.code, "idle-unavailable")
        with mock.patch.object(
            hardware, "cycle_power_profile", return_value={"profile": "performance"}
        ) as fn:
            quick_settings.cycle_power(store)
            fn.assert_called_once_with()
        with mock.patch.object(hardware, "set_brightness", return_value={"target": 75}) as fn:
            quick_settings.set_brightness(store, 75)
            fn.assert_called_once_with(75)
        with mock.patch.object(audio, "set_volume", return_value={"changed": "volume"}) as fn:
            quick_settings.set_volume(store, 35)
            fn.assert_called_once_with(35)
        with mock.patch.object(audio, "toggle_mute", return_value={"changed": "mute"}) as fn:
            quick_settings.toggle_mute(store)
            fn.assert_called_once_with()
        with mock.patch.object(session, "open_panel", return_value={"pid": 1}) as fn:
            quick_settings.open_control_centre(store)
            fn.assert_called_once_with()
        with mock.patch.object(session, "open_desktop_settings", return_value={"pid": 2}) as fn:
            quick_settings.open_settings(store)
            fn.assert_called_once_with()

    def test_stylesheet_follows_active_theme_and_falls_back(self) -> None:
        store = self._store()
        default_css = quick_settings.build_stylesheet(store)
        self.assertIn("#7aa2f7", default_css)
        self.assertIn("rgba(26, 27, 38, 0.98)", default_css)
        self.assertIn("JetBrains Mono", default_css)
        self.assertIn("window.qs-window", default_css)
        self.assertIn("button.qs-tile.active", default_css)
        self.assertIn(".qs-switch:checked", default_css)
        self.assertIn("button.qs-network-row.connected", default_css)
        self.assertIn("-GtkWidget-selection-background-color:", default_css)
        self.assertIn("-GtkWidget-selection-color:", default_css)
        for line in default_css.splitlines():
            stripped = line.strip()
            # GTK 3 rejects the whole stylesheet when these are missing the
            # -GtkWidget- prefix, which silently falls back to default theming.
            if stripped.startswith(("selection-background-color:", "selection-color:")):
                self.fail(f"invalid GTK 3 CSS property: {stripped}")
        self.assertNotIn("__", default_css)
        self.assertEqual(default_css.count("{"), default_css.count("}"))

        store.set("theme.id", "catppuccin-mocha")
        ident, roles = quick_settings.resolve_theme(store)
        self.assertEqual(ident, "catppuccin-mocha")
        self.assertEqual(roles["copper_accent"].lower(), "#89b4fa")
        cat_css = quick_settings.build_stylesheet(store)
        self.assertIn("#89b4fa", cat_css)
        self.assertIn("rgba(30, 30, 46, 0.98)", cat_css)
        self.assertNotIn("#7aa2f7", cat_css)

        with mock.patch.object(themes, "current_theme_id", return_value="does-not-exist"):
            ident, roles = quick_settings.resolve_theme(store)
        self.assertEqual(ident, "tokyo-night")
        self.assertEqual(roles["copper_accent"], "#7aa2f7")
        with mock.patch.object(
            themes, "current_theme_id", side_effect=RuntimeError("broken")
        ), mock.patch.object(themes, "get_theme", side_effect=RuntimeError("broken")):
            ident, roles = quick_settings.resolve_theme(store)
        self.assertEqual(ident, "tokyo-night")
        self.assertEqual(roles["copper_accent"], "#7aa2f7")
        self.assertEqual(roles["copper_bg"], "#1a1b26")
        css = quick_settings.build_stylesheet(store)
        self.assertNotIn("__", css)
        self.assertEqual(css.count("{"), css.count("}"))

    def test_gtk_module_imports_without_gi(self) -> None:
        self.assertFalse(hasattr(quick_settings_gtk, "Gtk"))
        self.assertTrue(callable(quick_settings_gtk.launch))
        self.assertIs(quick_settings_gtk.model, quick_settings)
        self.assertNotIn("gi", sys.modules)

    def test_gtk_view_applies_initial_snapshot_and_shows_dynamic_children(self) -> None:
        source = (
            SUITE / "lib" / "copper_desktop" / "quick_settings_gtk.py"
        ).read_text(encoding="utf-8")
        tree = ast.parse(source)
        methods = {
            node.name: node
            for node in ast.walk(tree)
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
        }

        def is_self_call(stmt: ast.stmt, attr: str) -> bool:
            return (
                isinstance(stmt, ast.Expr)
                and isinstance(stmt.value, ast.Call)
                and isinstance(stmt.value.func, ast.Attribute)
                and stmt.value.func.attr == attr
                and isinstance(stmt.value.func.value, ast.Name)
                and stmt.value.func.value.id == "self"
            )

        build = methods["_build_window"]
        final = build.body[-1]
        self.assertTrue(
            is_self_call(final, "_apply_snapshot"),
            "QuickSettingsView must render the initial snapshot during construction",
        )
        self.assertEqual(len(final.value.args), 1)
        self.assertIsInstance(final.value.args[0], ast.Name)
        self.assertEqual(final.value.args[0].id, "snapshot")

        for name in ("_render_wifi_list", "_pack_empty_state"):
            statements = methods[name].body
            call = statements[-1]
            self.assertTrue(
                isinstance(call, ast.Expr)
                and isinstance(call.value, ast.Call)
                and isinstance(call.value.func, ast.Attribute)
                and call.value.func.attr == "show_all",
                f"{name} must call show_all on wifi_list after adding children",
            )
            target = call.value.func.value
            self.assertIsInstance(target, ast.Attribute)
            self.assertEqual(target.attr, "wifi_list")
            self.assertIsInstance(target.value, ast.Name)
            self.assertEqual(target.value.id, "self")

    def _bare_view(self) -> tuple[quick_settings_gtk.QuickSettingsView, list]:
        view = object.__new__(quick_settings_gtk.QuickSettingsView)
        view._closed = False
        view._connect_busy = False
        view._wifi_busy = False
        view._selected_ssid = None
        view._password_entry = None
        view._connect_button = None
        view._connect_ssid = None
        view._syncing = False
        view.snapshot = self._base_snapshot()
        view.settings = self._store()
        calls: list = []

        class FakeWidget:
            def __init__(self) -> None:
                self.sensitive = True

            def set_sensitive(self, value: bool) -> None:
                self.sensitive = bool(value)
                calls.append(("sensitive", self.sensitive))

        view.refresh_button = FakeWidget()
        view.wifi_switch = FakeWidget()
        view._render_wifi_list = lambda: calls.append("render")
        view._clear_form_refs = lambda: calls.append("clear")
        view._apply_snapshot = lambda snapshot: calls.append(("apply", snapshot))
        view._start_scan = lambda: calls.append("scan")

        def set_status(text: str, *, error: bool = False) -> None:
            calls.append(("status", text, error))

        view._set_wifi_status = set_status
        view._run_async = lambda work, *, on_success=None, on_error=None: calls.append(
            ("async", work, on_success, on_error)
        )
        return view, calls

    def test_connect_keeps_busy_until_snapshot_refresh_and_handles_failure(self) -> None:
        view, calls = self._bare_view()
        entry = quick_settings.WifiEntry("Home", 70, "WPA2", False)
        new_snapshot = self._base_snapshot()
        view._begin_connect(entry, "secret", None)
        self.assertTrue(view._connect_busy)
        self.assertFalse(view.wifi_switch.sensitive)
        self.assertFalse(view.refresh_button.sensitive)
        connect_async = [item for item in calls if item[0] == "async"]
        self.assertEqual(len(connect_async), 1)
        connect_async[0][2]({"connected": True})
        # Still busy while collect_snapshot is in flight.
        self.assertTrue(view._connect_busy)
        refresh_async = [item for item in calls if item[0] == "async"]
        self.assertEqual(len(refresh_async), 2)
        refresh_async[1][2](new_snapshot)
        self.assertFalse(view._connect_busy)
        self.assertIs(view.snapshot, new_snapshot)
        self.assertIn(("status", "Connected to Home", False), calls)
        self.assertIn("scan", calls)

        failing, fail_calls = self._bare_view()
        failing._begin_connect(entry, None, None)
        first = [item for item in fail_calls if item[0] == "async"][0]
        first[2]({"connected": True})
        refresh = [item for item in fail_calls if item[0] == "async"][1]
        refresh[3](RuntimeError("snapshot boom"))
        self.assertFalse(failing._connect_busy)
        self.assertTrue(
            any(
                item[0] == "status" and "snapshot boom" in item[1] and item[2] is True
                for item in fail_calls
            )
        )

    def test_disconnect_keeps_busy_until_snapshot_refresh_and_handles_failure(self) -> None:
        view, calls = self._bare_view()
        disconnect_button = mock.Mock()
        new_snapshot = self._base_snapshot()
        view._on_disconnect_clicked(disconnect_button)
        self.assertTrue(view._connect_busy)
        disconnect_button.set_sensitive.assert_called_once_with(False)
        self.assertFalse(view.wifi_switch.sensitive)
        disconnects = [item for item in calls if item[0] == "async"]
        self.assertEqual(len(disconnects), 1)
        disconnects[0][2]({"connected": False})
        self.assertTrue(view._connect_busy)
        refreshes = [item for item in calls if item[0] == "async"]
        self.assertEqual(len(refreshes), 2)
        refreshes[1][2](new_snapshot)
        self.assertFalse(view._connect_busy)
        self.assertIs(view.snapshot, new_snapshot)
        self.assertIn(("status", "Disconnected", False), calls)
        self.assertIn("scan", calls)

        failing, fail_calls = self._bare_view()
        failing._on_disconnect_clicked(mock.Mock())
        failure = [item for item in fail_calls if item[0] == "async"][0]
        failure[3](RuntimeError("disconnect failed"))
        self.assertFalse(failing._connect_busy)
        self.assertTrue(
            any(
                item[0] == "status" and "disconnect failed" in item[1] and item[2] is True
                for item in fail_calls
            )
        )

    def test_wifi_switch_is_ignored_while_connect_busy(self) -> None:
        view, calls = self._bare_view()
        view._connect_busy = True
        synced: list[bool] = []
        view._sync_switch = lambda: synced.append(True)
        view._on_wifi_switch(view.wifi_switch, None)
        self.assertEqual(synced, [True])
        self.assertFalse(any(item[0] == "async" for item in calls))

    def test_slider_writer_debounces_and_serialises_writes(self) -> None:
        class FakeGLib:
            def __init__(self) -> None:
                self.next_id = 1
                self.timers: dict[int, tuple[int, object]] = {}

            def timeout_add(self, delay: int, callback) -> int:
                ident = self.next_id
                self.next_id += 1
                self.timers[ident] = (delay, callback)
                return ident

            def source_remove(self, ident: int) -> bool:
                return self.timers.pop(ident, None) is not None

            def fire(self) -> None:
                pending = list(self.timers.items())
                self.timers.clear()
                for _ident, (_delay, callback) in pending:
                    callback()

        glib = FakeGLib()
        calls: list[tuple[int, object]] = []

        def apply(value: int, done) -> None:
            calls.append((value, done))

        writer = quick_settings_gtk._SliderWriter(glib, 250, apply)
        writer.schedule(10)
        writer.schedule(25)
        self.assertEqual(len(glib.timers), 1)
        self.assertEqual(list(glib.timers.values())[0][0], 250)
        glib.fire()
        self.assertEqual([value for value, _done in calls], [25])
        self.assertTrue(writer.busy)
        self.assertFalse(writer.idle)

        writer.schedule(40)
        self.assertEqual(glib.timers, {})
        calls[0][1](None)
        self.assertEqual(len(glib.timers), 1)
        glib.fire()
        self.assertEqual([value for value, _done in calls], [25, 40])
        calls[1][1](None)
        self.assertTrue(writer.idle)

        writer.schedule(50)
        writer.cancel()
        self.assertTrue(writer.idle)
        self.assertEqual(glib.timers, {})
        writer.schedule(60)
        self.assertEqual(glib.timers, {})

    def test_niri_overlay_rule_matches_window_size(self) -> None:
        rule_path = (
            REPO
            / "iso"
            / "rootfs-overlay"
            / "usr"
            / "share"
            / "copper"
            / "niri-overlay"
            / ".config"
            / "niri"
            / "copper-tweaks.kdl"
        )
        text = rule_path.read_text(encoding="utf-8")
        anchor = text.index('match app-id=r#"^copper-quick-settings$"#')
        rule = text[anchor:anchor + 420]
        self.assertIn("open-floating true", rule)
        self.assertIn(f"fixed {quick_settings.WINDOW_WIDTH};", rule)
        self.assertIn(f"fixed {quick_settings.WINDOW_HEIGHT};", rule)
        self.assertIn('default-floating-position x=-12 y=8 relative-to="top-right"', rule)
        self.assertIn("opacity 1.0", rule)
        self.assertLess(text.index("opacity 0.94"), anchor)


class SessionQuickSettingsTests(IsolatedEnvTestCase):
    def test_close_window_argument_validation(self) -> None:
        self.assertEqual(session._validate_action_arguments("close-window", []), [])
        self.assertEqual(
            session._validate_action_arguments("close-window", ["--id", "42"]),
            ["--id", "42"],
        )
        invalid = (
            ["--id"],
            ["--id", "0"],
            ["--id", "-1"],
            ["--id", "abc"],
            ["--id", "1" * 13],
            ["--id", "42", "extra"],
            ["--window", "42"],
            ["42"],
            ["--id", "4;rm"],
        )
        for args in invalid:
            with self.subTest(args=args):
                with self.assertRaises(session.SessionError) as caught:
                    session._validate_action_arguments("close-window", args)
                self.assertEqual(caught.exception.code, "invalid-action-args")

    def test_niri_action_builds_close_window_command(self) -> None:
        ok = CommandResult(("niri",), 0, stdout="")
        with mock.patch.object(session, "have", return_value=True), mock.patch.object(
            session, "run", return_value=ok
        ) as runner:
            result = session.niri_action("close-window", ["--id", "42"])
        self.assertEqual(
            runner.call_args.args[0],
            ["niri", "msg", "action", "close-window", "--id", "42"],
        )
        self.assertEqual(result["arguments"], ["--id", "42"])
        with mock.patch.object(session, "have", return_value=True), mock.patch.object(
            session, "run", return_value=ok
        ) as runner:
            session.niri_action("close-window")
        self.assertEqual(
            runner.call_args.args[0],
            ["niri", "msg", "action", "close-window"],
        )
        with mock.patch.object(session, "have", return_value=True), mock.patch.object(
            session, "run", return_value=ok
        ) as runner:
            with self.assertRaises(session.SessionError):
                session.niri_action("close-window", ["--id", "0"])
            runner.assert_not_called()

    def test_list_windows_parses_and_ignores_malformed_entries(self) -> None:
        payload = [
            {"id": 1, "title": "term", "app_id": "foot", "workspace_id": 2, "is_floating": False, "is_focused": False},
            {"id": 7, "title": "Quick Settings", "app_id": "copper-quick-settings", "is_floating": True, "is_focused": False},
            None,
            "not-a-window",
            {"id": True, "app_id": "copper-quick-settings"},
            {"id": 2, "title": "bad\nline", "app_id": "x\x1b[31m", "workspace_id": 2},
        ]
        with mock.patch.object(session, "niri_json", return_value=payload):
            windows = session.list_windows()
        self.assertEqual([window.id for window in windows], [1, 7, None, 2])
        self.assertEqual(windows[1].app_id, "copper-quick-settings")
        self.assertTrue(windows[1].floating)
        self.assertNotIn("\n", windows[-1].title)
        self.assertNotIn("\x1b", windows[-1].app_id)
        for reply in (None, {"windows": []}, "windows", 5):
            with mock.patch.object(session, "niri_json", return_value=reply):
                self.assertEqual(session.list_windows(), [])

    def test_toggle_closes_existing_quick_settings_window(self) -> None:
        payload = [
            {"id": 1, "title": "term", "app_id": "foot"},
            {"id": 7, "title": "Quick Settings", "app_id": "copper-quick-settings", "is_floating": True, "is_focused": False},
            {"id": 9, "title": "Quick Settings", "app_id": "copper-quick-settings", "is_floating": True, "is_focused": True},
            {"id": 0, "title": "Broken", "app_id": "copper-quick-settings"},
        ]
        with mock.patch.object(session, "niri_json", return_value=payload), mock.patch.object(
            session, "niri_action", return_value={"detail": ""}
        ) as action, mock.patch.object(session, "spawn_detached") as spawn:
            result = session.toggle_quick_settings()
        action.assert_called_once_with("close-window", ["--id", "9"])
        spawn.assert_not_called()
        self.assertEqual(result["state"], "closed")
        self.assertEqual(result["action"], "quick-settings")
        self.assertEqual(result["window"]["id"], 9)

    def test_toggle_opens_when_absent_and_errors_when_launcher_missing(self) -> None:
        launcher = self.tmp / "bin" / "copper-quick-settings"
        launcher.parent.mkdir(parents=True)
        launcher.write_text("#!/bin/sh\n", encoding="utf-8")
        with mock.patch.object(session, "niri_json", return_value=[]), mock.patch.object(
            session, "suite_bin", return_value=launcher
        ), mock.patch.object(session, "spawn_detached", return_value=4242) as spawn:
            result = session.toggle_quick_settings()
        spawn.assert_called_once_with([str(launcher)])
        self.assertEqual(result["state"], "opened")
        self.assertEqual(result["pid"], 4242)
        self.assertEqual(result["argv"], [str(launcher)])
        self.assertEqual(result["action"], "quick-settings")

        with mock.patch.object(session, "niri_json", return_value=[]), mock.patch.object(
            session, "suite_bin", return_value=self.tmp / "missing"
        ), mock.patch.object(session, "spawn_detached") as spawn:
            with self.assertRaises(session.SessionError) as caught:
                session.toggle_quick_settings()
        self.assertEqual(caught.exception.code, "missing-suite")
        spawn.assert_not_called()

    def test_quick_settings_action_is_dispatched(self) -> None:
        self.assertIn("quick-settings", actions.ACTIONS)
        self.assertTrue(actions.is_available("quick-settings"))
        expected = {"action": "quick-settings", "state": "opened", "pid": 99}
        with mock.patch.object(session, "toggle_quick_settings", return_value=expected) as toggle:
            outcome = actions.run_action(
                "quick-settings", settings=Settings(self.tmp / "settings.json"), notify_failure=False
            )
        toggle.assert_called_once_with()
        self.assertTrue(outcome["ok"])
        self.assertEqual(outcome["action"], "quick-settings")
        self.assertEqual(outcome["result"], expected)


# ---------------------------------------------------------------------------
# Panel and hotkeys
# ---------------------------------------------------------------------------


class PanelTests(IsolatedEnvTestCase):
    def test_every_tab_builds_and_unknown_tab_fails(self) -> None:
        store = Settings(self.tmp / "settings.json")
        for tab in panel.TAB_ORDER:
            with self.subTest(tab=tab):
                page = panel.build_page(tab, settings=store)
                self.assertEqual(page.tab, tab)
                self.assertEqual(page.title, panel.TAB_TITLES[tab])
                self.assertIsInstance(page.rows, list)
                self.assertTrue(page.rows)
                text = panel.render_page_text(page, width=80, color=False)
                self.assertIn(panel.TAB_TITLES[tab], text)
        with self.assertRaises(CopperError) as caught:
            panel.build_page("bogus", settings=store)
        self.assertEqual(caught.exception.code, "unknown-tab")
        self.assertEqual(panel.build_page(" DashBoard ", settings=store).tab, "dashboard")

    def test_snapshots_cover_all_tabs(self) -> None:
        store = Settings(self.tmp / "settings.json")
        snap = panel.snapshot("dashboard", settings=store, width=80)
        self.assertIn("Dashboard", snap)
        wide = panel.snapshot(all_tabs=True, settings=store, width=100)
        for title in panel.TAB_TITLES.values():
            self.assertIn(title, wide)
        settings_page = panel.build_page("settings", settings=store)
        text = panel.render_page_text(settings_page, width=100, selected=0)
        self.assertIn("Settings", text)
        self.assertIn("waybar.audio_step", text)


class HotkeysTests(unittest.TestCase):
    def setUp(self) -> None:
        self.config_text = (SKEL / "niri" / "config.kdl").read_text(encoding="utf-8")
        self.binds = hotkeys.parse_config_binds(self.config_text)

    def test_shipped_config_binds_are_unique_and_keep_veil(self) -> None:
        chords = [bind.chord for bind in self.binds]
        self.assertEqual(len(chords), len(set(chords)), "duplicate bind chords")
        veil = [bind for bind in self.binds if bind.chord == "Mod+Alt+V"]
        self.assertEqual(len(veil), 1)
        self.assertEqual(veil[0].actions, ("spawn /usr/bin/copper-veil-ui",))
        self.assertEqual(veil[0].category, "Copper Desktop")
        self.assertEqual(veil[0].description, "Open the Copper Veil privacy GUI")

        copper = [
            bind
            for bind in self.binds
            if "copper-hub" in bind.raw_action or "copper-veil" in bind.raw_action
        ]
        self.assertEqual(len(copper), 10)
        by_chord = {bind.chord: bind for bind in self.binds}
        expected = {
            "Mod+Shift+D": "panel",
            "Mod+Shift+T": "theme-next",
            "Mod+Shift+W": "wallpaper-next",
            "Mod+Shift+N": "notification-center",
            "Mod+Alt+L": "lock",
            "Mod+Alt+I": "idle-toggle",
            "Mod+Alt+C": "calc",
            "Mod+Alt+K": "hotkeys",
            "Mod+Alt+A": "calendar",
        }
        for chord, action in expected.items():
            with self.subTest(chord=chord):
                bind = by_chord[chord]
                self.assertEqual(bind.category, "Copper Desktop")
                self.assertIn(f"action {action}", bind.raw_action)
        self.assertEqual(by_chord["Mod+Shift+D"].description, "Open the Copper control centre")
        self.assertEqual(by_chord["Mod+Alt+L"].description, "Lock the session")
        self.assertEqual(by_chord["Mod+Shift+T"].description, "Switch to the next desktop theme")
        self.assertEqual(by_chord["Mod+Alt+C"].description, "Open the calculator in kitty")

    def test_parse_simple_snippet_and_syntax_error(self) -> None:
        snippet = (
            "binds {\n"
            '    Mod+Q { spawn "foot"; }\n'
            "    Mod+W { close-window; }\n"
            "}\n"
        )
        binds = hotkeys.parse_config_binds(snippet)
        self.assertEqual([bind.chord for bind in binds], ["Mod+Q", "Mod+W"])
        self.assertEqual(binds[0].primary_action, "spawn foot")
        self.assertEqual(binds[1].primary_action, "close-window")
        with self.assertRaises(hotkeys.HotkeyError):
            hotkeys.parse_config_binds("binds {\n    Mod+Q { spawn foot;\n")
        with self.assertRaises(hotkeys.HotkeyError):
            hotkeys.parse_config_binds('binds {\n    Mod+Q { spawn "unterminated; }\n}\n')

    def test_cheatsheet_search_and_json(self) -> None:
        sheet = hotkeys.format_cheatsheet(self.binds, width=100, color=False)
        self.assertIn("Copper Desktop", sheet)
        self.assertIn("Mod+Alt+V", sheet)
        self.assertIn("Mod+Alt+L", sheet)
        self.assertIn("Open the Copper control centre", sheet)
        filtered = hotkeys.format_cheatsheet(
            self.binds, width=100, category="Copper Desktop", highlight="veil"
        )
        self.assertIn("Mod+Alt+V", filtered)
        self.assertIn("Mod+Shift+D", filtered)
        self.assertNotIn("Mod+Shift+Q", filtered)
        self.assertEqual(
            hotkeys.format_cheatsheet(self.binds, category="No Such Category"),
            "No matching key bindings.",
        )
        compact = hotkeys.format_compact_table(self.binds, width=100)
        self.assertIn("Mod+Alt+V", compact)
        self.assertEqual(hotkeys.format_compact_table([]), "No key bindings.")
        self.assertEqual(hotkeys.search_binds(self.binds, ""), list(self.binds))
        veil_hits = hotkeys.search_binds(self.binds, "veil")
        self.assertTrue(any(bind.chord == "Mod+Alt+V" for bind in veil_hits))
        self.assertEqual(hotkeys.search_binds(self.binds, "not-a-real-binding"), [])
        parsed = json.loads(hotkeys.cheatsheet_json(self.binds))
        self.assertEqual(len(parsed), len(self.binds))
        self.assertEqual(parsed[0]["chord"], self.binds[0].chord)
        counts = dict(hotkeys.category_counts(self.binds))
        self.assertEqual(counts.get("Copper Desktop"), 10)
        self.assertEqual(sum(counts.values()), len(self.binds))


# ---------------------------------------------------------------------------
# Doctor reporting and skeleton hygiene
# ---------------------------------------------------------------------------


class DoctorReportTests(unittest.TestCase):
    def test_statuses_and_skip_accounting(self) -> None:
        report = doctor.DoctorReport(profile="minimal")
        report.add("check:a", "ok", "fine", section="environment")
        report.add("check:b", "skip", "not installed", section="environment")
        self.assertTrue(report.ok)
        self.assertTrue(report.strict_ok)
        self.assertEqual(report.exit_code, 0)
        counts = report.as_dict()["counts"]
        self.assertEqual(counts, {"fail": 0, "warn": 0, "ok": 1, "skip": 1})
        self.assertEqual(report.count("skip"), 1)
        self.assertEqual(len(report.checks), 2)
        text = doctor.format_report(report, show_skips=True)
        self.assertIn("1 ok, 0 warn, 0 fail, 1 skipped", text)
        self.assertIn("not counted as passing", text)
        self.assertIn("check:b", text)
        hidden = doctor.format_report(report, show_skips=False)
        self.assertNotIn("check:b", hidden)
        colored = doctor.format_report(report, color=True, show_skips=True)
        self.assertIn("\x1b[", colored)

        report.add("check:c", "warn", "degraded", section="environment")
        self.assertTrue(report.ok)
        self.assertFalse(report.strict_ok)
        self.assertEqual(report.exit_code, 0)
        report.add("check:d", "fail", "broken", section="environment")
        self.assertFalse(report.ok)
        self.assertEqual(report.exit_code, 1)
        failing = doctor.format_report(report, show_skips=True)
        self.assertIn("Failures:", failing)
        self.assertIn("check:d: broken", failing)
        report.add("check:e", "mystery", "unknown status", section="environment")
        self.assertEqual(report.checks[-1].status, "warn")


class SkeletonHygieneTests(unittest.TestCase):
    def test_suite_is_large_utf8_lf_and_clean(self) -> None:
        total_lines = 0
        file_count = 0
        problems: list[str] = []
        for path in sorted(SUITE.rglob("*")):
            if not path.is_file():
                continue
            rel = path.relative_to(SUITE).as_posix()
            if "__pycache__" in path.parts or path.suffix == ".pyc":
                problems.append(f"bytecode artifact present: {rel}")
                continue
            data = path.read_bytes()
            if b"\r" in data:
                problems.append(f"CR in {rel}")
            try:
                text = data.decode("utf-8")
            except UnicodeDecodeError as exc:
                problems.append(f"not UTF-8: {rel}: {exc}")
                continue
            if "\ufffd" in text:
                problems.append(f"replacement character in {rel}")
            if text and not text.endswith("\n"):
                problems.append(f"missing trailing newline: {rel}")
            total_lines += len(text.splitlines())
            file_count += 1
        self.assertEqual(problems, [])
        self.assertGreaterEqual(file_count, 30)
        self.assertGreaterEqual(total_lines, 10000)

    def test_required_assets_exist(self) -> None:
        required = (
            "niri/config.kdl",
            "niri/copper-theme.kdl",
            "waybar/config.jsonc",
            "waybar/style.css",
            "waybar/colors.css",
            "waybar/scripts/workspaces.sh",
            "waybar/scripts/window.sh",
            "swaync/config.json",
            "swaync/style.css",
            "swaync/colors.css",
            "fuzzel/fuzzel.ini",
            "foot/foot.ini",
            "kitty/kitty.conf",
            "copper-desktop/README.md",
            "copper-desktop/bin/copper-hub",
            "copper-desktop/bin/copper-panel",
            "copper-desktop/bin/copper-waybar",
            "copper-desktop/bin/copper-quick-settings",
            "copper-desktop/lib/copper_desktop/quick_settings.py",
            "copper-desktop/lib/copper_desktop/quick_settings_gtk.py",
        )
        for rel in required:
            with self.subTest(rel=rel):
                path = SKEL / rel
                self.assertTrue(path.is_file(), f"missing {rel}")
                self.assertGreater(path.stat().st_size, 0)
        self.assertEqual(len(list((SUITE / "themes").glob("*.kdl"))), 10)

    def test_configs_parse(self) -> None:
        swaync = json.loads((SKEL / "swaync" / "config.json").read_text(encoding="utf-8"))
        self.assertEqual(swaync["positionX"], "right")
        self.assertEqual(swaync["positionY"], "top")
        for widget in ("title", "dnd", "notifications"):
            self.assertIn(widget, swaync["widgets"])
        waybar = json.loads(strip_jsonc((SKEL / "waybar" / "config.jsonc").read_text(encoding="utf-8")))
        self.assertIn("custom/audio", waybar)
        self.assertIn("modules-right", waybar)
        for rel in ("waybar/style.css", "swaync/style.css"):
            text = (SKEL / rel).read_text(encoding="utf-8")
            self.assertEqual(text.count("{"), text.count("}"), rel)
            self.assertTrue(text.startswith('@import url("colors.css");'), rel)


if __name__ == "__main__":
    unittest.main()
