"""A small local calendar, agenda and month renderer.

Copper Desktop ships no calendar daemon on purpose: a desktop should be able
to show the month and a list of personal reminders before an online account is
configured, and a calendar that needs a network service is not a useful
fallback.  Events live in a single JSON document under the user's data
directory and are addressed by stable integer ids.

Supported event fields:

``date``      ISO ``YYYY-MM-DD`` (required)
``time``      optional 24-hour ``HH:MM`` (local wall clock)
``title``     short single-line description (required)
``notes``     optional multi-line note, sanitised on display
``repeat``    ``none`` (default), ``daily``, ``weekly``, ``monthly`` or
              ``yearly``
``until``     optional inclusive ISO end date for a repeating event

The month grid is drawn as plain text with wide-character-safe columns, so it
works in the console, kitty, a notification body and the curses panel alike.
"""

from __future__ import annotations

import calendar as _calendar
import datetime as _datetime
import json
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable

from .core import (
    CopperError,
    atomic_write_text,
    display_width,
    ensure_dir,
    pad,
    read_json,
    sanitize_block,
    sanitize_multiline,
    truncate,
    xdg_data_home,
)

CALENDAR_FILE = "calendar.json"
CALENDAR_VERSION = 1
MAX_EVENTS = 2000
MAX_TITLE = 100
MAX_NOTES = 1000
REPEAT_RULES = ("none", "daily", "weekly", "monthly", "yearly")
WEEKDAY_NAMES = ("Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday")
WEEKDAY_SHORT = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")
_DATE_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})$")
_TIME_RE = re.compile(r"^(\d{2}):(\d{2})$")
_MONTH_RE = re.compile(r"^(\d{4})-(\d{1,2})$")
_MONTH_NAMES = (
    "January",
    "February",
    "March",
    "April",
    "May",
    "June",
    "July",
    "August",
    "September",
    "October",
    "November",
    "December",
)


class CalendarError(CopperError):
    """A calendar document or event field failed validation."""


@dataclass(frozen=True)
class Event:
    id: int
    date: _datetime.date
    title: str
    time: str = ""
    notes: str = ""
    repeat: str = "none"
    until: _datetime.date | None = None

    def as_dict(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "id": self.id,
            "date": self.date.isoformat(),
            "title": self.title,
            "time": self.time,
            "notes": self.notes,
            "repeat": self.repeat,
        }
        if self.until is not None:
            payload["until"] = self.until.isoformat()
        return payload

    def occurs_on(self, day: _datetime.date) -> bool:
        if day < self.date:
            return False
        if self.until is not None and day > self.until:
            return False
        if self.repeat == "none":
            return day == self.date
        if self.repeat == "daily":
            return True
        if self.repeat == "weekly":
            return day.weekday() == self.date.weekday()
        if self.repeat == "monthly":
            return day.day == self.date.day
        if self.repeat == "yearly":
            if (day.month, day.day) == (self.date.month, self.date.day):
                return True
            # 29 February behaves as 28 February in non-leap years so a
            # birthday does not vanish for three years at a time.
            if self.date.month == 2 and self.date.day == 29 and day.month == 2 and day.day == 28:
                try:
                    _datetime.date(day.year, 2, 29)
                except ValueError:
                    return True
            return False
        return False

    def sort_key(self, day: _datetime.date | None = None) -> tuple[Any, ...]:
        target = day if day is not None else self.date
        distance = abs((target - self.date).days) if day is not None else 0
        return (distance, self.time or "99:99", self.title.lower(), self.id)

    def display_time(self) -> str:
        return self.time if self.time else "all day"


@dataclass(frozen=True)
class CalendarDocument:
    events: tuple[Event, ...]
    next_id: int
    warnings: tuple[str, ...] = ()

    def as_dict(self) -> dict[str, Any]:
        return {
            "version": CALENDAR_VERSION,
            "next_id": self.next_id,
            "events": [event.as_dict() for event in self.events],
        }


