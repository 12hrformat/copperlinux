"""Headless GTK construction and state-rendering tests for LiquidMetal.

Run with:
  dbus-run-session -- xvfb-run -a python3 -B -m unittest discover -s tests -p test_liquidmetal_ui.py
"""
from __future__ import annotations

from pathlib import Path
import sys
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[1]
APP_DIR = ROOT / "iso/rootfs-overlay/usr/lib/copper/liquidmetal"
sys.path.insert(0, str(APP_DIR))

import app as liquidmetal_app  # noqa: E402
from backend import IngotClient, LiquidMetalError, Package  # noqa: E402
from gi.repository import Gio, Gtk  # noqa: E402


class LiquidMetalUiTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        # Reuse one NON_UNIQUE app during the suite: GApplication registers a
        # session-bus object and does not support re-registering repeatedly.
        cls.application = liquidmetal_app.LiquidMetalApplication(
            application_id=f"org.copper.liquidmetal.test{uuid.uuid4().hex}",
            flags=Gio.ApplicationFlags.NON_UNIQUE,
        )
        cls.application.register(None)
        cls.application.activate()
        cls.window = cls.application.window
        if cls.window is None:
            raise RuntimeError("LiquidMetal did not create its GTK window")

    @classmethod
    def tearDownClass(cls) -> None:
        cls.window.destroy()
        cls.application.quit()

    def setUp(self) -> None:
        self.window.catalog = {}
        self.window.catalog_limit = 60
        self.window.package_cache.clear()
        self.window.installed = {}
        self.window.updates = ()
        self.window.update_errors = ()
        self.window.update_checked = 0
        self.window.update_total = 0
        self.window.update_check_complete = False
        self.window.search_entry.set_text("")
        self.window.category_combo.set_active(0)
        self.window.installed_search.set_text("")
        for override in ("_run_worker", "_show_error"):
            if override in self.window.__dict__:
                del self.window.__dict__[override]
        self.window.client = IngotClient()

    def test_catalog_paginates_beyond_first_sixty_items(self) -> None:
        self.window.catalog = {f"pkg-{i:03d}": "utility" for i in range(125)}
        self.window._render_catalog()
        self.assertEqual(len(self.window.catalog_grid.get_children()), 60)
        self.assertTrue(self.window.catalog_more.get_visible())

        self.window._load_more_catalog()
        self.assertEqual(len(self.window.catalog_grid.get_children()), 120)
        self.window._load_more_catalog()
        self.assertEqual(len(self.window.catalog_grid.get_children()), 125)
        self.assertFalse(self.window.catalog_more.get_visible())

    def test_catalog_filter_resets_pagination_and_filters_category(self) -> None:
        self.window.catalog = {
            **{f"editor-{i:03d}": "developer" for i in range(80)},
            **{f"media-{i:03d}": "multimedia" for i in range(40)},
        }
        self.window._load_more_catalog()
        self.window.search_entry.set_text("editor")
        self.window.category_combo.set_active(0)
        self.window._on_catalog_filter_changed()
        self.assertEqual(len(self.window.catalog_grid.get_children()), 60)
        self.assertEqual(self.window.catalog_count.get_text(), "Showing 60 of 80 packages")

        self.window.search_entry.set_text("media")
        self.window._on_catalog_filter_changed()
        self.assertEqual(len(self.window.catalog_grid.get_children()), 40)

    def test_installed_filter_shows_only_matching_packages(self) -> None:
        self.window.installed = {
            "neovim": "0.9.5",
            "mpv": "0.37.0",
            "firefox": "128.0",
        }
        self.window.installed_search.set_text("0.37")
        self.window._render_installed()
        rows = self.window.installed_list.get_children()
        self.assertEqual(len(rows), 1)
        labels = [
            widget.get_text()
            for widget in rows[0].get_children()[0].get_children()
            if isinstance(widget, Gtk.Label)
        ]
        self.assertEqual(labels[0], "mpv")

    def test_update_page_discloses_partial_check_results(self) -> None:
        self.window.update_checked = 3
        self.window.update_total = 5
        self.window.update_errors = ("one: metadata unavailable", "two: damaged manifest")
        self.window.updates = ()
        self.window._render_updates()
        self.assertIn("3/5 installed packages", self.window.updates_summary.get_text())
        self.assertIn("2 package check(s) need attention", self.window.updates_summary.get_text())
        self.assertEqual(self.window.update_badge.get_text(), "!")

    def test_empty_successful_update_check_is_not_mistaken_for_unchecked(self) -> None:
        self.window.update_check_complete = True
        self.window.update_checked = 0
        self.window.update_total = 0
        self.window.update_errors = ()
        self.window.updates = ()
        self.window._render_updates()
        self.assertEqual(
            self.window.updates_summary.get_text(),
            "No updates found across 0 installed packages.",
        )

    def test_mutation_confirmation_is_blocked_while_busy(self) -> None:
        self.window.busy = True
        try:
            accepted = self.window._confirm("Install package", "Install test?")
        finally:
            self.window.busy = False
        self.assertFalse(accepted)
        self.assertEqual(self.window.status_label.get_text(), "Another operation is already running.")

    def test_check_updates_while_busy_preserves_existing_snapshot(self) -> None:
        existing = Package(
            name="keep-this",
            category="utility",
            version="2.0",
            sha256="b" * 64,
            installed=True,
            update_available=True,
        )
        self.window.updates = (existing,)
        self.window.update_check_complete = True
        before = self.window.updates_summary.get_text()
        self.window.busy = True

        def must_not_start(*_args: object) -> None:
            raise AssertionError("update check started while another operation was busy")

        self.window._run_worker = must_not_start  # type: ignore[method-assign]
        try:
            self.window.check_updates()
        finally:
            self.window.busy = False

        self.assertEqual(self.window.updates, (existing,))
        self.assertEqual(self.window.updates_summary.get_text(), before)
        self.assertEqual(self.window.status_label.get_text(), "Another operation is already running.")

    def test_failed_update_check_clears_old_update_actions(self) -> None:
        stale = Package(
            name="stale",
            category="utility",
            version="2.0",
            sha256="b" * 64,
            installed=True,
            update_available=True,
        )
        self.window.updates = (stale,)
        captured: dict[str, object] = {}

        def defer(_label: str, _function: object, callback: object) -> None:
            captured["callback"] = callback

        self.window._run_worker = defer  # type: ignore[method-assign]
        self.window._show_error = lambda *_args: None  # type: ignore[method-assign]
        self.window.check_updates()
        self.assertEqual(self.window.updates, ())
        callback = captured["callback"]
        callback(None, LiquidMetalError("installed list unavailable"))  # type: ignore[operator]
        self.assertEqual(self.window.updates, ())
        self.assertTrue(self.window.update_check_complete)
        self.assertFalse(self.window.update_all_button.get_sensitive())

    def test_mutation_refreshes_installed_state_even_when_catalog_fails(self) -> None:
        class PartialClient:
            def catalog(self) -> dict[str, str]:
                raise LiquidMetalError("repository offline")

            def installed(self) -> list[tuple[str, str]]:
                return [("fresh-package", "1.0")]

        captured: dict[str, object] = {}
        original_client = self.window.client
        self.addCleanup(setattr, self.window, "client", original_client)

        def defer(_label: str, function: object, callback: object) -> None:
            captured["function"] = function
            captured["callback"] = callback

        self.window.catalog = {"previous": "utility"}
        self.window.installed = {"previous": "0.9"}
        self.window.client = PartialClient()  # type: ignore[assignment]
        self.window._run_worker = defer  # type: ignore[method-assign]
        self.window._show_error = lambda *_args: None  # type: ignore[method-assign]
        self.window._mutation_complete("install", "fresh-package", None, RuntimeError("partial update"))

        data = captured["function"]()  # type: ignore[operator]
        callback = captured["callback"]
        callback(data, None)  # type: ignore[operator]
        self.assertEqual(self.window.installed, {"fresh-package": "1.0"})
        self.assertEqual(self.window.catalog, {"previous": "utility"})
        self.assertFalse(self.window.update_check_complete)

    def test_details_dialog_close_ignores_late_worker_completion(self) -> None:
        captured: dict[str, object] = {}

        def defer(_label: str, _function: object, callback: object) -> None:
            captured["callback"] = callback

        self.window._run_worker = defer  # type: ignore[method-assign]
        self.window.show_package_details("demo", "utility")
        dialog = next(
            widget for widget in Gtk.Window.list_toplevels()
            if widget is not self.window and widget.get_title() == "demo"
        )
        dialog.response(Gtk.ResponseType.CLOSE)

        package = Package(
            name="demo",
            category="utility",
            version="1.0",
            description="Example package",
            sha256="a" * 64,
        )
        callback = captured["callback"]
        callback(package, None)  # type: ignore[operator]
        self.assertNotIn("demo", self.window.package_cache)


if __name__ == "__main__":
    unittest.main()
