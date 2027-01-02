"""GTK 3 view for the Copper Veil configuration GUI.

Imported by main.py only after prerequisites pass.  This module never calls
the root CLI directly: every privileged action goes through backend.py, which
uses /usr/bin/pkexec with a fixed argv and a sanitized environment.  All GTK
calls happen on the main thread; worker threads only run backend calls and
hand results back with GLib.idle_add.
"""

import os
import pwd
import threading

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import GLib, Gtk, Pango

import backend
import applications

APP_TITLE = "Copper Veil"
ROWS_DEFAULT = 200
NETWORKS = ("none", "local", "internet")
PERSISTENCES = ("ephemeral", "persistent")
BANNER_OK = "#1b6e20"
BANNER_WARN = "#9a5b00"
BANNER_BAD = "#9a1b1b"
BANNER_IDLE = "#555555"


def _default_user():
    try:
        return pwd.getpwuid(os.getuid()).pw_name
    except Exception:
        return os.environ.get("USER", "")


def _button(label, handler):
    button = Gtk.Button.new_with_label(label)
    button.connect("clicked", lambda _widget: handler())
    return button


def _fill_combo(combo, values, preferred=None, fallback=0):
    combo.remove_all()
    values = list(values)
    for value in values:
        combo.append_text(value)
    if not values:
        combo.set_active(-1)
        return
    if preferred in values:
        combo.set_active(values.index(preferred))
    elif 0 <= fallback < len(values):
        combo.set_active(fallback)
    else:
        combo.set_active(0)


def _set_combo_active(combo, values, value):
    if value in values:
        combo.set_active(values.index(value))


def _make_tree(titles):
    store = Gtk.ListStore(*([str] * len(titles)))
    view = Gtk.TreeView(model=store)
    for index, title in enumerate(titles):
        renderer = Gtk.CellRendererText()
        column = Gtk.TreeViewColumn(title, renderer, text=index)
        column.set_resizable(True)
        view.append_column(column)
    view.get_selection().set_mode(Gtk.SelectionMode.SINGLE)
    return store, view


def _wrap_scroll(child, min_height=130):
    scrolled = Gtk.ScrolledWindow()
    scrolled.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
    scrolled.set_shadow_type(Gtk.ShadowType.IN)
    scrolled.set_min_content_height(min_height)
    scrolled.add(child)
    return scrolled


def _make_text_view(min_height=110):
    view = Gtk.TextView()
    view.set_editable(False)
    view.set_cursor_visible(False)
    view.set_monospace(True)
    view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
    view.set_left_margin(8)
    view.set_right_margin(8)
    view.set_top_margin(6)
    view.set_bottom_margin(6)
    scrolled = Gtk.ScrolledWindow()
    scrolled.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
    scrolled.set_shadow_type(Gtk.ShadowType.IN)
    scrolled.set_min_content_height(min_height)
    scrolled.add(view)
    return view, scrolled


def _wrap_label(text="", selectable=False):
    label = Gtk.Label(label=text)
    label.set_xalign(0.0)
    label.set_line_wrap(True)
    label.set_line_wrap_mode(Pango.WrapMode.WORD_CHAR)
    label.set_max_width_chars(90)
    if selectable:
        label.set_selectable(True)
    return label


def _grid_label(text):
    label = Gtk.Label(label=text)
    label.set_xalign(0.0)
    return label


def _frame(title):
    frame = Gtk.Frame(label=title)
    return frame