def calendar_path() -> Path:
    override = Path.home()  # only used to keep the linter honest about imports
    del override
    return xdg_data_home() / "copper-desktop" / CALENDAR_FILE


def parse_date(value: str | _datetime.date) -> _datetime.date:
    if isinstance(value, _datetime.date):
        if isinstance(value, _datetime.datetime):
            return value.date()
        return value
    text = str(value).strip()
    match = _DATE_RE.match(text)
    if not match:
        raise CalendarError(f"date must be YYYY-MM-DD (got {value!r})", code="invalid-date")
    try:
        return _datetime.date(int(match.group(1)), int(match.group(2)), int(match.group(3)))
    except ValueError as exc:
        raise CalendarError(f"invalid calendar date {value!r}: {exc}", code="invalid-date") from exc


def parse_time(value: str | None) -> str:
    if value is None:
        return ""
    text = str(value).strip()
    if not text:
        return ""
    match = _TIME_RE.match(text)
    if not match:
        raise CalendarError(f"time must be 24-hour HH:MM (got {value!r})", code="invalid-time")
    hour = int(match.group(1))
    minute = int(match.group(2))
    if hour > 23 or minute > 59:
        raise CalendarError(f"time is out of range: {value!r}", code="invalid-time")
    return f"{hour:02d}:{minute:02d}"


def parse_month(value: str | None, *, today: _datetime.date | None = None) -> tuple[int, int]:
    """Parse ``YYYY-MM`` (or empty for the current month) into ``(year, month)``."""

    now = today or _datetime.date.today()
    if value is None or not str(value).strip():
        return now.year, now.month
    text = str(value).strip()
    match = _MONTH_RE.match(text)
    if not match:
        raise CalendarError(f"month must be YYYY-MM (got {value!r})", code="invalid-month")
    year = int(match.group(1))
    month = int(match.group(2))
    if year < 1970 or year > 9999 or month < 1 or month > 12:
        raise CalendarError(f"month is out of range: {value!r}", code="invalid-month")
    return year, month


def shift_month(year: int, month: int, delta: int) -> tuple[int, int]:
    absolute = (year * 12 + (month - 1)) + int(delta)
    if absolute < 0:
        raise CalendarError("month moved before year zero", code="invalid-month")
    return absolute // 12, absolute % 12 + 1


def _validate_event_fields(
    *,
    title: str,
    date: str | _datetime.date,
    time: str | None,
    notes: str,
    repeat: str,
    until: str | _datetime.date | None,
) -> tuple[str, _datetime.date, str, str, str, _datetime.date | None]:
    if not isinstance(title, str):
        raise CalendarError("event title must be text", code="invalid-title")
    clean_title = sanitize_multiline(title, limit=MAX_TITLE)
    if not clean_title:
        raise CalendarError("event title cannot be empty", code="invalid-title")
    if any(ord(ch) < 32 for ch in title):
        # Newlines and tabs are not single-line title material.
        raise CalendarError("event title must be a single line", code="invalid-title")
    day = parse_date(date)
    parsed_time = parse_time(time)
    if notes is None:
        notes = ""
    if not isinstance(notes, str):
        raise CalendarError("event notes must be text", code="invalid-notes")
    if any(ord(ch) < 32 and ch not in "\n\t" for ch in notes):
        raise CalendarError("event notes contain control characters", code="invalid-notes")
    clean_notes = notes.replace("\r\n", "\n").replace("\r", "\n").strip()
    if len(clean_notes) > MAX_NOTES:
        raise CalendarError(f"event notes exceed {MAX_NOTES} characters", code="notes-too-long")
    rule = (repeat or "none").strip().lower()
    if rule not in REPEAT_RULES:
        raise CalendarError(
            f"repeat must be one of: {', '.join(REPEAT_RULES)}",
            code="invalid-repeat",
        )
    parsed_until: _datetime.date | None = None
    if until is not None and str(until).strip():
        parsed_until = parse_date(until)
        if parsed_until < day:
            raise CalendarError("repeat end date is before the event's first date", code="invalid-until")
        if rule == "none":
            raise CalendarError("an end date is only meaningful for repeating events", code="invalid-until")
    if rule != "none" and parsed_until is None:
        # Open-ended repeat is allowed; it simply never expires.
        parsed_until = None
    return clean_title, day, parsed_time, clean_notes, rule, parsed_until


