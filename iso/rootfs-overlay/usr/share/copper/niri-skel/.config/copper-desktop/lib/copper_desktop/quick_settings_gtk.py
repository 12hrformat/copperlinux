"""GTK 3 view for the Copper quick-settings panel.

``gi`` is imported lazily inside :func:`launch` so the rest of Copper Desktop
can import the suite on machines without GTK.  The view owns only widgets,
timers and threads; state collection and every backend call live in
:mod:`copper_desktop.quick_settings` so they stay testable without a display.

Threading rules:

* Backend calls always run on a short-lived worker thread.  Results return to
  the main loop through ``GLib.idle_add`` and are dropped once the window has
  closed or a scan has been superseded.
* The Wi-Fi password is read from the entry, the entry is cleared immediately
  and the secret is passed straight to ``network.connect_wifi`` on stdin.  It
  never enters argv, widget state or this module's attributes.
* Brightness and volume writes are debounced and coalesced so dragging a
  slider does not fire one subprocess per pixel.
"""

from __future__ import annotations

import sys
import threading
from typing import Any, Callable

from . import quick_settings as model
from .settings import load_settings


class _SliderWriter:
    """Debounce slider changes and keep at most one write in flight."""

    def __init__(
        self,
        glib: Any,
        delay_ms: int,
        apply_fn: Callable[[int, Callable[[BaseException | None], None]], None],
    ) -> None:
        self._glib = glib
        self._delay_ms = delay_ms
        self._apply_fn = apply_fn
        self.timer_id: int | None = None
        self.pending: int | None = None
        self.busy = False
        self.closed = False

    @property
    def idle(self) -> bool:
        return not self.busy and self.timer_id is None and self.pending is None

    def schedule(self, value: int) -> None:
        if self.closed:
            return
        self.pending = int(value)
        if self.busy or self.timer_id is not None:
            return
        self.timer_id = self._glib.timeout_add(self._delay_ms, self._fire)

    def _fire(self) -> bool:
        self.timer_id = None
        if self.closed or self.busy or self.pending is None:
            return False
        value = self.pending
        self.pending = None
        self.busy = True
        self._apply_fn(value, self._done)
        return False

    def _done(self, error: BaseException | None) -> None:
        self.busy = False
        if self.closed:
            return
        if self.pending is not None and self.timer_id is None:
            self.timer_id = self._glib.timeout_add(self._delay_ms, self._fire)

    def cancel(self) -> None:
        self.closed = True
        if self.timer_id is not None:
            try:
                self._glib.source_remove(self.timer_id)
            except Exception:
                pass
        self.timer_id = None
        self.pending = None