class App:
    def __init__(self):
        self.state = None
        self.busy = False
        self.generation = 0
        self.selected_domain = None
        self.selected_domain_id = None
        self.selected_domain_network = None
        self.selected_domain_persistence = None
        self.domain_ids = {}
        self.selected_lease = None
        self.selected_lease_state = None
        self.selected_lease_domain = None

        self.window = Gtk.Window(title=APP_TITLE)
        self.window.set_default_size(1120, 780)
        self.window.set_border_width(8)
        self.window.connect("destroy", self._on_destroy)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self.window.add(root)

        top = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        heading = Gtk.Label()
        heading.set_markup("<b>Copper Veil</b>")
        heading.set_xalign(0.0)
        top.pack_start(heading, True, True, 0)
        self.spinner = Gtk.Spinner()
        top.pack_start(self.spinner, False, False, 0)
        self.refresh_button = _button("Refresh", self.refresh)
        top.pack_end(self.refresh_button, False, False, 0)
        root.pack_start(top, False, False, 0)

        self.notebook = Gtk.Notebook()
        self.notebook.set_scrollable(True)
        root.pack_start(self.notebook, True, True, 0)

        self.notebook.append_page(
            self._build_overview(), Gtk.Label(label="Overview")
        )
        self.notebook.append_page(
            self._build_applications(), Gtk.Label(label="Applications")
        )
        self.notebook.append_page(
            self._build_domains(), Gtk.Label(label="Domains")
        )
        self.notebook.append_page(
            self._build_leases(), Gtk.Label(label="Leases")
        )
        self.notebook.append_page(
            self._build_handoff(), Gtk.Label(label="Handoff")
        )
        self.notebook.append_page(
            self._build_ledger(), Gtk.Label(label="Ledger")
        )
        self.notebook.append_page(
            self._build_help(), Gtk.Label(label="Diagnostics / Help")
        )

        self.status_label = Gtk.Label(label="Starting...")
        self.status_label.set_xalign(0.0)
        self.status_label.set_line_wrap(True)
        self.status_label.set_selectable(True)
        root.pack_start(self.status_label, False, False, 0)

        self._sync_buttons()

    # ------------------------------------------------------------ small helpers

    def _set_banner(self, text, color):
        markup = '<span foreground="%s" weight="bold">%s</span>' % (
            color,
            GLib.markup_escape_text(text),
        )
        self.banner_label.set_markup(markup)

    def _set_message(self, text):
        self.status_label.set_text(text)

    def _set_text_view(self, view, text):
        view.get_buffer().set_text(text)

    def _on_destroy(self, _widget):
        Gtk.main_quit()

    # --------------------------------------------------------------- tab builds

    def _build_overview(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        box.set_border_width(12)

        self.banner_label = _wrap_label(selectable=True)
        self.banner_label.set_max_width_chars(100)
        self._set_banner(
            "NOT LOADED: click Refresh to validate Copper Veil state.",
            BANNER_IDLE,
        )
        box.pack_start(self.banner_label, False, False, 0)

        frame = _frame("Validated snapshot")
        frame.set_border_width(0)
        grid = Gtk.Grid()
        grid.set_border_width(10)
        grid.set_column_spacing(18)
        grid.set_row_spacing(6)
        rows = (
            ("state_dir", "State directory"),
            ("run_dir", "Runtime directory"),
            ("workspace", "Workspace root"),
            ("lib", "Helper library"),
            ("domains", "Domains"),
            ("leases", "Leases"),
            ("ledger_bytes", "Ledger bytes"),
            ("ledger_events", "Ledger events"),
            ("ledger_pending", "Pending journal"),
            ("landlock", "Landlock"),
        )
        self.overview_values = {}
        for index, (key, title) in enumerate(rows):
            grid.attach(_grid_label(title + ":"), 0, index, 1, 1)
            value = Gtk.Label(label="-")
            value.set_xalign(0.0)
            value.set_selectable(True)
            grid.attach(value, 1, index, 1, 1)
            self.overview_values[key] = value
        frame.add(grid)
        box.pack_start(frame, False, False, 0)

        note = _wrap_label(
            "Values come from copper-veil snapshot, which validates domain "
            "policies, lease records, gate files, and ledger rows before "
            "reporting. A degraded Landlock state is shown as degraded, and "
            "session launches that require the exec helper are refused."
        )
        box.pack_start(note, False, False, 0)
        return box

    def _build_applications(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        box.set_border_width(12)
        intro = _wrap_label(
            "Discover installed desktop applications and inspect a selected "
            "ELF binary, AppImage or script. Discovery is read-only: this "
            "screen never executes an application or weakens the current "
            "Veil isolation policy. Launching is intentionally unavailable "
            "until secure staging and the Wayland session bridge are ready."
        )
        box.pack_start(intro, False, False, 0)
        actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self.app_scan_button = _button(
            "Scan installed applications", self._on_scan_apps
        )
        self.app_inspect_button = _button(
            "Inspect executable...", self._on_inspect_app
        )
        actions.pack_start(self.app_scan_button, False, False, 0)
        actions.pack_start(self.app_inspect_button, False, False, 0)
        box.pack_start(actions, False, False, 0)
        self.app_store, self.app_view = _make_tree(
            ("Application", "Type", "Executable", "Desktop entry")
        )
        self.app_view.get_selection().connect("changed", self._on_app_selected)
        box.pack_start(_wrap_scroll(self.app_view, 260), True, True, 0)
        self.app_detail = _wrap_label("No application selected.", selectable=True)
        detail_frame = _frame("Selection details")
        detail_frame.add(self.app_detail)
        box.pack_start(detail_frame, False, False, 0)
        self.app_status = _wrap_label(
            "Application discovery has not run.", selectable=True
        )
        box.pack_start(self.app_status, False, False, 0)
        return box

    def _on_app_selected(self, selection):
        model, treeiter = selection.get_selected()
        if treeiter is None:
            self.app_detail.set_text("No application selected.")
            return
        name, kind, executable, source = model[treeiter]
        self.app_detail.set_text(
            "Name: %s\nType: %s\nExecutable: %s\nDesktop entry: %s\n"
            "Inspection only; this application has not been executed."
            % (name, kind, executable, source or "not applicable")
        )

    def _on_scan_apps(self):
        self.app_store.clear()
        try:
            found = applications.discover_desktop_entries()
        except applications.ApplicationError as exc:
            self.app_status.set_text("Discovery failed: %s" % exc)
            return
        for app in found:
            self.app_store.append([app.name, app.kind, app.path, app.source])
        self.app_status.set_text(
            "Found %d visible application(s). No application was started." % len(found)
        )

    def _on_inspect_app(self):
        dialog = Gtk.FileChooserDialog(
            title="Inspect an application",
            parent=self.window,
            action=Gtk.FileChooserAction.OPEN,
        )
        dialog.add_buttons(
            "Cancel", Gtk.ResponseType.CANCEL,
            "Inspect", Gtk.ResponseType.OK,
        )
        response = dialog.run()
        path = dialog.get_filename() if response == Gtk.ResponseType.OK else None
        dialog.destroy()
        if not path:
            return
        try:
            app = applications.inspect_executable(path)
        except applications.ApplicationError as exc:
            self.app_detail.set_text("Rejected: %s" % exc)
            self.app_status.set_text("Inspection rejected the selected file.")
            return
        self.app_store.append([app.name, app.kind, app.path, app.source])
        self.app_detail.set_text(
            "Name: %s\nType: %s\nPath: %s\nArguments: %r\n"
            "Inspection only; this file has not been executed." %
            (app.name, app.kind, app.path, app.argv)
        )
        self.app_status.set_text("Application metadata validated successfully.")

    def _build_domains(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_border_width(12)

        create_frame = _frame("Create domain")
        create_grid = Gtk.Grid()
        create_grid.set_border_width(10)
        create_grid.set_column_spacing(8)
        create_grid.set_row_spacing(6)
        self.domain_name_entry = Gtk.Entry()
        self.domain_name_entry.set_placeholder_text("lowercase name, e.g. work")
        self.domain_name_entry.set_max_length(32)
        self.domain_name_entry.set_hexpand(True)
        self.domain_owner_entry = Gtk.Entry()
        self.domain_owner_entry.set_text(_default_user())
        self.domain_owner_entry.set_max_length(32)
        self.domain_network_combo = Gtk.ComboBoxText()
        for item in NETWORKS:
            self.domain_network_combo.append_text(item)
        self.domain_network_combo.set_active(0)
        self.domain_persistence_combo = Gtk.ComboBoxText()
        for item in PERSISTENCES:
            self.domain_persistence_combo.append_text(item)
        self.domain_persistence_combo.set_active(0)
        self.domain_create_button = _button(
            "Create domain", self._on_create_domain
        )
        create_grid.attach(_grid_label("Name:"), 0, 0, 1, 1)
        create_grid.attach(self.domain_name_entry, 1, 0, 3, 1)
        create_grid.attach(_grid_label("Owner:"), 0, 1, 1, 1)
        create_grid.attach(self.domain_owner_entry, 1, 1, 3, 1)
        create_grid.attach(_grid_label("Network:"), 0, 2, 1, 1)
        create_grid.attach(self.domain_network_combo, 1, 2, 1, 1)
        create_grid.attach(_grid_label("Persistence:"), 2, 2, 1, 1)
        create_grid.attach(self.domain_persistence_combo, 3, 2, 1, 1)
        create_grid.attach(self.domain_create_button, 1, 3, 1, 1)
        create_frame.add(create_grid)
        box.pack_start(create_frame, False, False, 0)

        list_frame = _frame("Domains")
        self.domain_store, self.domain_view = _make_tree(
            ("Name", "Owner", "Network", "Persistence", "Root", "Id")
        )
        self.domain_view.get_selection().connect(
            "changed", self._on_domain_selected
        )
        list_holder = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        list_holder.pack_start(
            _wrap_scroll(self.domain_view, 130), True, True, 0
        )
        list_frame.add(list_holder)
        box.pack_start(list_frame, True, True, 0)

        actions_frame = _frame("Selected domain")
        actions = Gtk.Grid()
        actions.set_border_width(10)
        actions.set_column_spacing(8)
        actions.set_row_spacing(6)
        self.domain_selected_label = _wrap_label("No domain selected.")
        actions.attach(self.domain_selected_label, 0, 0, 5, 1)
        self.domain_show_button = _button("Show details", self._on_show_domain)
        actions.attach(self.domain_show_button, 0, 1, 1, 1)
        self.domain_setnet_combo = Gtk.ComboBoxText()
        for item in NETWORKS:
            self.domain_setnet_combo.append_text(item)
        self.domain_setnet_combo.set_active(0)
        actions.attach(self.domain_setnet_combo, 1, 1, 1, 1)
        self.domain_setnet_button = _button(
            "Apply network", self._on_set_domain_network
        )
        actions.attach(self.domain_setnet_button, 2, 1, 1, 1)
        self.domain_confirm_entry = Gtk.Entry()
        self.domain_confirm_entry.set_placeholder_text(
            "Type the selected domain name to confirm destroy or vanish"
        )
        self.domain_confirm_entry.set_hexpand(True)
        self.domain_confirm_entry.connect(
            "changed", lambda _widget: self._sync_buttons()
        )
        actions.attach(self.domain_confirm_entry, 0, 2, 5, 1)
        self.domain_destroy_button = _button(
            "Destroy domain", self._on_destroy_domain
        )
        actions.attach(self.domain_destroy_button, 0, 3, 1, 1)
        self.domain_vanish_button = _button(
            "Vanish ephemeral domain", self._on_vanish_domain
        )
        actions.attach(self.domain_vanish_button, 1, 3, 2, 1)
        self.domain_result = _wrap_label(selectable=True)
        actions.attach(self.domain_result, 0, 4, 5, 1)
        self.domain_detail, domain_scroll = _make_text_view(100)
        actions.attach(domain_scroll, 0, 5, 5, 1)
        actions_frame.add(actions)
        box.pack_start(actions_frame, False, False, 0)
        return box

    def _build_leases(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_border_width(12)

        grant_frame = _frame("Grant Privacy Lease")
        grant_grid = Gtk.Grid()
        grant_grid.set_border_width(10)
        grant_grid.set_column_spacing(8)
        grant_grid.set_row_spacing(6)
        self.lease_domain_combo = Gtk.ComboBoxText()
        self.lease_purpose_entry = Gtk.Entry()
        self.lease_purpose_entry.set_placeholder_text(
            "purpose, 1..256 printable ASCII characters"
        )
        self.lease_purpose_entry.set_max_length(256)
        self.lease_purpose_entry.set_hexpand(True)
        self.lease_duration_entry = Gtk.Entry()
        self.lease_duration_entry.set_text("10m")
        self.lease_duration_entry.set_width_chars(8)
        self.lease_reusable_check = Gtk.CheckButton.new_with_label("Reusable")
        self.lease_grant_button = _button("Grant lease", self._on_grant_lease)
        grant_grid.attach(_grid_label("Domain:"), 0, 0, 1, 1)
        grant_grid.attach(self.lease_domain_combo, 1, 0, 1, 1)
        grant_grid.attach(_grid_label("Purpose:"), 2, 0, 1, 1)
        grant_grid.attach(self.lease_purpose_entry, 3, 0, 1, 1)
        grant_grid.attach(_grid_label("Duration:"), 0, 1, 1, 1)
        grant_grid.attach(self.lease_duration_entry, 1, 1, 1, 1)
        grant_grid.attach(self.lease_reusable_check, 2, 1, 1, 1)
        grant_grid.attach(self.lease_grant_button, 3, 1, 1, 1)
        grant_frame.add(grant_grid)
        box.pack_start(grant_frame, False, False, 0)

        list_frame = _frame("Privacy Leases")
        self.lease_store, self.lease_view = _make_tree(
            (
                "Id",
                "Domain",
                "State",
                "Network",
                "Persistence",
                "Owner",
                "Reusable",
                "Expires",
            )
        )
        self.lease_view.get_selection().connect(
            "changed", self._on_lease_selected
        )
        self.lease_view.set_headers_clickable(False)
        list_frame.add(_wrap_scroll(self.lease_view, 140))
        box.pack_start(list_frame, True, True, 0)

        actions_frame = _frame("Selected lease")
        actions = Gtk.Grid()
        actions.set_border_width(10)
        actions.set_column_spacing(8)
        actions.set_row_spacing(6)
        self.lease_selected_label = _wrap_label("No lease selected.")
        actions.attach(self.lease_selected_label, 0, 0, 4, 1)
        self.lease_show_button = _button(
            "Show details", self._on_show_lease
        )
        actions.attach(self.lease_show_button, 0, 1, 1, 1)
        self.lease_revoke_button = _button(
            "Revoke lease", self._on_revoke_lease
        )
        actions.attach(self.lease_revoke_button, 1, 1, 1, 1)
        self.lease_hint_label = _wrap_label(
            "Select an issued lease to see the terminal command hint."
        )
        actions.attach(self.lease_hint_label, 0, 2, 4, 1)
        self.lease_run_entry = Gtk.Entry()
        self.lease_run_entry.set_editable(False)
        self.lease_run_entry.set_can_focus(True)
        self.lease_run_entry.set_hexpand(True)
        actions.attach(self.lease_run_entry, 0, 3, 4, 1)
        self.lease_result = _wrap_label(selectable=True)
        actions.attach(self.lease_result, 0, 4, 4, 1)
        self.lease_detail, lease_scroll = _make_text_view(130)
        actions.attach(lease_scroll, 0, 5, 4, 1)
        actions_frame.add(actions)
        box.pack_start(actions_frame, False, False, 0)
        return box

    def _build_handoff(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_border_width(12)

        warning = _wrap_label(
            "Handoff copies one regular file from the source domain's "
            "outbox/<name> into the destination domain's inbox/<name> as raw "
            "bytes. Copper Veil does not sanitize content, does not clean "
            "metadata, and never extracts archives. Only files up to 256 MiB "
            "are accepted. The destination owner can open anything you hand "
            "off, so only copy files from a domain you trust."
        )
        warning.set_max_width_chars(100)
        box.pack_start(warning, False, False, 0)

        frame = _frame("Copy one file")
        grid = Gtk.Grid()
        grid.set_border_width(10)
        grid.set_column_spacing(8)
        grid.set_row_spacing(6)
        self.handoff_from_combo = Gtk.ComboBoxText()
        self.handoff_to_combo = Gtk.ComboBoxText()
        self.handoff_name_entry = Gtk.Entry()
        self.handoff_name_entry.set_placeholder_text("file name in outbox/ and inbox/")
        self.handoff_name_entry.set_max_length(128)
        self.handoff_name_entry.set_hexpand(True)
        self.handoff_confirm = Gtk.CheckButton.new_with_label(
            "I understand handoff copies raw, unsanitized bytes"
        )
        self.handoff_confirm.connect(
            "toggled", lambda _widget: self._sync_buttons()
        )
        self.handoff_copy_button = _button("Copy file", self._on_handoff_copy)
        grid.attach(_grid_label("From domain:"), 0, 0, 1, 1)
        grid.attach(self.handoff_from_combo, 1, 0, 1, 1)
        grid.attach(_grid_label("To domain:"), 2, 0, 1, 1)
        grid.attach(self.handoff_to_combo, 3, 0, 1, 1)
        grid.attach(_grid_label("File name:"), 0, 1, 1, 1)
        grid.attach(self.handoff_name_entry, 1, 1, 3, 1)
        grid.attach(self.handoff_confirm, 0, 2, 4, 1)
        grid.attach(self.handoff_copy_button, 1, 3, 1, 1)
        self.handoff_result = _wrap_label(selectable=True)
        grid.attach(self.handoff_result, 0, 4, 4, 1)
        frame.add(grid)
        box.pack_start(frame, False, False, 0)
        return box

    def _build_ledger(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_border_width(12)

        note = _wrap_label(
            "The Privacy Ledger is append-only and rotated as a whole. It "
            "records events, never lease purposes, commands, file contents, "
            "or credentials. Clear removes the active log, every rotation "
            "archive, and pending journal entries after validating all of "
            "them. Reconcile verifies pending entries and appends any missing "
            "audit rows."
        )
        box.pack_start(note, False, False, 0)

        controls = Gtk.Grid()
        controls.set_column_spacing(8)
        controls.set_row_spacing(6)
        controls.attach(_grid_label("Rows shown on refresh:"), 0, 0, 1, 1)
        self.rows_spin = Gtk.SpinButton.new_with_range(1, 100000, 1)
        self.rows_spin.set_numeric(True)
        self.rows_spin.set_value(ROWS_DEFAULT)
        controls.attach(self.rows_spin, 1, 0, 1, 1)
        self.ledger_refresh_button = _button("Refresh rows", self.refresh)
        controls.attach(self.ledger_refresh_button, 2, 0, 1, 1)
        self.ledger_rotate_button = _button(
            "Rotate ledger", self._on_rotate_ledger
        )
        controls.attach(self.ledger_rotate_button, 0, 1, 1, 1)
        self.ledger_clear_entry = Gtk.Entry()
        self.ledger_clear_entry.set_placeholder_text("Type CLEAR to clear the ledger")
        self.ledger_clear_entry.set_hexpand(True)
        self.ledger_clear_entry.connect(
            "changed", lambda _widget: self._sync_buttons()
        )
        controls.attach(self.ledger_clear_entry, 0, 2, 2, 1)
        self.ledger_clear_button = _button(
            "Clear ledger", self._on_clear_ledger
        )
        controls.attach(self.ledger_clear_button, 2, 2, 1, 1)
        self.ledger_reconcile_button = _button(
            "Reconcile pending", self._on_reconcile_ledger
        )
        controls.attach(self.ledger_reconcile_button, 0, 3, 1, 1)
        self.ledger_result = _wrap_label(selectable=True)
        controls.attach(self.ledger_result, 0, 4, 3, 1)
        box.pack_start(controls, False, False, 0)

        self.ledger_store, self.ledger_view = _make_tree(
            (
                "Time",
                "Event",
                "Domain",
                "Lease",
                "Network",
                "Persistence",
                "Name",
                "Size",
                "SHA-256",
                "Result",
                "Detail",
            )
        )
        self.ledger_view.set_headers_clickable(False)
        box.pack_start(_wrap_scroll(self.ledger_view, 180), True, True, 0)
        return box

    def _build_help(self):
        outer = Gtk.ScrolledWindow()
        outer.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        box.set_border_width(12)
        sections = (
            (
                "How this GUI works",
                "This window is an unprivileged GTK 3 front end started by "
                "/usr/bin/copper-veil-ui. Every privileged action runs the "
                "fixed command /usr/bin/pkexec /usr/bin/copper-veil with "
                "validated arguments and asks polkit for administrative "
                "authentication. The GUI never opens a terminal or shell, "
                "never runs a program chosen by the user, and cannot grant "
                "privileges by itself. copper-veil is root-only; there is no "
                "daemon and no setuid helper.",
            ),
            (
                "Desktop shortcuts",
                "Niri: Mod+Alt+V runs /usr/bin/copper-veil-ui (spawn in the "
                "vendored config.kdl).\n"
                "Hyprland: SUPER + ALT + V runs /usr/bin/copper-veil-ui "
                "(hl.dsp.exec_cmd in the session config generated by "
                "starthyprland).\n"
                "Application menu: Copper Veil (copper-veil.desktop).",
            ),
            (
                "Terminal commands",
                "sudo /usr/bin/copper-veil help\n"
                "sudo /usr/bin/copper-veil status\n"
                "sudo /usr/bin/copper-veil snapshot 50\n"
                "sudo /usr/bin/copper-veil lease run <uuid> -- <program> [args...]\n"
                "sudo /usr/bin/copper-veil handoff --from <domain> --to <domain> "
                "--name <file> --yes\n\n"
                "Privacy Lease sessions are started only from a root terminal "
                "with lease run; this GUI deliberately exposes no command "
                "entry for that step.",
            ),
            (
                "Self-check",
                "/usr/bin/copper-veil-ui --check prints python, backend, gtk, "
                "display, pkexec, copper_veil and result key=value lines, and "
                "exits 0 only when the GUI prerequisites are present.",
            ),
            (
                "Enforcement and limits",
                "Enforcement is performed by the kernel and PID 1 through "
                "Landlock, namespaces, cgroups, resource limits, and network "
                "filtering configured by the root CLI. The GUI only displays "
                "the validated snapshot and invokes root commands. If "
                "Landlock is unavailable the Overview tab shows DEGRADED and "
                "sessions that need copper-veil-exec refuse to run.",
            ),
        )
        for title, text in sections:
            frame = _frame(title)
            label = _wrap_label(text, selectable=True)
            label.set_max_width_chars(100)
            label.set_margin_top(8)
            label.set_margin_bottom(8)
            label.set_margin_start(8)
            label.set_margin_end(8)
            frame.add(label)
            box.pack_start(frame, False, False, 0)
        outer.add(box)
        return outer

    # ------------------------------------------------------------- state sync

    def _sync_buttons(self):
        idle = not self.busy
        ready = self.state is not None
        can = idle and ready

        self.refresh_button.set_sensitive(idle)
        self.ledger_refresh_button.set_sensitive(idle)
        self.rows_spin.set_sensitive(idle)

        domain = self.selected_domain
        confirm = self.domain_confirm_entry.get_text()
        selected_ok = can and domain is not None
        self.domain_create_button.set_sensitive(can)
        self.domain_show_button.set_sensitive(selected_ok)
        self.domain_setnet_button.set_sensitive(selected_ok)
        self.domain_destroy_button.set_sensitive(
            selected_ok and confirm == domain
        )
        self.domain_vanish_button.set_sensitive(
            selected_ok
            and self.selected_domain_persistence == "ephemeral"
            and confirm == domain
        )

        lease = self.selected_lease
        self.lease_grant_button.set_sensitive(can)
        self.lease_show_button.set_sensitive(can and lease is not None)
        self.lease_revoke_button.set_sensitive(can and lease is not None)

        self.handoff_copy_button.set_sensitive(
            can and self.handoff_confirm.get_active()
        )

        self.ledger_rotate_button.set_sensitive(can)
        self.ledger_reconcile_button.set_sensitive(can)
        self.ledger_clear_button.set_sensitive(
            can and self.ledger_clear_entry.get_text() == "CLEAR"
        )

    def _set_busy(self, busy, message=""):
        self.busy = busy
        if busy:
            self.spinner.start()
        else:
            self.spinner.stop()
        if message:
            self._set_message(message)
        self._sync_buttons()

    # ------------------------------------------------------------ async bridge

    def refresh(self):
        if self.busy:
            return
        count = int(self.rows_spin.get_value())
        self.generation += 1
        gen = self.generation
        self._set_busy(True, "Refreshing validated state...")

        def worker():
            try:
                data = backend.snapshot(count)
                outcome = ("ok", data)
            except backend.VeilError as exc:
                outcome = ("error", exc.kind, exc.message)
            except Exception:
                outcome = ("error", "internal-error", "unexpected error reading state")
            GLib.idle_add(self._finish_refresh, gen, outcome)

        threading.Thread(target=worker, daemon=True).start()

    def _finish_refresh(self, gen, outcome):
        if gen != self.generation:
            return False
        self.spinner.stop()
        self.busy = False
        if outcome[0] == "ok":
            self.state = outcome[1]
            self._apply_state(self.state)
            status = self.state["status"]
            landlock = self.state["landlock"]
            if landlock["degraded"]:
                self._set_message(
                    "State loaded with degraded Landlock; session launches "
                    "that need copper-veil-exec are refused."
                )
            else:
                self._set_message(
                    "State loaded: %d domain(s), %d lease(s), Landlock ABI %s."
                    % (
                        status["domains"],
                        status["leases"],
                        landlock["abi"],
                    )
                )
        else:
            self.state = None
            self._show_unavailable(outcome[1], outcome[2])
            self._set_message(
                "State unavailable: %s: %s" % (outcome[1], outcome[2])
            )
        self._sync_buttons()
        return False

    def run_action(self, label, fn, on_success, target_label, refresh_after=True):
        if self.busy or self.state is None:
            return
        self.generation += 1
        gen = self.generation
        self._set_busy(True, label)

        def worker():
            try:
                result = fn()
                outcome = ("ok", result)
            except backend.VeilError as exc:
                outcome = ("error", exc.kind, exc.message)
            except Exception:
                outcome = ("error", "internal-error", "unexpected GUI error")
            GLib.idle_add(
                self._finish_action,
                gen,
                outcome,
                on_success,
                target_label,
                refresh_after,
            )

        threading.Thread(target=worker, daemon=True).start()

    def _finish_action(self, gen, outcome, on_success, target_label, refresh_after):
        if gen != self.generation:
            return False
        self.spinner.stop()
        self.busy = False
        if outcome[0] == "ok":
            try:
                on_success(outcome[1])
            except Exception:
                target_label.set_text("internal-error: failed to display result")
                self._set_message("internal-error: failed to display result")
                self._sync_buttons()
                return False
            self._set_message("Action completed.")
            if refresh_after:
                self.refresh()
            else:
                self._sync_buttons()
        else:
            text = "%s: %s" % (outcome[1], outcome[2])
            target_label.set_text(text)
            self._set_message(text)
            self._sync_buttons()
        return False

    # -------------------------------------------------------- state rendering

    def _apply_state(self, data):
        status = data["status"]
        landlock = data["landlock"]

        for key in (
            "state_dir",
            "run_dir",
            "workspace",
            "lib",
            "domains",
            "leases",
            "ledger_bytes",
            "ledger_events",
            "ledger_pending",
        ):
            self.overview_values[key].set_text(str(status[key]))

        if landlock["degraded"]:
            self._set_banner(
                "DEGRADED: Landlock is unavailable (scopes=%s). Session "
                "launches that need the exec helper are refused."
                % landlock["scopes"],
                BANNER_WARN,
            )
            self.overview_values["landlock"].set_text(
                "unavailable (scopes=%s)" % landlock["scopes"]
            )
            self.window.set_title(APP_TITLE + " (degraded)")
        else:
            self._set_banner(
                "ACTIVE: snapshot validated; Landlock ABI %s is available "
                "(scopes=%s)." % (landlock["abi"], landlock["scopes"]),
                BANNER_OK,
            )
            self.overview_values["landlock"].set_text(
                "ABI %s (scopes=%s)" % (landlock["abi"], landlock["scopes"])
            )
            self.window.set_title(APP_TITLE)

        self.domain_store.clear()
        names = []
        self.domain_ids = {}
        for row in data["domains"]:
            self.domain_store.append(
                [
                    row["name"],
                    row["owner"],
                    row["network"],
                    row["persistence"],
                    row["root"],
                    row["id"],
                ]
            )
            names.append(row["name"])
            self.domain_ids[row["name"]] = row["id"]
        grant_pref = self.lease_domain_combo.get_active_text()
        from_pref = self.handoff_from_combo.get_active_text()
        to_pref = self.handoff_to_combo.get_active_text()
        _fill_combo(self.lease_domain_combo, names, grant_pref)
        _fill_combo(self.handoff_from_combo, names, from_pref)
        _fill_combo(
            self.handoff_to_combo,
            names,
            to_pref,
            fallback=1 if len(names) > 1 else 0,
        )

        self.lease_store.clear()
        for row in data["leases"]:
            self.lease_store.append(
                [
                    row["id"],
                    row["domain"],
                    row["state"],
                    row["network"],
                    row["persistence"],
                    row["owner"],
                    row["reusable"],
                    row["expires_at"],
                ]
            )

        self.ledger_store.clear()
        for row in data["ledger"]:
            self.ledger_store.append(
                [row[key] for key in backend.LEDGER_KEYS]
            )

        self.selected_domain = None
        self.selected_domain_id = None
        self.selected_domain_network = None
        self.selected_domain_persistence = None
        self.domain_selected_label.set_text("No domain selected.")
        self._set_text_view(self.domain_detail, "")
        self.selected_lease = None
        self.selected_lease_state = None
        self.selected_lease_domain = None
        self.lease_selected_label.set_text("No lease selected.")
        self.lease_hint_label.set_text(
            "Select an issued lease to see the terminal command hint."
        )
        self.lease_run_entry.set_text("")
        self._set_text_view(self.lease_detail, "")

    def _show_unavailable(self, kind, message):
        self._set_banner(
            "UNAVAILABLE: state could not be validated (%s: %s)"
            % (kind, message),
            BANNER_BAD,
        )
        for value in self.overview_values.values():
            value.set_text("-")
        self.window.set_title(APP_TITLE + " (state unavailable)")
        self.domain_store.clear()
        self.lease_store.clear()
        self.ledger_store.clear()
        _fill_combo(self.lease_domain_combo, [])
        _fill_combo(self.handoff_from_combo, [])
        _fill_combo(self.handoff_to_combo, [])
        self.domain_ids = {}
        self.selected_domain = None
        self.selected_domain_id = None
        self.selected_domain_network = None
        self.selected_domain_persistence = None
        self.domain_selected_label.set_text("No domain selected.")
        self._set_text_view(self.domain_detail, "")
        self.selected_lease = None
        self.selected_lease_state = None
        self.selected_lease_domain = None
        self.lease_selected_label.set_text("No lease selected.")
        self.lease_hint_label.set_text(
            "Select an issued lease to see the terminal command hint."
        )
        self.lease_run_entry.set_text("")
        self._set_text_view(self.lease_detail, "")

    # ------------------------------------------------------------- callbacks

    def _on_domain_selected(self, selection):
        model, treeiter = selection.get_selected()
        if treeiter is None:
            self.selected_domain = None
            self.selected_domain_id = None
            self.selected_domain_network = None
            self.selected_domain_persistence = None
            self.domain_selected_label.set_text("No domain selected.")
        else:
            name = model[treeiter][0]
            owner = model[treeiter][1]
            network = model[treeiter][2]
            persistence = model[treeiter][3]
            domain_id = model[treeiter][5]
            self.selected_domain = name
            self.selected_domain_id = domain_id
            self.selected_domain_network = network
            self.selected_domain_persistence = persistence
            self.domain_selected_label.set_text(
                "Selected domain: %s (owner %s, network %s, persistence %s, id %s)"
                % (name, owner, network, persistence, domain_id)
            )
            _set_combo_active(self.domain_setnet_combo, NETWORKS, network)
        self._sync_buttons()

    def _on_lease_selected(self, selection):
        model, treeiter = selection.get_selected()
        if treeiter is None:
            self.selected_lease = None
            self.selected_lease_state = None
            self.selected_lease_domain = None
            self.lease_selected_label.set_text("No lease selected.")
            self.lease_hint_label.set_text(
                "Select an issued lease to see the terminal command hint."
            )
            self.lease_run_entry.set_text("")
        else:
            lease_id = model[treeiter][0]
            domain = model[treeiter][1]
            state = model[treeiter][2]
            self.selected_lease = lease_id
            self.selected_lease_state = state
            self.selected_lease_domain = domain
            self.lease_selected_label.set_text(
                "Selected lease: %s (state %s, domain %s)"
                % (lease_id, state, domain)
            )
            if state == "issued":
                self.lease_hint_label.set_text(
                    "Run in a root terminal (the GUI does not start programs):"
                )
                self.lease_run_entry.set_text(backend.lease_run_hint(lease_id))
            else:
                self.lease_hint_label.set_text(
                    "Lease state is %s; no run hint." % state
                )
                self.lease_run_entry.set_text("")
        self._sync_buttons()

    def _on_create_domain(self):
        name = self.domain_name_entry.get_text()
        owner = self.domain_owner_entry.get_text()
        network = self.domain_network_combo.get_active_text() or ""
        persistence = self.domain_persistence_combo.get_active_text() or ""
        self.run_action(
            "Creating domain...",
            lambda: backend.create_domain(name, owner, network, persistence),
            self._domain_created,
            self.domain_result,
        )

    def _domain_created(self, row):
        self.domain_result.set_text(
            "Created domain name=%s root=%s owner=%s network=%s "
            "persistence=%s id=%s"
            % (
                row["name"],
                row["root"],
                row["owner"],
                row["network"],
                row["persistence"],
                row["id"],
            )
        )
        self.domain_name_entry.set_text("")

    def _on_show_domain(self):
        name = self.selected_domain
        if name is None:
            return
        self.run_action(
            "Reading domain...",
            lambda: backend.show_domain(name),
            self._domain_shown,
            self.domain_result,
            refresh_after=False,
        )

    def _domain_shown(self, values):
        lines = [
            "%s=%s" % (key, values[key])
            for key in (
                "name",
                "root",
                "workspace",
                "owner",
                "network",
                "persistence",
                "live_leases",
                "id",
            )
        ]
        self._set_text_view(self.domain_detail, "\n".join(lines) + "\n")
        self.domain_result.set_text(
            "Loaded details for domain %s." % values["name"]
        )

    def _on_set_domain_network(self):
        name = self.selected_domain
        if name is None:
            return
        domain_id = self.selected_domain_id
        network = self.domain_setnet_combo.get_active_text() or ""
        self.run_action(
            "Updating network policy...",
            lambda: backend.set_network(name, network, domain_id=domain_id),
            self._network_set,
            self.domain_result,
        )

    def _network_set(self, row):
        self.domain_result.set_text(
            "Network policy: name=%s network=%s result=%s"
            % (row["name"], row["network"], row["result"])
        )

    def _on_destroy_domain(self):
        name = self.selected_domain
        if name is None or self.domain_confirm_entry.get_text() != name:
            return
        domain_id = self.selected_domain_id
        self.run_action(
            "Destroying domain...",
            lambda: backend.destroy_domain(name, domain_id=domain_id),
            self._domain_destroyed,
            self.domain_result,
        )

    def _domain_destroyed(self, row):
        self.domain_result.set_text(
            "Destroyed domain name=%s persistence=%s"
            % (row["name"], row["persistence"])
        )
        self.domain_confirm_entry.set_text("")

    def _on_vanish_domain(self):
        name = self.selected_domain
        if name is None or self.domain_confirm_entry.get_text() != name:
            return
        if self.selected_domain_persistence != "ephemeral":
            return
        domain_id = self.selected_domain_id
        self.run_action(
            "Vanishing ephemeral domain...",
            lambda: backend.vanish_domain(name, domain_id=domain_id),
            self._domain_vanished,
            self.domain_result,
        )

    def _domain_vanished(self, row):
        self.domain_result.set_text(
            "Vanished domain name=%s persistence=%s"
            % (row["name"], row["persistence"])
        )
        self.domain_confirm_entry.set_text("")

    def _on_grant_lease(self):
        domain = self.lease_domain_combo.get_active_text() or ""
        purpose = self.lease_purpose_entry.get_text()
        duration = self.lease_duration_entry.get_text()
        reusable = bool(self.lease_reusable_check.get_active())
        domain_id = self.domain_ids.get(domain)
        self.run_action(
            "Granting Privacy Lease...",
            lambda: backend.grant_lease(
                domain, purpose, duration, reusable, domain_id=domain_id
            ),
            self._lease_granted,
            self.lease_result,
        )

    def _lease_granted(self, row):
        self.lease_result.set_text(
            "Granted lease id=%s domain=%s network=%s persistence=%s "
            "owner=%s state=%s expires_at=%s reusable=%s\n"
            "Start it from a root terminal: %s"
            % (
                row["id"],
                row["domain"],
                row["network"],
                row["persistence"],
                row["owner"],
                row["state"],
                row["expires_at"],
                row["reusable"],
                backend.lease_run_hint(row["id"]),
            )
        )
        self.lease_purpose_entry.set_text("")

    def _on_show_lease(self):
        lease_id = self.selected_lease
        if lease_id is None:
            return
        self.run_action(
            "Reading lease...",
            lambda: backend.show_lease(lease_id),
            self._lease_shown,
            self.lease_result,
            refresh_after=False,
        )

    def _lease_shown(self, values):
        text = (
            "\n".join(
                "%s=%s" % (key, values[key])
                for key in backend.LEASE_SHOW_KEYS
            )
            + "\n"
        )
        self._set_text_view(self.lease_detail, text)
        self.lease_result.set_text(
            "Loaded details for lease %s." % values["id"]
        )

    def _on_revoke_lease(self):
        lease_id = self.selected_lease
        if lease_id is None:
            return
        dialog = Gtk.MessageDialog(
            transient_for=self.window,
            modal=True,
            message_type=Gtk.MessageType.QUESTION,
            buttons=Gtk.ButtonsType.NONE,
            text="Revoke lease %s?" % lease_id,
        )
        dialog.format_secondary_text(
            "The lease stops being valid immediately. Any running session "
            "holding this lease is terminated."
        )
        dialog.add_button("Cancel", Gtk.ResponseType.CANCEL)
        dialog.add_button("Revoke lease", Gtk.ResponseType.OK)
        response = dialog.run()
        dialog.destroy()
        if response != Gtk.ResponseType.OK:
            return
        self.run_action(
            "Revoking lease...",
            lambda: backend.revoke_lease(lease_id),
            self._lease_revoked,
            self.lease_result,
        )

    def _lease_revoked(self, row):
        self.lease_result.set_text(
            "Revoked lease id=%s domain=%s state=%s"
            % (row["id"], row["domain"], row["state"])
        )

    def _on_handoff_copy(self):
        if not self.handoff_confirm.get_active():
            return
        source = self.handoff_from_combo.get_active_text() or ""
        destination = self.handoff_to_combo.get_active_text() or ""
        name = self.handoff_name_entry.get_text()
        source_id = self.domain_ids.get(source)
        destination_id = self.domain_ids.get(destination)
        self.run_action(
            "Copying handoff file...",
            lambda: backend.handoff(
                source,
                destination,
                name,
                source_id=source_id,
                destination_id=destination_id,
            ),
            self._handoff_copied,
            self.handoff_result,
        )

    def _handoff_copied(self, row):
        self.handoff_result.set_text(
            "Copied handoff name=%s from=%s to=%s size=%s sha256=%s"
            % (
                row["name"],
                row["from"],
                row["to"],
                row["size"],
                row["sha256"],
            )
        )
        self.handoff_name_entry.set_text("")

    def _on_rotate_ledger(self):
        self.run_action(
            "Rotating ledger...",
            backend.rotate_ledger,
            self._ledger_rotated,
            self.ledger_result,
        )

    def _ledger_rotated(self, result):
        self.ledger_result.set_text(result["message"])

    def _on_reconcile_ledger(self):
        self.run_action(
            "Reconciling pending journal...",
            backend.reconcile_ledger,
            self._ledger_reconciled,
            self.ledger_result,
        )

    def _ledger_reconciled(self, result):
        self.ledger_result.set_text(
            "Reconcile pending=%s committed=%s uncommitted=%s "
            "unverifiable=%s appended=%s duplicate=%s"
            % (
                result["pending"],
                result["committed"],
                result["uncommitted"],
                result["unverifiable"],
                result["appended"],
                result["duplicate"],
            )
        )

    def _on_clear_ledger(self):
        if self.ledger_clear_entry.get_text() != "CLEAR":
            return
        self.run_action(
            "Clearing ledger...",
            backend.clear_ledger,
            self._ledger_cleared,
            self.ledger_result,
        )

    def _ledger_cleared(self, result):
        self.ledger_result.set_text(result["message"])
        self.ledger_clear_entry.set_text("")


def run():
    app = App()
    app.window.show_all()
    app.refresh()
    Gtk.main()
    return 0