def _event_from_raw(raw: Any, fallback_id: int) -> tuple[Event | None, str | None]:
    if not isinstance(raw, dict):
        return None, "calendar entry is not an object"
    raw_id = raw.get("id", fallback_id)
    if isinstance(raw_id, bool) or not isinstance(raw_id, int) or raw_id <= 0:
        return None, f"calendar entry has an invalid id {raw_id!r}"
    try:
        title, day, parsed_time, notes, rule, until = _validate_event_fields(
            title=raw.get("title", ""),
            date=raw.get("date", ""),
            time=raw.get("time", ""),
            notes=raw.get("notes", ""),
            repeat=raw.get("repeat", "none"),
            until=raw.get("until"),
        )
    except CalendarError as exc:
        return None, f"calendar entry {raw_id}: {exc.message}"
    return Event(raw_id, day, title, parsed_time, notes, rule, until), None


def load_calendar() -> CalendarDocument:
    raw = read_json(calendar_path(), default=None)
    if raw is None:
        return CalendarDocument((), 1)
    if isinstance(raw, list):
        payload: dict[str, Any] = {"events": raw}
    elif isinstance(raw, dict):
        payload = raw
    else:
        return CalendarDocument((), 1, ("calendar.json is not an object; ignoring it",))
    raw_events = payload.get("events", [])
    if not isinstance(raw_events, list):
        return CalendarDocument((), 1, ("calendar.json events is not a list; ignoring it",))
    events: list[Event] = []
    warnings: list[str] = []
    seen_ids: set[int] = set()
    next_id = payload.get("next_id", 1)
    if isinstance(next_id, bool) or not isinstance(next_id, int) or next_id < 1:
        next_id = 1
    for index, raw_event in enumerate(raw_events[:MAX_EVENTS]):
        event, warning = _event_from_raw(raw_event, index + 1)
        if warning:
            warnings.append(warning)
        if event is None:
            continue
        if event.id in seen_ids:
            warnings.append(f"calendar entry {event.id}: duplicate id skipped")
            continue
        seen_ids.add(event.id)
        events.append(event)
        next_id = max(next_id, event.id + 1)
    events.sort(key=lambda item: (item.date, item.time or "99:99", item.title.lower(), item.id))
    return CalendarDocument(tuple(events), next_id, tuple(warnings[:20]))


def save_calendar(document: CalendarDocument) -> Path:
    path = calendar_path()
    ensure_dir(path.parent, 0o700)
    text = json.dumps(document.as_dict(), indent=2, ensure_ascii=False, sort_keys=True) + "\n"
    atomic_write_text(path, text, mode=0o600)
    return path


def add_event(
    *,
    title: str,
    date: str | _datetime.date,
    time: str | None = "",
    notes: str = "",
    repeat: str = "none",
    until: str | _datetime.date | None = None,
    document: CalendarDocument | None = None,
    save: bool = True,
) -> tuple[Event, CalendarDocument]:
    doc = document if document is not None else load_calendar()
    if len(doc.events) >= MAX_EVENTS:
        raise CalendarError(f"calendar is limited to {MAX_EVENTS} events", code="calendar-full")
    clean_title, day, parsed_time, clean_notes, rule, parsed_until = _validate_event_fields(
        title=title,
        date=date,
        time=time,
        notes=notes,
        repeat=repeat,
        until=until,
    )
    event = Event(
        id=doc.next_id,
        date=day,
        title=clean_title,
        time=parsed_time,
        notes=clean_notes,
        repeat=rule,
        until=parsed_until,
    )
    events = sorted(
        (*doc.events, event),
        key=lambda item: (item.date, item.time or "99:99", item.title.lower(), item.id),
    )
    updated = CalendarDocument(tuple(events), doc.next_id + 1, doc.warnings)
    if save:
        save_calendar(updated)
    return event, updated