class QuickSettingsView:
    """Build and drive the floating quick-settings panel."""

    def __init__(
        self,
        gtk: Any,
        gdk: Any,
        glib: Any,
        pango: Any,
        settings: Any,
        snapshot: model.QuickSettingsSnapshot,
    ) -> None:
        self.Gtk = gtk
        self.Gdk = gdk
        self.GLib = glib
        self.Pango = pango
        self.settings = settings
        self.snapshot = snapshot
        self._closed = False
        self._syncing = False
        self._busy_tiles: set[str] = set()
        self._wifi_busy = False
        self._connect_busy = False
        self._scan_in_progress = False
        self._scan_seq = 0
        self._wifi_entries: tuple[model.WifiEntry, ...] = tuple(snapshot.networks)
        self._selected_ssid: str | None = None
        self._password_entry: Any = None
        self._connect_button: Any = None
        self._connect_ssid: str | None = None
        self.tiles: dict[str, dict[str, Any]] = {}
        self.sliders: dict[str, dict[str, Any]] = {}
        self._slider_writers: dict[str, _SliderWriter] = {}
        self._escape_keyval = gdk.keyval_from_name("Escape")
        self._build_window(snapshot)

    # ------------------------------------------------------------------
    # Construction
    # ------------------------------------------------------------------

    def _build_window(self, snapshot: model.QuickSettingsSnapshot) -> None:
        gtk = self.Gtk
        window = gtk.Window()
        window.set_title(model.TITLE)
        window.set_decorated(False)
        window.set_resizable(False)
        window.set_default_size(model.WINDOW_WIDTH, model.WINDOW_HEIGHT)
        window.set_size_request(model.WINDOW_WIDTH, model.WINDOW_HEIGHT)
        for setter in ("set_skip_taskbar_hint", "set_skip_pager_hint"):
            try:
                getattr(window, setter)(True)
            except Exception:
                pass
        window.set_app_paintable(True)
        window.get_style_context().add_class("qs-window")
        screen = window.get_screen()
        visual = screen.get_rgba_visual()
        if visual is not None:
            window.set_visual(visual)
        self.window = window
        self.screen = screen
        self._install_css()

        root = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=10)
        root.get_style_context().add_class("qs-root")
        window.add(root)

        root_child = root
        self.stack = gtk.Stack()
        self.stack.set_transition_type(gtk.StackTransitionType.CROSSFADE)
        self.stack.set_transition_duration(120)
        self.stack.set_hexpand(True)
        self.stack.set_vexpand(True)
        root_child.pack_start(self.stack, True, True, 0)

        self.home_page = self._build_home_page(snapshot)
        self.wifi_page = self._build_wifi_page()
        self.stack.add_named(self.home_page, "home")
        self.stack.add_named(self.wifi_page, "wifi")

        window.connect("key-press-event", self._on_key_press)
        window.connect("delete-event", self._on_delete)
        window.connect("destroy", self._on_destroy)
        self._apply_snapshot(snapshot)

    def _install_css(self) -> None:
        gtk = self.Gtk
        provider = gtk.CssProvider()
        try:
            provider.load_from_data(model.build_stylesheet(self.settings).encode("utf-8"))
        except Exception as exc:
            sys.stderr.write(
                f"copper-quick-settings: could not load theme CSS: {model.failure_detail(exc)}\n"
            )
            return
        gtk.StyleContext.add_provider_for_screen(
            self.screen, provider, gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        )

    def _make_header(self, title: str) -> tuple[Any, Any, Any]:
        gtk = self.Gtk
        box = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=1)
        heading = gtk.Label(label=title)
        heading.set_xalign(0.0)
        heading.get_style_context().add_class("qs-header-title")
        subtitle = gtk.Label(label="")
        subtitle.set_xalign(0.0)
        subtitle.get_style_context().add_class("qs-header-subtitle")
        box.pack_start(heading, False, False, 0)
        box.pack_start(subtitle, False, False, 0)
        return box, heading, subtitle

    def _make_tile(
        self,
        key: str,
        title: str,
        icon_name: str,
        on_click: Callable[[], None],
        *,
        chevron: bool = False,
    ) -> Any:
        gtk = self.Gtk
        button = gtk.Button()
        button.set_relief(gtk.ReliefStyle.NONE)
        button.get_style_context().add_class("qs-tile")
        button.set_hexpand(True)
        button.set_vexpand(False)

        content = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=4)
        top = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=4)
        icon = gtk.Image.new_from_icon_name(icon_name, gtk.IconSize.LARGE_TOOLBAR)
        icon.set_pixel_size(20)
        icon.get_style_context().add_class("qs-tile-icon")
        top.pack_start(icon, False, False, 0)
        if chevron:
            arrow = gtk.Image.new_from_icon_name("go-next-symbolic", gtk.IconSize.MENU)
            arrow.set_pixel_size(12)
            arrow.get_style_context().add_class("qs-tile-chevron")
            top.pack_end(arrow, False, False, 0)
        content.pack_start(top, False, False, 0)

        title_label = gtk.Label(label=title)
        title_label.set_xalign(0.0)
        title_label.set_ellipsize(self.Pango.EllipsizeMode.END)
        title_label.set_max_width_chars(14)
        title_label.get_style_context().add_class("qs-tile-title")
        content.pack_start(title_label, False, False, 0)

        status_label = gtk.Label(label="")
        status_label.set_xalign(0.0)
        status_label.set_ellipsize(self.Pango.EllipsizeMode.END)
        status_label.set_max_width_chars(14)
        status_label.get_style_context().add_class("qs-tile-subtitle")
        content.pack_start(status_label, False, False, 0)

        button.add(content)
        button.connect("clicked", lambda _button: on_click())
        button.set_tooltip_text(title)
        self.tiles[key] = {
            "button": button,
            "icon": icon,
            "title": title_label,
            "status": status_label,
        }
        return button

    def _build_home_page(self, snapshot: model.QuickSettingsSnapshot) -> Any:
        gtk = self.Gtk
        page = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=10)
        page.set_hexpand(True)
        page.set_vexpand(True)

        header, _heading, self.home_subtitle = self._make_header(model.TITLE)
        self.home_subtitle.set_text(f"Copper Desktop · {snapshot.theme_id}")
        page.pack_start(header, False, False, 0)

        grid = gtk.Grid()
        grid.set_column_homogeneous(True)
        grid.set_row_homogeneous(True)
        grid.set_column_spacing(8)
        grid.set_row_spacing(8)
        grid.set_hexpand(True)

        tiles = (
            ("wifi", "Wi-Fi", snapshot.network.icon, self._open_wifi_page, True),
            (
                "bluetooth",
                "Bluetooth",
                snapshot.bluetooth.icon,
                lambda: self._toggle_tile("bluetooth"),
                False,
            ),
            (
                "dnd",
                "Do Not Disturb",
                snapshot.notifications.icon,
                lambda: self._toggle_tile("dnd"),
                False,
            ),
            (
                "idle",
                "Keep awake",
                snapshot.idle.icon,
                lambda: self._toggle_tile("idle"),
                False,
            ),
            (
                "power",
                "Power mode",
                snapshot.power.icon,
                lambda: self._toggle_tile("power"),
                False,
            ),
            (
                "control",
                "Control centre",
                "view-grid-symbolic",
                lambda: self._open_external("control"),
                True,
            ),
        )
        for index, (key, title, icon_name, handler, chevron) in enumerate(tiles):
            tile = self._make_tile(
                key, title, icon_name, handler, chevron=chevron
            )
            grid.attach(tile, index % 3, index // 3, 1, 1)
        page.pack_start(grid, False, False, 0)

        sliders = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=4)
        sliders.pack_start(
            self._make_brightness_row(snapshot.brightness.available), False, False, 0
        )
        sliders.pack_start(
            self._make_volume_row(snapshot.volume.available), False, False, 0
        )
        page.pack_start(sliders, False, False, 0)

        self._slider_writers["brightness"] = _SliderWriter(
            self.GLib, 250, self._apply_brightness
        )
        self._slider_writers["volume"] = _SliderWriter(
            self.GLib, 250, self._apply_volume
        )

        self.home_status = gtk.Label(label="")
        self.home_status.set_xalign(0.0)
        self.home_status.set_ellipsize(self.Pango.EllipsizeMode.END)
        self.home_status.get_style_context().add_class("qs-status")
        page.pack_start(self.home_status, False, False, 0)

        spacer = gtk.Box()
        spacer.set_vexpand(True)
        page.pack_start(spacer, True, True, 0)

        footer = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=8)
        footer.get_style_context().add_class("qs-footer")
        self.battery_icon = gtk.Image.new_from_icon_name(
            snapshot.battery.icon, gtk.IconSize.BUTTON
        )
        self.battery_icon.set_pixel_size(16)
        self.battery_icon.get_style_context().add_class("qs-battery-icon")
        self.battery_icon.get_style_context().add_class("normal")
        footer.pack_start(self.battery_icon, False, False, 0)
        self.battery_label = gtk.Label(label="")
        self.battery_label.set_xalign(0.0)
        self.battery_label.get_style_context().add_class("qs-battery-text")
        footer.pack_start(self.battery_label, True, True, 0)

        settings_button = gtk.Button()
        settings_button.set_relief(gtk.ReliefStyle.NONE)
        settings_button.get_style_context().add_class("qs-footer-action")
        settings_box = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=4)
        gear = gtk.Image.new_from_icon_name("emblem-system-symbolic", gtk.IconSize.MENU)
        gear.set_pixel_size(13)
        settings_box.pack_start(gear, False, False, 0)
        gear_label = gtk.Label(label="Settings")
        settings_box.pack_start(gear_label, False, False, 0)
        settings_button.add(settings_box)
        settings_button.set_tooltip_text("Open Copper Desktop settings")
        settings_button.connect("clicked", lambda _button: self._open_external("settings"))
        footer.pack_end(settings_button, False, False, 0)
        page.pack_end(footer, False, False, 0)
        return page

    def _make_slider_row(
        self, kind: str, icon_name: str, lower: float, upper: float
    ) -> Any:
        gtk = self.Gtk
        row = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=8)
        row.get_style_context().add_class("qs-slider-row")
        row.set_hexpand(True)

        if kind == "volume":
            button = gtk.Button()
            button.set_relief(gtk.ReliefStyle.NONE)
            button.get_style_context().add_class("qs-icon-button")
            image = gtk.Image.new_from_icon_name(icon_name, gtk.IconSize.BUTTON)
            image.set_pixel_size(18)
            button.add(image)
            button.set_tooltip_text("Mute or unmute")
            button.connect("clicked", lambda _button: self._on_mute_clicked())
            row.pack_start(button, False, False, 0)
            self.volume_mute_button = button
            self.volume_icon = image
        else:
            icon = gtk.Image.new_from_icon_name(icon_name, gtk.IconSize.BUTTON)
            icon.set_pixel_size(18)
            icon.get_style_context().add_class("qs-slider-icon")
            row.pack_start(icon, False, False, 0)

        scale = gtk.Scale.new_with_range(gtk.Orientation.HORIZONTAL, lower, upper, 1)
        scale.set_digits(0)
        scale.set_draw_value(False)
        scale.set_hexpand(True)
        scale.set_valign(gtk.Align.CENTER)
        scale.get_style_context().add_class("qs-scale")
        scale.connect("value-changed", self._on_scale_changed, kind)
        row.pack_start(scale, True, True, 0)

        value = gtk.Label(label="")
        value.set_xalign(1.0)
        value.set_size_request(46, -1)
        value.get_style_context().add_class("qs-slider-value")
        row.pack_end(value, False, False, 0)

        self.sliders[kind] = {"scale": scale, "label": value}
        return row

    def _make_brightness_row(self, available: bool) -> Any:
        row = self._make_slider_row(
            "brightness", "display-brightness-symbolic", 1.0, 100.0
        )
        row.set_sensitive(bool(available))
        return row

    def _make_volume_row(self, available: bool) -> Any:
        row = self._make_slider_row(
            "volume", "audio-volume-high-symbolic", 0.0, 150.0
        )
        row.set_sensitive(bool(available))
        return row

    def _build_wifi_page(self) -> Any:
        gtk = self.Gtk
        page = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=8)
        page.set_hexpand(True)
        page.set_vexpand(True)

        header = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=6)
        back = gtk.Button()
        back.set_relief(gtk.ReliefStyle.NONE)
        back.get_style_context().add_class("qs-icon-button")
        back_image = gtk.Image.new_from_icon_name("go-previous-symbolic", gtk.IconSize.BUTTON)
        back_image.set_pixel_size(16)
        back.add(back_image)
        back.set_tooltip_text("Back")
        back.connect("clicked", lambda _button: self._go_home())
        header.pack_start(back, False, False, 0)

        title_box, _heading, self.wifi_subtitle = self._make_header("Wi-Fi")
        title_box.set_hexpand(True)
        header.pack_start(title_box, True, True, 0)

        self.refresh_button = gtk.Button()
        self.refresh_button.set_relief(gtk.ReliefStyle.NONE)
        self.refresh_button.get_style_context().add_class("qs-icon-button")
        refresh_image = gtk.Image.new_from_icon_name(
            "view-refresh-symbolic", gtk.IconSize.BUTTON
        )
        refresh_image.set_pixel_size(16)
        self.refresh_button.add(refresh_image)
        self.refresh_button.set_tooltip_text("Scan again")
        self.refresh_button.connect("clicked", lambda _button: self._start_scan())
        header.pack_end(self.refresh_button, False, False, 0)
        page.pack_start(header, False, False, 0)

        radio_row = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=8)
        radio_row.get_style_context().add_class("qs-slider-row")
        radio_icon = gtk.Image.new_from_icon_name(
            "network-wireless-symbolic", gtk.IconSize.BUTTON
        )
        radio_icon.set_pixel_size(18)
        radio_icon.get_style_context().add_class("qs-slider-icon")
        radio_row.pack_start(radio_icon, False, False, 0)
        radio_label = gtk.Label(label="Use Wi-Fi")
        radio_label.set_xalign(0.0)
        radio_label.get_style_context().add_class("qs-panel-label")
        radio_row.pack_start(radio_label, True, True, 0)
        self.wifi_switch = gtk.Switch()
        self.wifi_switch.set_valign(gtk.Align.CENTER)
        self.wifi_switch.get_style_context().add_class("qs-switch")
        self.wifi_switch.connect("notify::active", self._on_wifi_switch)
        radio_row.pack_end(self.wifi_switch, False, False, 0)
        page.pack_start(radio_row, False, False, 0)

        self.wifi_summary = gtk.Label(label="")
        self.wifi_summary.set_xalign(0.0)
        self.wifi_summary.set_ellipsize(self.Pango.EllipsizeMode.END)
        self.wifi_summary.get_style_context().add_class("qs-status")
        page.pack_start(self.wifi_summary, False, False, 0)

        rule = gtk.Box()
        rule.get_style_context().add_class("qs-section-rule")
        rule.set_size_request(-1, 1)
        page.pack_start(rule, False, False, 0)

        scrolled = gtk.ScrolledWindow()
        scrolled.set_policy(gtk.PolicyType.NEVER, gtk.PolicyType.AUTOMATIC)
        scrolled.set_shadow_type(gtk.ShadowType.NONE)
        scrolled.set_hexpand(True)
        scrolled.set_vexpand(True)
        scrolled.set_min_content_height(250)
        self.wifi_list = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=4)
        self.wifi_list.set_hexpand(True)
        scrolled.add(self.wifi_list)
        page.pack_start(scrolled, True, True, 0)

        self.wifi_status = gtk.Label(label="")
        self.wifi_status.set_xalign(0.0)
        self.wifi_status.set_ellipsize(self.Pango.EllipsizeMode.END)
        self.wifi_status.get_style_context().add_class("qs-status")
        page.pack_start(self.wifi_status, False, False, 0)
        return page

    # ------------------------------------------------------------------
    # Lifecycle
    # ------------------------------------------------------------------

    def present(self) -> None:
        self.stack.set_visible_child_name("home")
        self.window.show_all()
        self.window.present()

    def _on_delete(self, *_args: Any) -> bool:
        self._shutdown()
        return False

    def _on_destroy(self, *_args: Any) -> None:
        self._shutdown()

    def _shutdown(self) -> None:
        if self._closed:
            return
        self._closed = True
        self._scan_seq += 1
        for writer in self._slider_writers.values():
            writer.cancel()
        self._clear_form_refs()
        self._password_entry = None

    def _on_key_press(self, _widget: Any, event: Any) -> bool:
        if event.keyval == self._escape_keyval:
            if self.stack.get_visible_child_name() == "wifi":
                self._go_home()
            else:
                self.window.close()
            return True
        return False

    # ------------------------------------------------------------------
    # Threading helpers
    # ------------------------------------------------------------------

    def _run_async(
        self,
        work: Callable[[], Any],
        *,
        on_success: Callable[[Any], None] | None = None,
        on_error: Callable[[BaseException], None] | None = None,
    ) -> None:
        def runner() -> None:
            try:
                result = work()
            except Exception as exc:  # backend failures become UI status
                error: BaseException | None = exc
                result = None
            else:
                error = None

            def finish() -> bool:
                if self._closed:
                    return False
                if error is not None:
                    if on_error is not None:
                        on_error(error)
                    else:
                        self._set_status(model.failure_detail(error), error=True)
                elif on_success is not None:
                    on_success(result)
                return False

            self.GLib.idle_add(finish)

        threading.Thread(target=runner, daemon=True).start()

    def _refresh_snapshot(self, *, on_done: Callable[[], None] | None = None) -> None:
        settings = self.settings

        def work() -> model.QuickSettingsSnapshot:
            return model.collect_snapshot(settings)

        def done(snapshot: model.QuickSettingsSnapshot) -> None:
            self.snapshot = snapshot
            self._apply_snapshot(snapshot)
            if on_done is not None:
                on_done()

        self._run_async(work, on_success=done)

    # ------------------------------------------------------------------
    # Snapshot rendering
    # ------------------------------------------------------------------

    def _apply_snapshot(self, snapshot: model.QuickSettingsSnapshot) -> None:
        self._syncing = True
        try:
            self.home_subtitle.set_text(f"Copper Desktop · {snapshot.theme_id}")
            self._update_tile(
                "wifi",
                snapshot.network.icon,
                snapshot.network.status,
                snapshot.network.active,
                snapshot.network.available,
            )
            self._update_tile(
                "bluetooth",
                snapshot.bluetooth.icon,
                snapshot.bluetooth.status,
                snapshot.bluetooth.active,
                snapshot.bluetooth.available,
            )
            self._update_tile(
                "dnd",
                snapshot.notifications.icon,
                snapshot.notifications.status,
                snapshot.notifications.active,
                snapshot.notifications.available,
            )
            self._update_tile(
                "idle",
                snapshot.idle.icon,
                snapshot.idle.status,
                snapshot.idle.enabled,
                snapshot.idle.available,
            )
            self._update_tile(
                "power",
                snapshot.power.icon,
                snapshot.power.status,
                False,
                snapshot.power.available,
            )
            self._update_tile("control", "view-grid-symbolic", "Open panel", False, True)

            brightness = snapshot.brightness
            self._set_slider(
                "brightness",
                brightness.percent,
                brightness.available,
                brightness.status if brightness.available else "Unavailable",
            )
            volume = snapshot.volume
            self._set_slider(
                "volume",
                volume.percent,
                volume.available,
                volume.status if volume.available else "Unavailable",
            )
            self.volume_icon.set_from_icon_name(volume.icon, self.Gtk.IconSize.BUTTON)
            self.volume_icon.set_pixel_size(18)
            self.volume_mute_button.set_sensitive(bool(volume.available))

            battery = snapshot.battery
            self.battery_icon.set_from_icon_name(battery.icon, self.Gtk.IconSize.BUTTON)
            self.battery_icon.set_pixel_size(16)
            icon_css = self.battery_icon.get_style_context()
            for tone in ("normal", "charging", "warning", "critical"):
                icon_css.remove_class(tone)
            icon_css.add_class(battery.tone if battery.available else "normal")
            label = battery.status if battery.available else "No battery data"
            self.battery_label.set_text(label)
            self.battery_label.set_tooltip_text(battery.summary)

            net = snapshot.network
            self.wifi_switch.set_active(bool(net.wifi_enabled))
            self.wifi_switch.set_sensitive(
                bool(
                    net.available
                    and net.wifi_present
                    and net.wifi_enabled is not None
                    and not self._wifi_busy
                    and not self._connect_busy
                )
            )
            if not net.available:
                summary = net.detail or "NetworkManager unavailable"
            elif net.connected and net.kind == "wifi":
                via = f" · {net.interface}" if net.interface else ""
                summary = f"Connected to {net.connection or 'Wi-Fi'}{via}"
            elif net.wifi_enabled is False:
                summary = "Wi-Fi is off"
            elif not net.wifi_present:
                summary = net.detail or "No Wi-Fi adapter detected"
            elif net.connected:
                label = net.connection or net.interface or net.kind or "network"
                summary = f"{net.kind or 'Network'} connected · {label}"
            else:
                summary = "Wi-Fi is on · not connected"
            self.wifi_summary.set_text(summary)
            self.wifi_subtitle.set_text(net.interface or "Scan and connect")
            self.refresh_button.set_sensitive(
                bool(
                    net.wifi_usable
                    and not self._scan_in_progress
                    and not self._connect_busy
                    and not self._wifi_busy
                )
            )
            if not net.wifi_usable:
                if self._scan_in_progress:
                    self._scan_in_progress = False
                    self._scan_seq += 1
                self._wifi_entries = ()
                self._selected_ssid = None
                self._render_wifi_list()
        finally:
            self._syncing = False

    def _update_tile(
        self,
        key: str,
        icon_name: str,
        status: str,
        active: bool,
        available: bool,
    ) -> None:
        entry = self.tiles[key]
        entry["icon"].set_from_icon_name(icon_name, self.Gtk.IconSize.LARGE_TOOLBAR)
        entry["icon"].set_pixel_size(20)
        entry["status"].set_text(status)
        context = entry["button"].get_style_context()
        if active:
            context.add_class("active")
        else:
            context.remove_class("active")
        entry["button"].set_sensitive(bool(available) and key not in self._busy_tiles)

    def _set_slider(self, kind: str, percent: int, available: bool, label: str) -> None:
        state = self.sliders[kind]
        writer = self._slider_writers[kind]
        if writer.idle:
            state["scale"].set_value(float(percent))
        state["scale"].set_sensitive(bool(available))
        state["label"].set_text(label)

    def _set_status(self, text: str, *, error: bool = False) -> None:
        self.home_status.set_text(text)
        context = self.home_status.get_style_context()
        if error:
            context.add_class("error")
        else:
            context.remove_class("error")

    def _set_wifi_status(self, text: str, *, error: bool = False) -> None:
        self.wifi_status.set_text(text)
        context = self.wifi_status.get_style_context()
        if error:
            context.add_class("error")
        else:
            context.remove_class("error")

    # ------------------------------------------------------------------
    # Home actions
    # ------------------------------------------------------------------

    def _toggle_tile(self, key: str) -> None:
        if key in self._busy_tiles or self._closed:
            return
        snapshot = self.snapshot
        settings = self.settings
        if key == "bluetooth":
            if not snapshot.bluetooth.available:
                return
            target = not snapshot.bluetooth.powered
            work = lambda: model.set_bluetooth(settings, target)  # noqa: E731
        elif key == "dnd":
            if not snapshot.notifications.available:
                return
            target = not snapshot.notifications.dnd
            work = lambda: model.set_dnd(settings, target)  # noqa: E731
        elif key == "idle":
            if not snapshot.idle.available:
                return
            target = not snapshot.idle.enabled
            work = lambda: model.set_idle(settings, target)  # noqa: E731
        elif key == "power":
            if not snapshot.power.available:
                return
            work = lambda: model.cycle_power(settings)  # noqa: E731
        else:
            return
        self._busy_tiles.add(key)
        self.tiles[key]["button"].set_sensitive(False)

        def done(_result: Any) -> None:
            self._busy_tiles.discard(key)
            self._refresh_snapshot()

        def failed(exc: BaseException) -> None:
            self._busy_tiles.discard(key)
            self._update_tile(
                key,
                self._tile_icon(key),
                self._tile_status(key),
                self._tile_active(key),
                True,
            )
            self._set_status(model.failure_detail(exc), error=True)

        self._run_async(work, on_success=done, on_error=failed)

    def _tile_icon(self, key: str) -> str:
        mapping = {
            "wifi": self.snapshot.network.icon,
            "bluetooth": self.snapshot.bluetooth.icon,
            "dnd": self.snapshot.notifications.icon,
            "idle": self.snapshot.idle.icon,
            "power": self.snapshot.power.icon,
        }
        return mapping.get(key, "system-run-symbolic")

    def _tile_status(self, key: str) -> str:
        mapping = {
            "wifi": self.snapshot.network.status,
            "bluetooth": self.snapshot.bluetooth.status,
            "dnd": self.snapshot.notifications.status,
            "idle": self.snapshot.idle.status,
            "power": self.snapshot.power.status,
        }
        return mapping.get(key, "")

    def _tile_active(self, key: str) -> bool:
        mapping = {
            "wifi": self.snapshot.network.active,
            "bluetooth": self.snapshot.bluetooth.active,
            "dnd": self.snapshot.notifications.active,
            "idle": self.snapshot.idle.enabled,
        }
        return mapping.get(key, False)

    def _open_external(self, target: str) -> None:
        settings = self.settings
        if target == "settings":
            work = lambda: model.open_settings(settings)  # noqa: E731
        else:
            work = lambda: model.open_control_centre(settings)  # noqa: E731
        self._set_status("Opening…")
        self._run_async(work, on_success=lambda _result: self._close_after_action())

    def _close_after_action(self) -> None:
        if not self._closed:
            self.window.close()

    def _on_mute_clicked(self) -> None:
        if self._closed or not self.snapshot.volume.available:
            return
        settings = self.settings
        self.volume_mute_button.set_sensitive(False)
        self._run_async(
            lambda: model.toggle_mute(settings),
            on_success=lambda _result: self._refresh_snapshot(),
            on_error=self._mute_failed,
        )

    def _mute_failed(self, exc: BaseException) -> None:
        self.volume_mute_button.set_sensitive(bool(self.snapshot.volume.available))
        self._set_status(model.failure_detail(exc), error=True)

    # ------------------------------------------------------------------
    # Slider actions
    # ------------------------------------------------------------------

    def _on_scale_changed(self, scale: Any, kind: str) -> None:
        if self._syncing or self._closed:
            return
        value = int(round(scale.get_value()))
        state = self.sliders[kind]
        if kind == "brightness":
            state["label"].set_text(f"{value}%")
        else:
            state["label"].set_text("Muted" if self.snapshot.volume.muted else f"{value}%")
        writer = self._slider_writers.get(kind)
        if writer is not None:
            writer.schedule(value)

    def _slider_finished(self, done: Callable[[BaseException | None], None], exc: BaseException | None) -> None:
        if exc is not None:
            self._set_status(model.failure_detail(exc), error=True)
        done(exc)

    def _apply_brightness(self, value: int, done: Callable[[BaseException | None], None]) -> None:
        settings = self.settings
        self._run_async(
            lambda: model.set_brightness(settings, value),
            on_success=lambda _result: self._slider_finished(done, None),
            on_error=lambda exc: self._slider_finished(done, exc),
        )

    def _apply_volume(self, value: int, done: Callable[[BaseException | None], None]) -> None:
        settings = self.settings
        self._run_async(
            lambda: model.set_volume(settings, value),
            on_success=lambda _result: self._slider_finished(done, None),
            on_error=lambda exc: self._slider_finished(done, exc),
        )

    # ------------------------------------------------------------------
    # Wi-Fi page
    # ------------------------------------------------------------------

    def _open_wifi_page(self) -> None:
        if self._closed:
            return
        self._set_status("")
        self._set_wifi_status("")
        self._selected_ssid = None
        self.stack.set_visible_child_name("wifi")
        self._render_wifi_list()
        if self.snapshot.network.wifi_usable:
            self._start_scan()
        elif self.snapshot.network.available:
            self._refresh_snapshot(on_done=self._after_radio_change)

    def _go_home(self) -> None:
        if self._closed:
            return
        self._scan_seq += 1
        self._scan_in_progress = False
        self._selected_ssid = None
        self._clear_form_refs()
        if not self._snapshot_wifi_usable():
            self._wifi_entries = ()
        self.stack.set_visible_child_name("home")
        self._set_wifi_status("")
        self.refresh_button.set_sensitive(self._snapshot_wifi_usable())

    def _snapshot_wifi_usable(self) -> bool:
        return bool(self.snapshot.network.wifi_usable and not self._wifi_busy)

    def _on_wifi_switch(self, switch: Any, _pspec: Any) -> None:
        if self._syncing or self._closed:
            return
        if self._wifi_busy or self._connect_busy:
            self._sync_switch()
            return
        net = self.snapshot.network
        if not net.available or not net.wifi_present:
            self._sync_switch()
            return
        target = bool(switch.get_active())
        self._wifi_busy = True
        self.wifi_switch.set_sensitive(False)
        self.refresh_button.set_sensitive(False)
        self._set_wifi_status("Turning Wi-Fi on…" if target else "Turning Wi-Fi off…")
        settings = self.settings

        def done(_result: Any) -> None:
            self._wifi_busy = False
            self._scan_seq += 1
            self._scan_in_progress = False
            if target:
                self._wifi_entries = ()
            else:
                self._wifi_entries = ()
                self._selected_ssid = None
                self._clear_form_refs()
            self._refresh_snapshot(on_done=self._after_radio_change)

        def failed(exc: BaseException) -> None:
            self._wifi_busy = False
            self._sync_switch()
            self.refresh_button.set_sensitive(self._snapshot_wifi_usable())
            self._set_wifi_status(model.failure_detail(exc), error=True)

        self._run_async(
            lambda: model.set_wifi(settings, target), on_success=done, on_error=failed
        )

    def _after_radio_change(self) -> None:
        if self._closed:
            return
        should_scan = bool(
            self.snapshot.network.wifi_usable
            and self.stack.get_visible_child_name() == "wifi"
        )
        self._render_wifi_list()
        if should_scan:
            self._start_scan()
        else:
            self._set_wifi_status("")

    def _sync_switch(self) -> None:
        self._syncing = True
        try:
            self.wifi_switch.set_active(bool(self.snapshot.network.wifi_enabled))
            self.wifi_switch.set_sensitive(
                bool(
                    self.snapshot.network.available
                    and self.snapshot.network.wifi_present
                    and self.snapshot.network.wifi_enabled is not None
                    and not self._wifi_busy
                    and not self._connect_busy
                )
            )
        finally:
            self._syncing = False

    def _start_scan(self) -> None:
        if self._closed or not self.snapshot.network.wifi_usable:
            self._render_wifi_list()
            return
        if self._scan_in_progress:
            return
        self._scan_in_progress = True
        self._scan_seq += 1
        seq = self._scan_seq
        self.refresh_button.set_sensitive(False)
        self._set_wifi_status("Scanning for networks…")
        self._render_wifi_list()
        settings = self.settings

        def finish(entries: tuple[model.WifiEntry, ...] | None, error: BaseException | None) -> None:
            if self._closed or seq != self._scan_seq:
                return
            self._scan_in_progress = False
            self.refresh_button.set_sensitive(self._snapshot_wifi_usable())
            if self._connect_busy:
                # The connect worker will refresh and rescan when it finishes;
                # do not wipe the in-progress form underneath the user.
                if error is None:
                    self._wifi_entries = tuple(entries or ())
                return
            if self.snapshot.network.wifi_enabled is False:
                self._wifi_entries = ()
                self._render_wifi_list()
                return
            if error is not None:
                self._wifi_entries = ()
                self._selected_ssid = None
                self._set_wifi_status(model.failure_detail(error), error=True)
                self._render_wifi_list()
                return
            form_open = self._password_entry is not None and self._selected_ssid is not None
            self._wifi_entries = tuple(entries or ())
            if form_open and any(entry.ssid == self._selected_ssid for entry in self._wifi_entries):
                # Keep the password form (and anything typed into it) alive
                # while a background refresh finishes.
                self._set_wifi_status(f"{len(self._wifi_entries)} network(s) found")
                return
            self._selected_ssid = None
            if self._wifi_entries:
                self._set_wifi_status(f"{len(self._wifi_entries)} network(s) found")
            else:
                self._set_wifi_status("No Wi-Fi networks found")
            self._render_wifi_list()

        self._run_async(
            lambda: model.scan_networks(rescan=True, settings=settings),
            on_success=lambda entries: finish(entries, None),
            on_error=lambda exc: finish(None, exc),
        )

    def _clear_form_refs(self) -> None:
        if self._password_entry is not None:
            try:
                self._password_entry.set_text("")
            except Exception:
                pass
        self._password_entry = None
        self._connect_button = None
        self._connect_ssid = None

    def _clear_wifi_list_children(self) -> None:
        self._clear_form_refs()
        for child in list(self.wifi_list.get_children()):
            self.wifi_list.remove(child)

    def _empty_state(self) -> tuple[str, str]:
        net = self.snapshot.network
        if not net.available:
            return "NetworkManager unavailable", net.detail or "nmcli is not installed"
        if net.wifi_enabled is False:
            return "Wi-Fi is off", "Turn Wi-Fi on to scan for nearby networks."
        if not net.wifi_present:
            return "No Wi-Fi adapter", net.detail or "No physical Wi-Fi adapter was detected."
        if self._scan_in_progress:
            return "Scanning…", "Looking for nearby Wi-Fi networks."
        return "No networks found", "Refresh to scan again."

    def _render_wifi_list(self) -> None:
        gtk = self.Gtk
        self._clear_wifi_list_children()
        net = self.snapshot.network
        if not net.wifi_usable:
            title, detail = self._empty_state()
            self._pack_empty_state(title, detail)
            return
        if not self._wifi_entries:
            title, detail = self._empty_state()
            self._pack_empty_state(title, detail)
            return
        for entry in self._wifi_entries:
            container = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=2)
            row_button = gtk.Button()
            row_button.set_relief(gtk.ReliefStyle.NONE)
            context = row_button.get_style_context()
            context.add_class("qs-network-row")
            if entry.in_use:
                context.add_class("connected")
            row_button.set_sensitive(not self._connect_busy)

            row = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=8)
            icon_name = (
                "channel-secure-symbolic" if entry.secured else "network-wireless-symbolic"
            )
            icon = gtk.Image.new_from_icon_name(icon_name, gtk.IconSize.BUTTON)
            icon.set_pixel_size(16)
            icon.get_style_context().add_class("qs-network-icon")
            row.pack_start(icon, False, False, 0)
            text_box = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=1)
            name = gtk.Label(label=entry.ssid)
            name.set_xalign(0.0)
            name.set_ellipsize(self.Pango.EllipsizeMode.END)
            name.set_max_width_chars(26)
            name.get_style_context().add_class("qs-network-name")
            text_box.pack_start(name, False, False, 0)
            meta_bits = [f"{entry.signal}%", entry.security or "open"]
            if entry.channel:
                meta_bits.append(f"ch {entry.channel}")
            if entry.rate:
                meta_bits.append(entry.rate)
            meta = gtk.Label(label=" · ".join(meta_bits))
            meta.set_xalign(0.0)
            meta.set_ellipsize(self.Pango.EllipsizeMode.END)
            meta.set_max_width_chars(38)
            meta.get_style_context().add_class("qs-network-meta")
            text_box.pack_start(meta, False, False, 0)
            row.pack_start(text_box, True, True, 0)
            if entry.in_use:
                badge = gtk.Label(label="Connected")
                badge.get_style_context().add_class("qs-network-meta")
                row.pack_end(badge, False, False, 0)
            row_button.add(row)
            row_button.connect("clicked", self._on_network_clicked, entry)
            container.pack_start(row_button, False, False, 0)

            if entry.in_use:
                actions = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=6)
                actions.get_style_context().add_class("qs-network-actions")
                disconnect = gtk.Button(label="Disconnect")
                disconnect.set_relief(gtk.ReliefStyle.NONE)
                disconnect.get_style_context().add_class("qs-danger")
                disconnect.set_sensitive(not self._connect_busy)
                disconnect.connect("clicked", self._on_disconnect_clicked)
                actions.pack_start(disconnect, False, False, 0)
                container.pack_start(actions, False, False, 0)
            elif self._selected_ssid == entry.ssid and entry.secured:
                container.pack_start(self._build_connect_form(entry), False, False, 0)
            self.wifi_list.pack_start(container, False, False, 0)
        # Rows and inline password forms are created after the window was
        # shown, so newly packed children must be explicitly shown.
        self.wifi_list.show_all()

    def _pack_empty_state(self, title_text: str, detail_text: str) -> None:
        gtk = self.Gtk
        box = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=4)
        box.set_valign(gtk.Align.CENTER)
        box.set_vexpand(True)
        box.set_halign(gtk.Align.CENTER)
        title = gtk.Label(label=title_text)
        title.get_style_context().add_class("qs-empty-title")
        detail = gtk.Label(label=detail_text)
        detail.set_line_wrap(True)
        detail.set_justify(gtk.Justification.CENTER)
        detail.set_max_width_chars(38)
        detail.get_style_context().add_class("qs-empty-detail")
        box.pack_start(title, False, False, 0)
        box.pack_start(detail, False, False, 0)
        self.wifi_list.pack_start(box, True, True, 0)
        self.wifi_list.show_all()

    def _build_connect_form(self, entry: model.WifiEntry) -> Any:
        gtk = self.Gtk
        form = gtk.Box(orientation=gtk.Orientation.VERTICAL, spacing=6)
        form.get_style_context().add_class("qs-network-actions")
        row = gtk.Box(orientation=gtk.Orientation.HORIZONTAL, spacing=6)

        password = gtk.Entry()
        password.get_style_context().add_class("qs-entry")
        password.set_placeholder_text("Wi-Fi password")
        password.set_visibility(False)
        password.set_input_purpose(gtk.InputPurpose.PASSWORD)
        password.set_hexpand(True)
        password.connect("activate", self._on_password_activate, entry)
        row.pack_start(password, True, True, 0)

        connect = gtk.Button(label="Connect")
        connect.set_relief(gtk.ReliefStyle.NONE)
        connect.get_style_context().add_class("qs-primary")
        connect.connect("clicked", self._on_connect_clicked, password, entry)
        row.pack_start(connect, False, False, 0)

        cancel = gtk.Button(label="Cancel")
        cancel.set_relief(gtk.ReliefStyle.NONE)
        cancel.get_style_context().add_class("qs-secondary")
        cancel.connect("clicked", self._on_cancel_connect)
        row.pack_start(cancel, False, False, 0)
        form.pack_start(row, False, False, 0)

        self._password_entry = password
        self._connect_button = connect
        self._connect_ssid = entry.ssid
        return form

    def _on_network_clicked(self, _button: Any, entry: model.WifiEntry) -> None:
        if self._closed or self._connect_busy:
            return
        if entry.in_use:
            return
        if not entry.secured:
            self._begin_connect(entry, None)
            return
        if self._selected_ssid == entry.ssid:
            self._selected_ssid = None
            self._render_wifi_list()
            return
        self._selected_ssid = entry.ssid
        self._set_wifi_status(f"Enter the password for {entry.ssid}")
        self._render_wifi_list()
        if self._password_entry is not None:
            self._password_entry.grab_focus()

    def _on_cancel_connect(self, _button: Any) -> None:
        if self._connect_busy:
            return
        self._selected_ssid = None
        self._set_wifi_status("")
        self._render_wifi_list()

    def _on_password_activate(self, entry_widget: Any, entry: model.WifiEntry) -> None:
        if self._connect_busy:
            return
        self._submit_password(entry_widget, entry)

    def _on_connect_clicked(
        self, _button: Any, entry_widget: Any, entry: model.WifiEntry
    ) -> None:
        if self._connect_busy:
            return
        self._submit_password(entry_widget, entry)

    def _submit_password(self, entry_widget: Any, entry: model.WifiEntry) -> None:
        password = entry_widget.get_text()
        # Clear the visible entry immediately; only the worker closure keeps
        # the secret until the subprocess returns.
        entry_widget.set_text("")
        if not password:
            self._set_wifi_status("Enter the Wi-Fi password", error=True)
            return
        entry_widget.set_sensitive(False)
        if self._connect_button is not None:
            self._connect_button.set_sensitive(False)
        self._begin_connect(entry, password, entry_widget)

    def _begin_connect(
        self,
        entry: model.WifiEntry,
        password: str | None,
        entry_widget: Any = None,
    ) -> None:
        if self._connect_busy or self._closed:
            return
        self._connect_busy = True
        self.refresh_button.set_sensitive(False)
        self.wifi_switch.set_sensitive(False)
        self._set_wifi_status(f"Connecting to {entry.ssid}…", error=False)
        settings = self.settings
        ssid = entry.ssid

        def refresh_failed(exc: BaseException) -> None:
            self._connect_busy = False
            if self._closed:
                return
            self._apply_snapshot(self.snapshot)
            self._render_wifi_list()
            self._set_wifi_status(model.failure_detail(exc), error=True)

        def failed(exc: BaseException) -> None:
            self._connect_busy = False
            if self._closed:
                return
            self._apply_snapshot(self.snapshot)
            if entry_widget is not None and self._password_entry is entry_widget:
                entry_widget.set_sensitive(True)
                if self._connect_button is not None:
                    self._connect_button.set_sensitive(True)
            else:
                self._render_wifi_list()
            self._set_wifi_status(model.failure_detail(exc), error=True)

        def done(_result: Any) -> None:
            # Keep _connect_busy set until the refreshed snapshot has been
            # applied; otherwise the switch and rows briefly re-enable while
            # the post-connect state is still stale.
            self._selected_ssid = None
            self._clear_form_refs()
            self._render_wifi_list()

            def after(snapshot: model.QuickSettingsSnapshot) -> None:
                self._connect_busy = False
                self.snapshot = snapshot
                self._apply_snapshot(snapshot)
                self._set_wifi_status(f"Connected to {ssid}")
                self._start_scan()

            self._run_async(
                lambda: model.collect_snapshot(settings),
                on_success=after,
                on_error=refresh_failed,
            )

        self._run_async(
            lambda: model.connect_network(settings, ssid, password),
            on_success=done,
            on_error=failed,
        )

    def _on_disconnect_clicked(self, button: Any) -> None:
        if self._connect_busy or self._closed:
            return
        self._connect_busy = True
        button.set_sensitive(False)
        self.refresh_button.set_sensitive(False)
        self.wifi_switch.set_sensitive(False)
        self._set_wifi_status("Disconnecting…")
        settings = self.settings

        def refresh_failed(exc: BaseException) -> None:
            self._connect_busy = False
            if self._closed:
                return
            self._apply_snapshot(self.snapshot)
            self._render_wifi_list()
            self._set_wifi_status(model.failure_detail(exc), error=True)

        def failed(exc: BaseException) -> None:
            self._connect_busy = False
            if self._closed:
                return
            self._apply_snapshot(self.snapshot)
            self._render_wifi_list()
            self._set_wifi_status(model.failure_detail(exc), error=True)

        def done(_result: Any) -> None:
            self._selected_ssid = None
            self._clear_form_refs()
            self._render_wifi_list()

            def after(snapshot: model.QuickSettingsSnapshot) -> None:
                self._connect_busy = False
                self.snapshot = snapshot
                self._apply_snapshot(snapshot)
                self._set_wifi_status("Disconnected")
                self._start_scan()

            self._run_async(
                lambda: model.collect_snapshot(settings),
                on_success=after,
                on_error=refresh_failed,
            )

        self._run_async(
            lambda: model.disconnect_network(settings),
            on_success=done,
            on_error=failed,
        )


