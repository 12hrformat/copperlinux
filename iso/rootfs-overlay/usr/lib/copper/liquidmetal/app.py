#!/usr/bin/python3
"""LiquidMetal — Copper's graphical software manager (GTK 3)."""
from __future__ import annotations

import sys
import threading
from datetime import datetime
from pathlib import Path
from typing import Any, Callable

import gi

gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
from gi.repository import Gdk, Gio, GLib, Gtk  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
from backend import IngotClient, LiquidMetalError, Package  # noqa: E402


APP_ID = "org.copper.LiquidMetal"
ACCENT = "#8bd6d1"

CSS = b"""
* { outline-color: #8bd6d1; }
window { background: #0b1015; color: #e6edf3; }
headerbar { background: #10171e; color: #eef4f7; border: 0; border-bottom: 1px solid #25313a; min-height: 56px; padding: 0 12px; }
headerbar .title { font-weight: 700; letter-spacing: .3px; }
.lm-root { background: #0b1015; }
.lm-sidebar { background: #0e151b; border-right: 1px solid #202b33; padding: 22px 14px 14px 14px; }
.lm-brand { color: #eef4f7; font-size: 21px; font-weight: 800; letter-spacing: .5px; }
.lm-brand-mark { color: #8bd6d1; font-size: 25px; font-weight: 900; }
.lm-brand-sub { color: #73828d; font-size: 10px; letter-spacing: 2.2px; }
.lm-nav-title { color: #64727d; font-size: 10px; font-weight: 700; letter-spacing: 1.5px; padding: 22px 10px 8px 10px; }
button.lm-nav { background: transparent; color: #aab6bf; border: 0; border-radius: 10px; padding: 11px 12px; margin: 2px 0; box-shadow: none; }
button.lm-nav:hover { background: #1a252d; color: #f0f5f7; }
button.lm-nav:checked, button.lm-nav.lm-selected { background: #1b2d32; color: #a9e8e0; }
.lm-sidebar-foot { color: #65737c; font-size: 11px; }
.lm-content { padding: 26px 30px 22px 30px; }
.lm-title { color: #f2f6f8; font-size: 29px; font-weight: 700; }
.lm-subtitle { color: #8998a3; font-size: 13px; }
.lm-eyebrow { color: #8bd6d1; font-size: 10px; font-weight: 800; letter-spacing: 1.7px; }
.lm-hero { background: linear-gradient(115deg, #17232a 0%, #172b31 58%, #1c282e 100%); border: 1px solid #2b4147; border-radius: 18px; padding: 24px; }
.lm-hero-title { color: #f0f6f7; font-size: 23px; font-weight: 700; }
.lm-hero-copy { color: #a6b8bf; font-size: 13px; }
.lm-hero-pill { background: #263e42; color: #a9e8e0; border-radius: 20px; padding: 5px 10px; font-size: 10px; font-weight: 700; }
entry, combobox, textview { background: #121b22; color: #e4edf1; border: 1px solid #2b3942; border-radius: 10px; padding: 10px 12px; caret-color: #8bd6d1; }
entry:focus, combobox:focus { border-color: #659e9c; }
entry placeholder { color: #63727c; }
button.lm-secondary { background: #1b272f; color: #cbd6dc; border: 1px solid #2f404a; border-radius: 9px; padding: 8px 13px; box-shadow: none; }
button.lm-secondary:hover { background: #263640; color: #fff; border-color: #527078; }
button.lm-primary { background: #9bded6; color: #092126; border: 1px solid #b2eee5; border-radius: 9px; padding: 8px 14px; font-weight: 700; box-shadow: none; }
button.lm-primary:hover { background: #b6eee6; }
button.lm-danger { background: #3a2429; color: #ffd9dc; border: 1px solid #684149; border-radius: 9px; padding: 8px 13px; box-shadow: none; }
button.lm-danger:hover { background: #4a2b32; }
.lm-section { color: #e8eef1; font-size: 16px; font-weight: 700; }
.lm-muted { color: #7f8e98; font-size: 12px; }
.lm-card { background: #111a20; border: 1px solid #293740; border-radius: 14px; padding: 15px; }
.lm-card:hover { background: #152129; border-color: #48636b; }
.lm-app-icon { background: linear-gradient(145deg, #26343c, #162329); color: #b5e8e3; border: 1px solid #40555e; border-radius: 12px; padding: 12px; }
.lm-app-name { color: #eef4f6; font-weight: 700; font-size: 14px; }
.lm-category { color: #8bd6d1; font-size: 10px; font-weight: 700; letter-spacing: .7px; }
.lm-card-copy { color: #8b9aa3; font-size: 11px; }
.lm-status { color: #81929c; font-size: 11px; padding: 7px 10px; }
.lm-status-ok { color: #9bded6; }
.lm-status-warn { color: #e9c58a; }
.lm-status-error { color: #f1a7a7; }
.lm-row { background: #111a20; border: 1px solid #293740; border-radius: 12px; padding: 12px 14px; }
.lm-divider { background: #25323a; min-height: 1px; }
progressbar trough { background: #1a272e; border-radius: 8px; min-height: 5px; }
progressbar progress { background: #8bd6d1; border-radius: 8px; }
scrollbar slider { background: #3a4a52; border-radius: 8px; min-width: 8px; min-height: 8px; }
dialog, messagedialog { background: #10171d; color: #e8eef1; }
dialog .dialog-action-area { padding: 12px; }
tooltip { background: #1a252d; color: #edf4f6; border: 1px solid #394c56; }
"""