def remove_event(event_id: int, *, document: CalendarDocument | None = None) -> tuple[Event, CalendarDocument]:
    doc = document if document is not None else load_calendar()
    if isinstance(event_id, bool) or not isinstance(event_id, int) or event_id <= 0:
        raise CalendarError("event id must be a positive integer", code="invalid-id")
    match = next((event for event in doc.events if event.id == event_id), None)
    if match is None:
        raise CalendarError(f"no calendar event has id {event_id}", code="event-not-found")
    remaining = tuple(event for event in doc.events if event.id != event_id)
    # next_id is deliberately not reused, so a stale id can never delete a
    # newer event that happened to be created after a deletion.
    updated = CalendarDocument(remaining, doc.next_id, doc.warnings)
    save_calendar(updated)
    return match, updated


def events_on(day: _datetime.date, document: CalendarDocument | None = None) -> list[Event]:
    doc = document if document is not None else load_calendar()
    found = [event for event in doc.events if event.occurs_on(day)]
    found.sort(key=lambda item: (item.time or "99:99", item.title.lower(), item.id))
    return found


def events_in_range(start: _datetime.date, end: _datetime.date, document: CalendarDocument | None = None) -> list[tuple[_datetime.date, Event]]:
    """Return ``(occurrence_date, event)`` pairs between start and end inclusive."""

    if end < start:
        return []
    doc = document if document is not None else load_calendar()
    span = (end - start).days + 1
    if span > 3700:
        raise CalendarError("date range is too large to expand (max 3700 days)", code="range-too-large")
    occurrences: list[tuple[_datetime.date, Event]] = []
    for offset in range(span):
        day = start + _datetime.timedelta(days=offset)
        for event in events_on(day, doc):
            occurrences.append((day, event))
    return occurrences


def upcoming_events(
    days: int = 14,
    *,
    now: _datetime.datetime | None = None,
    document: CalendarDocument | None = None,
    include_overdue_today: bool = True,
) -> list[tuple[_datetime.date, Event]]:
    """List occurrences from today through ``days`` ahead."""

    span = max(0, min(int(days), 366))
    current = now or _datetime.datetime.now()
    today = current.date()
    occurrences = events_in_range(today, today + _datetime.timedelta(days=span), document)
    if include_overdue_today:
        return occurrences
    cutoff = current.strftime("%H:%M")
    return [
        (day, event)
        for day, event in occurrences
        if day > today or not event.time or event.time >= cutoff
    ]


def search_events(query: str, *, document: CalendarDocument | None = None) -> list[Event]:
    needle = query.strip().casefold()
    if not needle:
        return []
    doc = document if document is not None else load_calendar()
    return [
        event
        for event in doc.events
        if needle in event.title.casefold() or needle in event.notes.casefold()
    ]


def format_event_line(event: Event, *, day: _datetime.date | None = None, width: int = 0) -> str:
    when = f"{day.isoformat()} " if day is not None else f"{event.date.isoformat()} "
    time_part = event.time or "     "
    repeat = f" [repeat:{event.repeat}]" if event.repeat != "none" else ""
    line = f"#{event.id:<4} {when}{time_part}  {event.title}{repeat}"
    if width > 0:
        return truncate(line, width)
    return line


