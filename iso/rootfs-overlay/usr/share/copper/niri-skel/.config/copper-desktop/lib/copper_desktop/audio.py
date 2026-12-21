"""Audio status and volume control for PipeWire and PulseAudio.

The image normally runs PipeWire (or PulseAudio when ``/etc/copper.conf``
selects it).  ``wpctl`` is preferred when its default sink answers; ``pactl``
is the fallback.  Both are driven through explicit argv lists.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Any

from .core import CopperError, clamp, have, run

MAX_VOLUME_PERCENT = 150
_WPCTL_VOLUME_RE = re.compile(r"Volume:\s*([0-9]+(?:\.[0-9]+)?)")
_PACTL_PERCENT_RE = re.compile(r"(\d+)%")


@dataclass(frozen=True)
class AudioState:
    backend: str
    available: bool
    volume_percent: int
    muted: bool
    detail: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "backend": self.backend,
            "available": self.available,
            "volume_percent": self.volume_percent,
            "muted": self.muted,
            "detail": self.detail,
        }


def _wpctl_state() -> AudioState | None:
    if not have("wpctl"):
        return None
    result = run(["wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@"], timeout=2.0)
    if not result.ok:
        return None
    match = _WPCTL_VOLUME_RE.search(result.stdout)
    if not match:
        return None
    try:
        volume = float(match.group(1))
    except ValueError:
        return None
    percent = int(round(clamp(volume * 100.0, 0.0, float(MAX_VOLUME_PERCENT))))
    muted = "[MUTED]" in result.stdout.upper()
    return AudioState("wpctl", True, percent, muted)


def _pactl_state() -> AudioState | None:
    if not have("pactl"):
        return None
    volume = run(["pactl", "get-sink-volume", "@DEFAULT_SINK@"], timeout=2.0)
    if not volume.ok:
        return None
    match = _PACTL_PERCENT_RE.search(volume.stdout)
    if not match:
        return None
    percent = int(clamp(int(match.group(1)), 0, MAX_VOLUME_PERCENT))
    mute = run(["pactl", "get-sink-mute", "@DEFAULT_SINK@"], timeout=2.0)
    muted = False
    if mute.ok:
        lowered = mute.stdout.lower()
        muted = "mute: yes" in lowered or lowered.strip().endswith("yes")
    return AudioState("pactl", True, percent, muted)


def audio_state() -> AudioState:
    """Read the default sink through the first backend that answers."""

    state = _wpctl_state()
    if state is not None:
        return state
    state = _pactl_state()
    if state is not None:
        return state
    backend = "wpctl" if have("wpctl") else ("pactl" if have("pactl") else "none")
    if backend == "none":
        detail = "neither wpctl nor pactl is installed"
    else:
        detail = "the audio server did not answer"
    return AudioState(backend, False, 0, False, detail)


def _active_backend() -> str:
    state = audio_state()
    if not state.available:
        detail = state.detail or "the audio server is not available"
        raise CopperError(f"audio is unavailable: {detail}", code="audio-unavailable")
    return state.backend


def _normalize_percent(value: float) -> int:
    return int(round(clamp(float(value), 0.0, float(MAX_VOLUME_PERCENT))))


def set_volume(percent: float, *, notify: bool = False) -> dict[str, Any]:
    """Set sink volume as a percentage, clamped to 0..150."""

    target = _normalize_percent(percent)
    backend = _active_backend()
    if backend == "wpctl":
        result = run(
            ["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", f"{target / 100.0:.3f}"],
            timeout=3.0,
        )
    else:
        result = run(["pactl", "set-sink-volume", "@DEFAULT_SINK@", f"{target}%"], timeout=3.0)
    if not result.ok:
        raise CopperError(f"could not set volume: {result.first_line}", code="audio-failed")
    state = audio_state()
    if notify:
        from .core import notify

        suffix = " (muted)" if state.muted else ""
        notify("Volume", f"{state.volume_percent}%{suffix}", icon="audio-volume-high")
    return {"changed": "volume", "target": target, "state": state.as_dict()}


def change_volume(delta: float, *, notify: bool = False) -> dict[str, Any]:
    state = audio_state()
    if not state.available:
        raise CopperError(
            f"audio is unavailable: {state.detail or 'no server'}",
            code="audio-unavailable",
        )
    target = _normalize_percent(state.volume_percent + delta)
    return set_volume(target, notify=notify)


def volume_up(step: float = 5, *, notify: bool = False) -> dict[str, Any]:
    return change_volume(abs(float(step)), notify=notify)


def volume_down(step: float = 5, *, notify: bool = False) -> dict[str, Any]:
    return change_volume(-abs(float(step)), notify=notify)


def toggle_mute(*, notify: bool = False) -> dict[str, Any]:
    backend = _active_backend()
    if backend == "wpctl":
        result = run(["wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "toggle"], timeout=3.0)
    else:
        result = run(["pactl", "set-sink-mute", "@DEFAULT_SINK@", "toggle"], timeout=3.0)
    if not result.ok:
        raise CopperError(f"could not toggle mute: {result.first_line}", code="audio-failed")
    state = audio_state()
    if notify:
        from .core import notify

        notify("Audio muted" if state.muted else "Audio unmuted", f"Volume {state.volume_percent}%", icon="audio-volume-muted" if state.muted else "audio-volume-high")
    return {"changed": "mute", "state": state.as_dict()}


def set_mute(muted: bool, *, notify: bool = False) -> dict[str, Any]:
    state = audio_state()
    if not state.available:
        raise CopperError(f"audio is unavailable: {state.detail or 'no server'}", code="audio-unavailable")
    if state.muted == bool(muted):
        return {"changed": "none", "state": state.as_dict()}
    return toggle_mute(notify=notify)


def toggle_mic_mute(*, notify: bool = False) -> dict[str, Any]:
    if not have("wpctl"):
        raise CopperError("microphone mute needs wpctl", code="audio-unavailable")
    result = run(["wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "toggle"], timeout=3.0)
    if not result.ok:
        raise CopperError(f"could not toggle the microphone: {result.first_line}", code="audio-failed")
    check = run(["wpctl", "get-volume", "@DEFAULT_AUDIO_SOURCE@"], timeout=2.0)
    muted = check.ok and "[MUTED]" in check.stdout.upper()
    if notify:
        from .core import notify

        notify("Microphone muted" if muted else "Microphone live", icon="microphone-sensitivity-muted" if muted else "audio-input-microphone")
    return {"changed": "mic-mute", "muted": muted}


def audio_summary(*, show_percent: bool = True) -> dict[str, Any]:
    """Return a display-friendly compact summary for Waybar."""

    state = audio_state()
    if not state.available:
        return {
            "text": "audio off",
            "tooltip": state.detail or "Audio server unavailable",
            "class": "unavailable",
            "percentage": 0,
            "state": state.as_dict(),
        }
    if state.muted:
        text = "muted" if not show_percent else f"muted {state.volume_percent}%"
        css_class = "muted"
        glyph = "audio-volume-muted"
    elif state.volume_percent == 0:
        text = "0%" if show_percent else "off"
        css_class = "muted"
        glyph = "audio-volume-muted"
    elif state.volume_percent < 34:
        text = f"{state.volume_percent}%" if show_percent else "low"
        css_class = "low"
        glyph = "audio-volume-low"
    elif state.volume_percent < 67:
        text = f"{state.volume_percent}%" if show_percent else "mid"
        css_class = "medium"
        glyph = "audio-volume-medium"
    else:
        text = f"{state.volume_percent}%" if show_percent else "high"
        css_class = "high"
        glyph = "audio-volume-high"
    tooltip = f"Volume {state.volume_percent}% ({'muted' if state.muted else 'live'})\nBackend: {state.backend}\nScroll to adjust · click to mute"
    return {
        "text": text,
        "tooltip": tooltip,
        "class": css_class,
        "glyph": glyph,
        "percentage": state.volume_percent,
        "state": state.as_dict(),
    }


def format_audio_state(state: AudioState) -> str:
    if not state.available:
        return f"Audio: unavailable ({state.detail or 'no backend'})"
    return f"Audio: {state.volume_percent}%{' muted' if state.muted else ''} via {state.backend}"