def _label(text: str, css: str | None = None, wrap: bool = False) -> Gtk.Label:
    widget = Gtk.Label(label=text)
    widget.set_xalign(0.0)
    widget.set_yalign(0.5)
    widget.set_line_wrap(wrap)
    if css:
        widget.get_style_context().add_class(css)
    return widget


def _button(text: str, style: str = "lm-secondary") -> Gtk.Button:
    button = Gtk.Button(label=text)
    button.get_style_context().add_class(style)
    return button


def _format_size(size: int | None) -> str:
    if size is None or size <= 0:
        return "Size not provided"
    units = ("B", "KB", "MB", "GB")
    value = float(size)
    for unit in units:
        if value < 1024 or unit == units[-1]:
            return f"{value:.1f} {unit}" if unit != "B" else f"{int(value)} B"
        value /= 1024
    return "Size not provided"


def _category_icon(category: str) -> str:
    value = category.casefold()
    if any(word in value for word in ("developer", "dev", "editor", "program")):
        return "applications-development-symbolic"
    if any(word in value for word in ("media", "video", "audio", "music", "graphics")):
        return "applications-multimedia-symbolic"
    if any(word in value for word in ("system", "utility", "admin")):
        return "applications-system-symbolic"
    if any(word in value for word in ("internet", "network", "browser")):
        return "web-browser-symbolic"
    if any(word in value for word in ("game", "fun")):
        return "applications-games-symbolic"
    return "application-x-executable-symbolic"