def format_agenda(day: _datetime.date, document: CalendarDocument | None = None) -> str:
    doc = document if document is not None else load_calendar()
    items = events_on(day, doc)
    heading = f"{WEEKDAY_NAMES[day.weekday()]} {day.strftime('%d %B %Y')}"
    if not items:
        return f"{heading}\n  No events."
    lines = [heading]
    for event in items:
        lines.append(f"  {event.time or 'all day':>7}  #{event.id}  {event.title}")
        if event.notes:
            for note_line in event.notes.splitlines()[:6]:
                lines.append(f"           {note_line}")
    return "\n".join(lines)


def format_upcoming(
    days: int = 14,
    *,
    now: _datetime.datetime | None = None,
    document: CalendarDocument | None = None,
) -> str:
    doc = document if document is not None else load_calendar()
    occurrences = upcoming_events(days, now=now, document=doc)
    if not occurrences:
        return f"No events in the next {int(days)} day(s)."
    lines: list[str] = []
    current_day: _datetime.date | None = None
    for day, event in occurrences:
        if day != current_day:
            if lines:
                lines.append("")
            label = f"{WEEKDAY_SHORT[day.weekday()]} {day.strftime('%Y-%m-%d')}"
            today = (now or _datetime.datetime.now()).date()
            if day == today:
                label += " (today)"
            elif day == today + _datetime.timedelta(days=1):
                label += " (tomorrow)"
            lines.append(label)
            current_day = day
        lines.append(f"  {event.time or 'all day':>7}  #{event.id:<4} {event.title}")
    return "\n".join(lines)


def _event_dates_in_month(year: int, month: int, document: CalendarDocument) -> dict[int, list[Event]]:
    days_in_month = _calendar.monthrange(year, month)[1]
    by_day: dict[int, list[Event]] = {}
    for day_number in range(1, days_in_month + 1):
        day = _datetime.date(year, month, day_number)
        matches = events_on(day, document)
        if matches:
            by_day[day_number] = matches
    return by_day


def render_month(
    year: int,
    month: int,
    *,
    document: CalendarDocument | None = None,
    today: _datetime.date | None = None,
    week_start: int = 0,
    cell_width: int = 4,
    show_week_numbers: bool = True,
    marker: str = "*",
) -> str:
    """Render a month grid with event markers under the date numbers.

    ``week_start`` is 0 for Monday (ISO) or 6 for Sunday.  Each day cell is
    ``cell_width`` columns; a marker appears beneath a day that has events.
    """

    if not 1 <= int(month) <= 12:
        raise CalendarError(f"month must be 1..12 (got {month!r})", code="invalid-month")
    if int(week_start) not in (0, 6):
        raise CalendarError("week_start must be 0 (Monday) or 6 (Sunday)", code="invalid-week-start")
    width = max(3, min(6, int(cell_width)))
    doc = document if document is not None else load_calendar()
    current = today or _datetime.date.today()
    by_day = _event_dates_in_month(int(year), int(month), doc)

    order = [(int(week_start) + offset) % 7 for offset in range(7)]
    title = f"{_MONTH_NAMES[int(month) - 1]} {int(year)}"
    prefix_width = 4 if show_week_numbers else 0
    total_width = prefix_width + 7 * (width + 1) - 1
    lines: list[str] = []
    lines.append(pad(title, total_width, "center").rstrip())
    header = (" " * prefix_width) + " ".join(
        pad(WEEKDAY_SHORT[index][: max(2, width - 1)], width, "center") for index in order
    )
    lines.append(header.rstrip())

    first_weekday, days_in_month = _calendar.monthrange(int(year), int(month))
    # Offset of the first day within the displayed week order.
    first_column = (first_weekday - int(week_start)) % 7
    cells: list[tuple[int | None, int | None]] = []
    cells.extend([(None, None)] * first_column)
    for day_number in range(1, days_in_month + 1):
        cells.append((int(year), day_number))
    while len(cells) % 7:
        cells.append((None, None))

    for week_index in range(0, len(cells), 7):
        week_cells = cells[week_index : week_index + 7]
        first_real = next((cell[1] for cell in week_cells if cell[1] is not None), None)
        if first_real is None:
            continue
        week_date = _datetime.date(int(year), int(month), first_real)
        iso_week = week_date.isocalendar().week
        row_numbers: list[str] = []
        row_markers: list[str] = []
        for _, day_number in week_cells:
            if day_number is None:
                row_numbers.append(" " * width)
                row_markers.append(" " * width)
                continue
            day_date = _datetime.date(int(year), int(month), day_number)
            label = str(day_number)
            if day_date == current:
                label = f"{day_number}{marker}"
            row_numbers.append(pad(label, width, "right" if width >= 4 else "center"))
            row_markers.append(pad(marker if day_number in by_day else "", width, "center"))
        prefix = f"{iso_week:>2}  " if show_week_numbers else ""
        number_row = (prefix + " ".join(row_numbers)).rstrip()
        lines.append(number_row)
        if any(item.strip() for item in row_markers):
            marker_row = (prefix + " ".join(row_markers)).rstrip()
            lines.append(marker_row)
    return "\n".join(lines)