def launch(argv: list[str] | None = None) -> int:
    """Launch the GTK quick-settings panel.

    Returns 0 after the window closes; 2 when GTK or a display is missing.
    """

    del argv
    try:
        import gi

        gi.require_version("Gtk", "3.0")
        gi.require_version("Gdk", "3.0")
        from gi.repository import Gdk, GLib, Gtk, Pango
    except (ImportError, ValueError) as exc:
        sys.stderr.write(f"copper-quick-settings: GTK 3 is unavailable: {exc}\n")
        return 2
    try:
        checked = Gtk.init_check(None)
    except Exception as exc:
        sys.stderr.write(
            f"copper-quick-settings: could not initialise GTK: {model.failure_detail(exc)}\n"
        )
        return 2
    if isinstance(checked, tuple):
        ok = bool(checked[0]) if checked else False
    else:
        ok = bool(checked)
    if not ok:
        sys.stderr.write("copper-quick-settings: no display is available\n")
        return 2
    GLib.set_prgname(model.APP_ID)
    Gdk.set_program_class(model.APP_ID)
    GLib.set_application_name(model.TITLE)
    settings = load_settings()
    snapshot = model.collect_snapshot(settings)
    view = QuickSettingsView(Gtk, Gdk, GLib, Pango, settings, snapshot)
    view.present()
    Gtk.main()
    return 0