class LiquidMetalWindow(Gtk.ApplicationWindow):
    """Main window. All Ingot I/O runs on worker threads."""

    def __init__(self, app: Gtk.Application) -> None:
        super().__init__(application=app, title="LiquidMetal")
        self.set_default_size(1160, 760)
        self.set_size_request(820, 560)
        self.set_position(Gtk.WindowPosition.CENTER)
        self.client = IngotClient()
        self.catalog: dict[str, str] = {}
        self.catalog_limit = 60
        self.package_cache: dict[str, Package] = {}
        self.installed: dict[str, str] = {}
        self.updates: tuple[Package, ...] = ()
        self.update_errors: tuple[str, ...] = ()
        self.update_checked = 0
        self.update_total = 0
        self.update_check_complete = False
        self.activity: list[str] = []
        self.busy = False
        self.active_page = "discover"
        self.current_dialog: Gtk.Dialog | None = None

        self._install_css()
        self._build()
        self.connect("delete-event", self._on_delete_event)
        self.show_all()
        self._set_status("Ready · Ingot verifies repository metadata before it is shown.")
        GLib.idle_add(self.refresh_catalog)

    def _install_css(self) -> None:
        provider = Gtk.CssProvider()
        provider.load_from_data(CSS)
        screen = Gdk.Screen.get_default()
        if screen:
            Gtk.StyleContext.add_provider_for_screen(
                screen, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )

    def _on_delete_event(self, _widget: Gtk.Widget, _event: Any) -> bool:
        if not self.busy:
            return False
        dialog = Gtk.MessageDialog(
            transient_for=self,
            flags=Gtk.DialogFlags.MODAL,
            message_type=Gtk.MessageType.INFO,
            buttons=Gtk.ButtonsType.CLOSE,
            text="A package operation is still running",
        )
        dialog.format_secondary_text(
            "Please let Ingot finish the transaction before closing LiquidMetal. "
            "Closing the window does not make an in-progress system change safer."
        )
        dialog.run()
        dialog.destroy()
        return True

    def _build(self) -> None:
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        root.get_style_context().add_class("lm-root")
        self.add(root)

        header = Gtk.HeaderBar()
        header.set_title("LiquidMetal")
        header.set_subtitle("Copper software management")
        header.set_show_close_button(True)
        self.set_titlebar(header)
        self.refresh_button = _button("Refresh")
        self.refresh_button.set_tooltip_text("Refresh the signed catalog and installed packages")
        self.refresh_button.connect("clicked", lambda *_: self.refresh_catalog())
        header.pack_end(self.refresh_button)

        body = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=0)
        root.pack_start(body, True, True, 0)

        sidebar = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        sidebar.set_size_request(218, -1)
        sidebar.get_style_context().add_class("lm-sidebar")
        body.pack_start(sidebar, False, False, 0)

        brand = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=9)
        mark = _label("◈", "lm-brand-mark")
        brand.pack_start(mark, False, False, 0)
        brand_text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        brand_text.pack_start(_label("LiquidMetal", "lm-brand"), False, False, 0)
        brand_text.pack_start(_label("SOFTWARE CENTER", "lm-brand-sub"), False, False, 0)
        brand.pack_start(brand_text, True, True, 0)
        sidebar.pack_start(brand, False, False, 0)

        sidebar.pack_start(_label("LIBRARY", "lm-nav-title"), False, False, 0)
        self.nav_buttons: dict[str, Gtk.Button] = {}
        for key, title, icon in (
            ("discover", "Discover", "view-grid-symbolic"),
            ("installed", "Installed", "package-x-generic-symbolic"),
            ("updates", "Updates", "software-update-available-symbolic"),
            ("activity", "Activity", "view-list-symbolic"),
        ):
            button = Gtk.Button()
            button.set_relief(Gtk.ReliefStyle.NONE)
            button.get_style_context().add_class("lm-nav")
            row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
            row.pack_start(Gtk.Image.new_from_icon_name(icon, Gtk.IconSize.BUTTON), False, False, 0)
            label = Gtk.Label(label=title)
            label.set_xalign(0.0)
            row.pack_start(label, True, True, 0)
            if key == "updates":
                self.update_badge = _label("—", "lm-muted")
                row.pack_end(self.update_badge, False, False, 0)
            button.add(row)
            button.connect("clicked", self._on_nav, key)
            sidebar.pack_start(button, False, False, 0)
            self.nav_buttons[key] = button

        spacer = Gtk.Box()
        sidebar.pack_start(spacer, True, True, 0)
        sidebar.pack_start(_label("POWERED BY INGOT", "lm-nav-title"), False, False, 0)
        sidebar.pack_start(_label("Signed metadata\nTransactional installs\nLocal package database", "lm-sidebar-foot"), False, False, 0)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        body.pack_start(content, True, True, 0)
        self.stack = Gtk.Stack()
        self.stack.set_transition_type(Gtk.StackTransitionType.CROSSFADE)
        self.stack.set_transition_duration(130)
        content.pack_start(self.stack, True, True, 0)

        self.stack.add_named(self._build_discover_page(), "discover")
        self.stack.add_named(self._build_installed_page(), "installed")
        self.stack.add_named(self._build_updates_page(), "updates")
        self.stack.add_named(self._build_activity_page(), "activity")

        footer = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        footer.get_style_context().add_class("lm-status")
        self.progress = Gtk.ProgressBar()
        self.progress.set_no_show_all(True)
        self.progress.set_size_request(120, 5)
        self.status_label = _label("", "lm-status")
        footer.pack_start(self.status_label, True, True, 0)
        footer.pack_end(self.progress, False, False, 0)
        root.pack_end(footer, False, False, 0)
        self.nav_buttons["discover"].get_style_context().add_class("lm-selected")

    def _page_shell(self) -> tuple[Gtk.Box, Gtk.Box]:
        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=17)
        page.get_style_context().add_class("lm-content")
        scroll.add(page)
        return page, scroll

    def _build_discover_page(self) -> Gtk.Widget:
        page, scroll = self._page_shell()
        page.pack_start(_label("DISCOVER", "lm-eyebrow"), False, False, 0)
        page.pack_start(_label("Find your next tool", "lm-title"), False, False, 0)
        page.pack_start(_label("Explore packages from Copper's signature-verified repository.", "lm-subtitle"), False, False, 0)

        hero = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        hero.get_style_context().add_class("lm-hero")
        hero.pack_start(_label("SOFTWARE, WITHOUT THE GUESSWORK", "lm-eyebrow"), False, False, 0)
        hero.pack_start(_label("A calmer way to manage your system.", "lm-hero-title"), False, False, 0)
        hero.pack_start(_label("LiquidMetal uses Ingot for trusted package metadata and safe, recoverable system changes.", "lm-hero-copy", True), False, False, 0)
        hero.pack_start(_label("SIGNED CATALOG  ·  VERIFIED PAYLOADS  ·  TRANSACTIONAL INSTALLS", "lm-hero-pill"), False, False, 0)
        page.pack_start(hero, False, False, 0)

        controls = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        self.search_entry = Gtk.SearchEntry()
        self.search_entry.set_placeholder_text("Search applications and packages")
        self.search_entry.connect("search-changed", self._on_catalog_filter_changed)
        controls.pack_start(self.search_entry, True, True, 0)
        self.category_combo = Gtk.ComboBoxText()
        self.category_combo.append_text("All categories")
        self.category_combo.set_active(0)
        self.category_combo.connect("changed", self._on_catalog_filter_changed)
        controls.pack_end(self.category_combo, False, False, 0)
        page.pack_start(controls, False, False, 0)

        heading = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        heading.pack_start(_label("Explore the catalog", "lm-section"), True, True, 0)
        self.catalog_count = _label("Loading…", "lm-muted")
        heading.pack_end(self.catalog_count, False, False, 0)
        page.pack_start(heading, False, False, 0)

        self.catalog_grid = Gtk.FlowBox()
        self.catalog_grid.set_selection_mode(Gtk.SelectionMode.NONE)
        self.catalog_grid.set_homogeneous(True)
        self.catalog_grid.set_row_spacing(12)
        self.catalog_grid.set_column_spacing(12)
        self.catalog_grid.set_min_children_per_line(1)
        self.catalog_grid.set_max_children_per_line(3)
        page.pack_start(self.catalog_grid, False, False, 0)
        self.catalog_empty = _label("The catalog is not loaded yet.", "lm-muted")
        page.pack_start(self.catalog_empty, False, False, 0)
        self.catalog_more = _button("Load more packages")
        self.catalog_more.connect("clicked", self._load_more_catalog)
        self.catalog_more.set_no_show_all(True)
        page.pack_start(self.catalog_more, False, False, 0)
        return scroll

    def _build_installed_page(self) -> Gtk.Widget:
        page, scroll = self._page_shell()
        page.pack_start(_label("YOUR LIBRARY", "lm-eyebrow"), False, False, 0)
        page.pack_start(_label("Installed applications", "lm-title"), False, False, 0)
        page.pack_start(_label("Packages recorded by Ingot on this system.", "lm-subtitle"), False, False, 0)
        header = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        self.installed_count = _label("Loading…", "lm-muted")
        header.pack_start(self.installed_count, True, True, 0)
        self.installed_search = Gtk.SearchEntry()
        self.installed_search.set_placeholder_text("Filter installed packages")
        self.installed_search.set_size_request(220, -1)
        self.installed_search.connect("search-changed", lambda *_: self._render_installed())
        header.pack_end(self.installed_search, False, False, 0)
        refresh = _button("Refresh list")
        refresh.connect("clicked", lambda *_: self.refresh_catalog())
        header.pack_end(refresh, False, False, 0)
        page.pack_start(header, False, False, 0)
        self.installed_list = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=9)
        page.pack_start(self.installed_list, False, False, 0)
        self.installed_empty = _label("Installed package information will appear here.", "lm-muted")
        page.pack_start(self.installed_empty, False, False, 0)
        return scroll

    def _build_updates_page(self) -> Gtk.Widget:
        page, scroll = self._page_shell()
        page.pack_start(_label("STAY CURRENT", "lm-eyebrow"), False, False, 0)
        page.pack_start(_label("Updates", "lm-title"), False, False, 0)
        page.pack_start(_label("Check the signed repository for newer versions of installed packages.", "lm-subtitle"), False, False, 0)
        banner = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        banner.get_style_context().add_class("lm-hero")
        banner.pack_start(_label("You are in control.", "lm-hero-title"), False, False, 0)
        banner.pack_start(_label("LiquidMetal never silently updates packages. Review the available changes and choose when to apply them.", "lm-hero-copy", True), False, False, 0)
        actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self.check_updates_button = _button("Check for updates", "lm-primary")
        self.check_updates_button.connect("clicked", lambda *_: self.check_updates())
        self.update_all_button = _button("Update all")
        self.update_all_button.connect("clicked", lambda *_: self._confirm_update_all())
        actions.pack_start(self.check_updates_button, False, False, 0)
        actions.pack_start(self.update_all_button, False, False, 0)
        banner.pack_start(actions, False, False, 0)
        page.pack_start(banner, False, False, 0)
        self.updates_summary = _label("Updates have not been checked yet.", "lm-muted", True)
        page.pack_start(self.updates_summary, False, False, 0)
        self.updates_list = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=9)
        page.pack_start(self.updates_list, False, False, 0)
        return scroll

    def _build_activity_page(self) -> Gtk.Widget:
        page, scroll = self._page_shell()
        page.pack_start(_label("TRANSPARENCY", "lm-eyebrow"), False, False, 0)
        page.pack_start(_label("Activity", "lm-title"), False, False, 0)
        page.pack_start(_label("A session-local history of operations initiated from LiquidMetal.", "lm-subtitle"), False, False, 0)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.get_style_context().add_class("lm-card")
        self.activity_view = Gtk.TextView()
        self.activity_view.set_editable(False)
        self.activity_view.set_cursor_visible(False)
        self.activity_view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        self.activity_view.get_style_context().add_class("lm-activity-text")
        self.activity_buffer = self.activity_view.get_buffer()
        box.pack_start(self.activity_view, True, True, 0)
        page.pack_start(box, True, True, 0)
        self._render_activity()
        return scroll

    def _on_nav(self, _button: Gtk.Button, page: str) -> None:
        self.active_page = page
        self.stack.set_visible_child_name(page)
        for key, button in self.nav_buttons.items():
            context = button.get_style_context()
            if key == page:
                context.add_class("lm-selected")
            else:
                context.remove_class("lm-selected")
        if page == "installed":
            self._render_installed()
        elif page == "updates":
            self._render_updates()
        elif page == "activity":
            self._render_activity()

    def _set_status(self, message: str, tone: str = "normal") -> None:
        self.status_label.set_text(message)
        context = self.status_label.get_style_context()
        for style in ("lm-status-ok", "lm-status-warn", "lm-status-error"):
            context.remove_class(style)
        if tone == "ok":
            context.add_class("lm-status-ok")
        elif tone == "warn":
            context.add_class("lm-status-warn")
        elif tone == "error":
            context.add_class("lm-status-error")

    def _add_activity(self, message: str) -> None:
        stamp = datetime.now().strftime("%H:%M:%S")
        self.activity.append(f"{stamp}  {message}")
        self.activity = self.activity[-250:]
        self._render_activity()

    def _render_activity(self) -> None:
        if not hasattr(self, "activity_buffer"):
            return
        text = "\n".join(self.activity) if self.activity else "No activity yet. Package operations started here will be recorded in this view."
        self.activity_buffer.set_text(text)

    def _run_worker(
        self,
        label: str,
        function: Callable[[], Any],
        callback: Callable[[Any, Exception | None], None],
    ) -> None:
        if self.busy:
            self._set_status("Another operation is already running.", "warn")
            return
        self.busy = True
        self.refresh_button.set_sensitive(False)
        if hasattr(self, "check_updates_button"):
            self.check_updates_button.set_sensitive(False)
        self.progress.show()
        self.progress.set_fraction(0.0)
        self._pulse_id = GLib.timeout_add(90, self._pulse_progress)
        self._set_status(label + "…")

        def worker() -> None:
            try:
                result = function()
                error: Exception | None = None
            except Exception as exc:  # errors are shown on the GTK main loop
                result = None
                error = exc
            GLib.idle_add(self._finish_worker, label, result, error, callback)

        threading.Thread(target=worker, name="liquidmetal-worker", daemon=True).start()

    def _pulse_progress(self) -> bool:
        if not self.busy:
            return False
        self.progress.pulse()
        return True

    def _finish_worker(
        self,
        label: str,
        result: Any,
        error: Exception | None,
        callback: Callable[[Any, Exception | None], None],
    ) -> bool:
        self.busy = False
        self.refresh_button.set_sensitive(True)
        if hasattr(self, "check_updates_button"):
            self.check_updates_button.set_sensitive(True)
        self.progress.hide()
        if hasattr(self, "_pulse_id"):
            GLib.source_remove(self._pulse_id)
        callback(result, error)
        return False

    def refresh_catalog(self) -> bool:
        def load() -> tuple[dict[str, str], dict[str, str] | None, str | None]:
            # The repository and local installed database are independent
            # sources. A local list failure should not discard a valid signed
            # catalog that was fetched successfully.
            catalog = self.client.catalog()
            try:
                installed: dict[str, str] | None = dict(self.client.installed())
                installed_error = None
            except LiquidMetalError as exc:
                installed = None
                installed_error = str(exc)
            return catalog, installed, installed_error

        def complete(result: Any, error: Exception | None) -> None:
            if error:
                self.catalog_count.set_text(
                    "Refresh failed · previous catalog shown"
                    if self.catalog else "Catalog unavailable"
                )
                self._set_status(
                    "Catalog refresh failed; keeping the last verified catalog.",
                    "error",
                )
                self._show_error("Could not refresh the package catalog", error)
                return

            catalog, installed, installed_error = result
            self.catalog = catalog
            if installed is not None:
                self.installed = installed
            self.package_cache.clear()
            self.catalog_limit = 60
            self.updates = ()
            self.update_errors = ()
            self.update_checked = 0
            self.update_total = 0
            self.update_check_complete = False

            categories = sorted(set(self.catalog.values()), key=str.casefold)
            previous = self.category_combo.get_active_text() or "All categories"
            self.category_combo.remove_all()
            self.category_combo.append_text("All categories")
            for category in categories:
                self.category_combo.append_text(category)
            choices = ["All categories", *categories]
            self.category_combo.set_active(choices.index(previous) if previous in choices else 0)

            self._render_catalog()
            self._render_installed()
            self._render_updates()
            if installed_error:
                self._set_status(
                    f"Catalog verified · {len(self.catalog)} packages · installed list unavailable",
                    "warn",
                )
                self._show_error("Installed package list could not be refreshed", installed_error)
            else:
                self._set_status(
                    f"Catalog verified · {len(self.catalog)} packages · {len(self.installed)} installed",
                    "ok",
                )
            self._add_activity(f"Loaded signed catalog ({len(self.catalog)} packages).")

        self._run_worker("Refreshing signed catalog", load, complete)
        return False

    def _on_catalog_filter_changed(self, *_args: Any) -> None:
        self.catalog_limit = 60
        self._render_catalog()

    def _load_more_catalog(self, *_args: Any) -> None:
        self.catalog_limit += 60
        self._render_catalog()

    def _render_catalog(self) -> None:
        if not hasattr(self, "catalog_grid"):
            return
        for child in self.catalog_grid.get_children():
            self.catalog_grid.remove(child)
        term = self.search_entry.get_text().strip().casefold()
        category = self.category_combo.get_active_text() or "All categories"
        names = [
            name for name, group in sorted(self.catalog.items(), key=lambda item: item[0].casefold())
            if (category == "All categories" or group.casefold() == category.casefold())
            and (not term or term in name.casefold() or term in group.casefold())
        ]
        shown = names[:self.catalog_limit]
        self.catalog_count.set_text(
            f"{len(names)} packages" if len(shown) == len(names)
            else f"Showing {len(shown)} of {len(names)} packages"
        )
        self.catalog_empty.set_no_show_all(True)
        self.catalog_empty.set_text(
            "The signed catalog is empty."
            if not self.catalog and not self.busy
            else "No packages match this search and category."
        )
        self.catalog_empty.set_visible(not shown)
        for name in shown:
            child = Gtk.FlowBoxChild()
            child.add(self._make_package_card(name, self.catalog[name]))
            self.catalog_grid.add(child)
        remaining = max(0, len(names) - len(shown))
        self.catalog_more.set_label(f"Load 60 more packages · {remaining} remaining")
        self.catalog_more.set_no_show_all(True)
        self.catalog_more.set_visible(remaining > 0)
        self.catalog_grid.show_all()

    def _make_package_card(self, name: str, category: str) -> Gtk.Widget:
        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=9)
        card.get_style_context().add_class("lm-card")
        head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        icon = Gtk.Image.new_from_icon_name(_category_icon(category), Gtk.IconSize.DIALOG)
        icon.set_pixel_size(26)
        icon.get_style_context().add_class("lm-app-icon")
        head.pack_start(icon, False, False, 0)
        detail = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
        detail.pack_start(_label(name, "lm-app-name"), False, False, 0)
        detail.pack_start(_label(category.upper(), "lm-category"), False, False, 0)
        head.pack_start(detail, True, True, 0)
        card.pack_start(head, False, False, 0)

        package = self.package_cache.get(name)
        summary = (
            package.description if package and package.description
            else "Open package details to load its signed repository description."
        )
        card.pack_start(_label(summary, "lm-card-copy", True), False, False, 0)

        buttons = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=7)
        details = _button("Details")
        details.connect("clicked", lambda *_args, n=name, c=category: self.show_package_details(n, c))
        buttons.pack_start(details, False, False, 0)
        if name in self.installed:
            installed_label = _label(f"Installed · {self.installed[name]}", "lm-status-ok")
            buttons.pack_end(installed_label, False, False, 0)
        else:
            install = _button("Install", "lm-primary")
            install.connect("clicked", lambda *_args, n=name: self._confirm_install(n))
            buttons.pack_end(install, False, False, 0)
        card.pack_start(buttons, False, False, 0)
        return card

    def _render_installed(self) -> None:
        if not hasattr(self, "installed_list"):
            return
        for child in self.installed_list.get_children():
            self.installed_list.remove(child)
        all_items = sorted(self.installed.items(), key=lambda item: item[0].casefold())
        term = self.installed_search.get_text().strip().casefold()
        items = [
            (name, version) for name, version in all_items
            if not term or term in name.casefold() or term in version.casefold()
        ]
        self.installed_count.set_text(
            f"{len(items)} of {len(all_items)} installed packages"
            if len(items) != len(all_items) else f"{len(all_items)} installed packages"
        )
        self.installed_empty.set_no_show_all(True)
        self.installed_empty.set_text(
            "No packages are recorded as installed."
            if not all_items else "No installed packages match this filter."
        )
        self.installed_empty.set_visible(not items)
        for name, version in items:
            row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
            row.get_style_context().add_class("lm-row")
            info = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
            info.pack_start(_label(name, "lm-app-name"), False, False, 0)
            info.pack_start(_label(f"Version {version}", "lm-muted"), False, False, 0)
            row.pack_start(info, True, True, 0)
            remove = _button("Remove", "lm-danger")
            remove.connect("clicked", lambda *_args, n=name: self._confirm_remove(n))
            row.pack_end(remove, False, False, 0)
            self.installed_list.pack_start(row, False, False, 0)
        self.installed_list.show_all()

    def _render_updates(self) -> None:
        if not hasattr(self, "updates_list"):
            return
        for child in self.updates_list.get_children():
            self.updates_list.remove(child)
        self.update_badge.set_text(
            str(len(self.updates)) if self.updates else ("!" if self.update_errors else "—")
        )
        self.update_all_button.set_sensitive(bool(self.updates) and not self.busy)

        if not self.updates:
            if self.update_errors:
                summary = (
                    f"Checked {self.update_checked}/{self.update_total} installed packages. "
                    f"{len(self.update_errors)} package check(s) need attention."
                )
            elif not self.update_check_complete:
                summary = "Updates have not been checked yet."
            else:
                summary = f"No updates found across {self.update_total} installed packages."
            self.updates_summary.set_text(summary)
        else:
            summary = (
                f"{len(self.updates)} update(s) available after checking "
                f"{self.update_checked}/{self.update_total} installed packages."
            )
            if self.update_errors:
                summary += f" {len(self.update_errors)} package check(s) need attention."
            self.updates_summary.set_text(summary)

        for package in self.updates:
            row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
            row.get_style_context().add_class("lm-row")
            info = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
            info.pack_start(_label(package.name, "lm-app-name"), False, False, 0)
            current = self.installed.get(package.name, "unknown")
            if current == package.version:
                detail = f"Version {package.version} · verified payload changed"
            else:
                detail = f"{current} → {package.version} · {package.category}"
            info.pack_start(_label(detail, "lm-muted"), False, False, 0)
            row.pack_start(info, True, True, 0)
            update = _button("Update", "lm-primary")
            update.connect("clicked", lambda *_args, n=package.name: self._confirm_update(n))
            row.pack_end(update, False, False, 0)
            self.updates_list.pack_start(row, False, False, 0)
        self.updates_list.show_all()

    def check_updates(self) -> None:
        # Do not invalidate a valid update snapshot when another operation
        # prevents this check from starting.
        if self.busy:
            self._set_status("Another operation is already running.", "warn")
            return

        # A failed second check must never leave old Update buttons enabled.
        self.updates = ()
        self.update_errors = ()
        self.update_checked = 0
        self.update_total = 0
        self.update_check_complete = False
        self._render_updates()
        self.updates_summary.set_text("Checking installed package manifests and signed repository metadata…")

        def progress(done: int, total: int, name: str) -> None:
            GLib.idle_add(
                self._set_status,
                f"Checking updates · {done}/{total} · {name}",
            )

        def complete(result: Any, error: Exception | None) -> None:
            if error:
                self.updates = ()
                self.update_errors = (str(error),)
                self.update_checked = 0
                self.update_total = len(self.installed)
                self.update_check_complete = True
                self._render_updates()
                self._set_status("Update check failed; no stale update actions are available.", "error")
                self._show_error("Update check failed", error)
                return

            self.installed = dict(result.installed)
            self.updates = result.updates
            self.update_errors = result.errors
            self.update_checked = result.checked
            self.update_total = result.total
            self.update_check_complete = True
            self._render_catalog()
            self._render_installed()
            self._render_updates()
            tone = "warn" if result.errors else "ok"
            self._set_status(
                f"Update check complete · {len(result.updates)} available",
                tone,
            )
            self._add_activity(
                f"Checked updates: {result.checked}/{result.total} packages, "
                f"{len(result.updates)} available, {len(result.errors)} errors."
            )
            if result.errors:
                self._show_error("Some packages could not be checked", "\n".join(result.errors[:8]))

        self._run_worker(
            "Checking signed package updates",
            lambda: self.client.check_updates(on_progress=progress),
            complete,
        )

    def show_package_details(self, name: str, category: str) -> None:
        if self.busy:
            self._set_status("Wait for the current operation to finish before opening package details.", "warn")
            return
        dialog = Gtk.Dialog(title=name, transient_for=self, modal=True, destroy_with_parent=True)
        dialog.set_default_size(480, 360)
        dialog.add_button("Close", Gtk.ResponseType.CLOSE)
        dialog.connect("response", lambda widget, _response: widget.destroy())
        dialog_closed = {"value": False}
        dialog.connect("destroy", lambda *_: dialog_closed.__setitem__("value", True))
        content = dialog.get_content_area()
        content.set_spacing(12)
        content.set_margin_top(18)
        content.set_margin_bottom(18)
        content.set_margin_start(20)
        content.set_margin_end(20)
        content.pack_start(_label(name, "lm-title"), False, False, 0)
        status = _label("Loading signed package details…", "lm-muted")
        content.pack_start(status, False, False, 0)
        details_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        content.pack_start(details_box, True, True, 0)
        dialog.show_all()

        def complete(package: Any, error: Exception | None) -> None:
            # The user may close the dialog while metadata is still loading.
            # Do not touch destroyed GTK widgets from the worker completion.
            if dialog_closed["value"]:
                return
            if error:
                status.set_text(str(error))
                status.get_style_context().add_class("lm-status-error")
                return

            self.package_cache[name] = package
            self._render_catalog()
            status.set_text(f"{package.version} · {package.category} · {_format_size(package.size)}")
            description = package.description or "The repository did not provide a description for this package."
            details_box.pack_start(_label(description, "lm-subtitle", True), False, False, 0)
            if package.depends:
                details_box.pack_start(
                    _label("Dependencies: " + ", ".join(package.depends), "lm-muted", True),
                    False,
                    False,
                    0,
                )
            details_box.pack_start(_label("SHA-256", "lm-category"), False, False, 0)
            digest = Gtk.Label(label=package.sha256)
            digest.set_xalign(0.0)
            digest.set_line_wrap(True)
            digest.get_style_context().add_class("lm-muted")
            details_box.pack_start(digest, False, False, 0)

            action_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
            if name in self.installed:
                installed = _label(f"Installed · {self.installed[name]}", "lm-status-ok")
                action_box.pack_start(installed, False, False, 0)
                remove = _button("Remove", "lm-danger")
                remove.connect("clicked", lambda *_: (dialog.destroy(), self._confirm_remove(name)))
                action_box.pack_end(remove, False, False, 0)
            else:
                install = _button("Install", "lm-primary")
                install.connect("clicked", lambda *_: (dialog.destroy(), self._confirm_install(name)))
                action_box.pack_start(install, False, False, 0)
            details_box.pack_start(action_box, False, False, 0)
            dialog.show_all()

        self._run_worker(f"Loading {name}", lambda: self.client.package_info(name, category), complete)

    def _confirm_install(self, name: str) -> None:
        if self._confirm("Install package", f"Install {name} using Ingot's verified package transaction?"):
            self._run_mutation("install", name)

    def _confirm_update(self, name: str) -> None:
        if self._confirm("Update package", f"Apply the signed repository payload for {name} through Ingot?"):
            self._run_mutation("update", name)

    def _confirm_remove(self, name: str) -> None:
        message = (
            f"Remove {name}? Ingot will remove only files recorded in this package's install manifest. "
            "Review any applications that depend on it before continuing."
        )
        if self._confirm("Remove package", message):
            self._run_mutation("remove", name)

    def _confirm_update_all(self) -> None:
        if self._confirm("Update all packages", "Ask Ingot to update all installed packages whose signed repository payload has changed?"):
            self._run_mutation("update", None)

    def _confirm(self, title: str, message: str) -> bool:
        if self.busy:
            self._set_status("Another operation is already running.", "warn")
            return False
        dialog = Gtk.MessageDialog(
            transient_for=self,
            modal=True,
            destroy_with_parent=True,
            message_type=Gtk.MessageType.QUESTION,
            buttons=Gtk.ButtonsType.NONE,
            text=title,
        )
        dialog.format_secondary_text(message)
        dialog.add_button("Cancel", Gtk.ResponseType.CANCEL)
        dialog.add_button("Continue", Gtk.ResponseType.ACCEPT)
        response = dialog.run()
        dialog.destroy()
        return response == Gtk.ResponseType.ACCEPT

    def _run_mutation(self, action: str, name: str | None) -> None:
        label = {"install": "Installing", "remove": "Removing", "update": "Updating"}[action]
        subject = name or "all installed packages"
        self._run_worker(
            f"{label} {subject}",
            lambda: self.client.mutate(action, name),
            lambda result, error: self._mutation_complete(action, name, result, error),
        )

    def _mutation_complete(
        self,
        action: str,
        name: str | None,
        result: Any,
        error: Exception | None,
    ) -> None:
        subject = name or "all packages"
        failure: str | None = None
        if error is not None:
            failure = str(error)
            self._add_activity(f"{action.title()} failed for {subject}: {failure}")
        elif result is None or not result.ok:
            code = result.returncode if result is not None else 1
            failure = (result.output[-1600:] if result is not None else "") or f"Ingot exited with status {code}."
            self._add_activity(f"{action.title()} failed for {subject} (exit {code}).")
        else:
            self._add_activity(f"{action.title()} completed for {subject}.")
        if result is not None and result.output:
            self._add_activity(result.output[-1000:])

        # Ingot's update-all continues after individual package failures. A
        # non-zero exit can therefore mean that some packages were updated
        # successfully. Always reload the installed database after a mutation
        # attempt so the UI never leaves stale state on screen.
        # An install/remove/update invalidates any previous update check,
        # even when the Updates page is not currently visible.
        self.updates = ()
        self.update_errors = ()
        self.update_checked = 0
        self.update_total = 0
        self.update_check_complete = False
        self.package_cache.clear()
        self._render_updates()
        self._set_status(f"{action.title()} finished · refreshing package state", "warn" if failure else "ok")

        def load() -> tuple[dict[str, str] | None, dict[str, str] | None, tuple[str, ...]]:
            catalog: dict[str, str] | None = None
            installed: dict[str, str] | None = None
            errors: list[str] = []
            # Refresh each source independently: a network/catalog failure
            # must not leave a successfully changed local installed list stale.
            try:
                catalog = self.client.catalog()
            except Exception as exc:
                errors.append(f"Signed catalog: {exc}")
            try:
                installed = dict(self.client.installed())
            except Exception as exc:
                errors.append(f"Installed database: {exc}")
            return catalog, installed, tuple(errors)

        def refreshed(data: Any, refresh_error: Exception | None) -> None:
            if refresh_error:
                errors = (str(refresh_error),)
                catalog = installed = None
            else:
                catalog, installed, errors = data

            if catalog is not None:
                self.catalog = catalog
            if installed is not None:
                self.installed = installed
            self.package_cache.clear()
            self._render_catalog()
            self._render_installed()
            self._render_updates()

            problems = list(errors)
            if failure:
                problems.insert(0, f"Package operation: {failure}")
            if errors:
                refreshed_sources = []
                if catalog is not None:
                    refreshed_sources.append("catalog")
                if installed is not None:
                    refreshed_sources.append("installed package list")
                suffix = (
                    " Refreshed " + " and ".join(refreshed_sources) + "."
                    if refreshed_sources else " Kept the last available package state."
                )
                self._set_status(
                    f"{action.title()} finished · package state only partially refreshed",
                    "error",
                )
                self._show_error("Package state refresh incomplete", "\n".join(problems) + suffix)
            elif failure:
                self._set_status(f"{action.title()} reported an error · package state refreshed", "error")
                self._show_error(f"{action.title()} needs attention", failure)
            else:
                self._set_status(f"{action.title()} completed · {len(self.installed)} installed packages", "ok")

        self._run_worker("Refreshing package state", load, refreshed)

    def _show_error(self, title: str, detail: object) -> None:
        text = str(detail)
        dialog = Gtk.MessageDialog(
            transient_for=self,
            modal=True,
            destroy_with_parent=True,
            message_type=Gtk.MessageType.ERROR,
            buttons=Gtk.ButtonsType.CLOSE,
            text=title,
        )
        dialog.format_secondary_text(text[:1800])
        dialog.run()
        dialog.destroy()


class LiquidMetalApplication(Gtk.Application):
    def __init__(
        self,
        application_id: str = APP_ID,
        *,
        flags: Gio.ApplicationFlags = Gio.ApplicationFlags.FLAGS_NONE,
    ) -> None:
        # Injectable identity/flags make headless tests isolated from the
        # installed desktop's single-instance D-Bus service.
        super().__init__(application_id=application_id, flags=flags)
        self.window: LiquidMetalWindow | None = None

    def do_activate(self) -> None:
        if self.window is None:
            self.window = LiquidMetalWindow(self)
        self.window.show_all()
        self.window.present()


def main() -> int:
    try:
        application = LiquidMetalApplication()
        return application.run(sys.argv)
    except (ImportError, ValueError) as exc:
        sys.stderr.write(f"LiquidMetal: GTK 3 runtime is unavailable: {exc}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