def format_event_details(event: Event) -> str:
    lines = [
        f"Event #{event.id}: {event.title}",
        f"  Date: {event.date.isoformat()}" + (f" at {event.time}" if event.time else " (all day)"),
        f"  Repeat: {event.repeat}" + (f" until {event.until.isoformat()}" if event.until else ""),
    ]
    if event.notes:
        lines.append("  Notes:")
        for note_line in event.notes.splitlines():
            lines.append(f"    {note_line}")
    return "\n".join(lines)


def format_month_summary(year: int, month: int, document: CalendarDocument | None = None) -> str:
    """One line per day in the month that has at least one event."""

    doc = document if document is not None else load_calendar()
    by_day = _event_dates_in_month(year, month, doc)
    if not by_day:
        return f"{_MONTH_NAMES[month - 1]} {year}: no events."
    lines = [f"{_MONTH_NAMES[month - 1]} {year}:"]
    for day_number in sorted(by_day):
        titles = ", ".join(event.title for event in by_day[day_number])
        lines.append(f"  {day_number:>2}: {titles}")
    return "\n".join(lines)


def _ics_escape(text: str) -> str:
    return (
        text.replace("\\", "\\\\")
        .replace("\n", "\\n")
        .replace(",", "\\,")
        .replace(";", "\\;")
    )


def _ics_unescape(text: str) -> str:
    return (
        text.replace("\\n", "\n")
        .replace("\\N", "\n")
        .replace("\\,", ",")
        .replace("\\;", ";")
        .replace("\\\\", "\\")
    )


def export_ics(document: CalendarDocument | None = None, *, calendar_name: str = "Copper Desktop") -> str:
    """Export events as a small RFC 5545-compatible VCALENDAR document."""

    doc = document if document is not None else load_calendar()
    lines = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//Copper Linux//Copper Desktop Calendar//EN",
        "CALSCALE:GREGORIAN",
        f"X-WR-CALNAME:{_ics_escape(sanitize_multiline(calendar_name, limit=60))}",
    ]
    for event in doc.events:
        lines.append("BEGIN:VEVENT")
        lines.append(f"UID:copper-{event.id}@localhost")
        lines.append(f"DTSTAMP:{_datetime.datetime.now(_datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ')}")
        start = event.date.strftime("%Y%m%d")
        if event.time:
            lines.append(f"DTSTART:{start}T{event.time.replace(':', '')}00")
        else:
            lines.append(f"DTSTART;VALUE=DATE:{start}")
        if event.repeat == "daily":
            lines.append("RRULE:FREQ=DAILY")
        elif event.repeat == "weekly":
            lines.append("RRULE:FREQ=WEEKLY")
        elif event.repeat == "monthly":
            lines.append("RRULE:FREQ=MONTHLY")
        elif event.repeat == "yearly":
            lines.append("RRULE:FREQ=YEARLY")
        if event.until is not None:
            lines.append(f"X-COPPER-UNTIL:{event.until.strftime('%Y%m%d')}")
        lines.append(f"SUMMARY:{_ics_escape(event.title)}")
        if event.notes:
            lines.append(f"DESCRIPTION:{_ics_escape(event.notes)}")
        lines.append("END:VEVENT")
    lines.append("END:VCALENDAR")
    return "\r\n".join(lines) + "\r\n"


def import_ics(text: str, *, document: CalendarDocument | None = None, save: bool = True) -> dict[str, Any]:
    """Import the basic VEVENT fields Copper exports (and most simple feeds use)."""

    doc = document if document is not None else load_calendar()
    if not isinstance(text, str):
        raise CalendarError("ICS input must be text", code="invalid-ics")
    if len(text.encode("utf-8", "replace")) > 1024 * 1024:
        raise CalendarError("ICS input is larger than 1 MiB", code="ics-too-large")
    # Unfold continuation lines (RFC 5545 section 3.1).
    unfolded: list[str] = []
    for raw_line in text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if raw_line.startswith((" ", "\t")) and unfolded:
            unfolded[-1] += raw_line[1:]
        else:
            unfolded.append(raw_line)
    events: list[Event] = list(doc.events)
    next_id = doc.next_id
    added = 0
    skipped = 0
    current: dict[str, str] | None = None
    for line in unfolded:
        stripped = line.strip()
        upper = stripped.upper()
        if upper == "BEGIN:VEVENT":
            current = {}
            continue
        if upper == "END:VEVENT":
            if current is None:
                continue
            try:
                raw_date = current.get("DTSTART", "")[:8]
                if len(raw_date) < 8 or not raw_date.isdigit():
                    raise CalendarError("VEVENT has no usable DTSTART", code="invalid-ics")
                day = _datetime.date(int(raw_date[0:4]), int(raw_date[4:6]), int(raw_date[6:8]))
                raw_start = current.get("DTSTART", "")
                time_value = ""
                if "T" in raw_start and len(raw_start.split("T", 1)[1]) >= 4:
                    time_value = f"{raw_start.split('T', 1)[1][0:2]}:{raw_start.split('T', 1)[1][2:4]}"
                rule = "none"
                rrule = current.get("RRULE", "").upper()
                for candidate in ("DAILY", "WEEKLY", "MONTHLY", "YEARLY"):
                    if f"FREQ={candidate}" in rrule:
                        rule = candidate.lower()
                        break
                until_value: _datetime.date | None = None
                raw_until = current.get("X-COPPER-UNTIL", "").strip()
                if len(raw_until) >= 8 and raw_until[:8].isdigit():
                    until_value = _datetime.date(
                        int(raw_until[0:4]), int(raw_until[4:6]), int(raw_until[6:8])
                    )
                title = _ics_unescape(current.get("SUMMARY", "")).strip() or "(untitled)"
                notes = _ics_unescape(current.get("DESCRIPTION", ""))
                clean_title, clean_day, clean_time, clean_notes, clean_rule, clean_until = _validate_event_fields(
                    title=title,
                    date=day,
                    time=time_value,
                    notes=notes,
                    repeat=rule,
                    until=until_value,
                )
            except (CalendarError, ValueError):
                skipped += 1
                current = None
                continue
            event = Event(
                next_id,
                clean_day,
                clean_title,
                clean_time,
                clean_notes,
                clean_rule,
                clean_until,
            )
            events.append(event)
            next_id += 1
            added += 1
            current = None
            continue
        if current is not None and ":" in stripped:
            key, value = stripped.split(":", 1)
            key = key.split(";", 1)[0].upper()
            current[key] = value
    events.sort(key=lambda item: (item.date, item.time or "99:99", item.title.lower(), item.id))
    updated = CalendarDocument(tuple(events[:MAX_EVENTS]), next_id, doc.warnings)
    if save:
        save_calendar(updated)
    return {"added": added, "skipped": skipped, "total": len(updated.events), "document": updated}
