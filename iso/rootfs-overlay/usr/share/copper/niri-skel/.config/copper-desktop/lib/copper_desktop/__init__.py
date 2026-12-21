"""Copper Desktop: the Niri session's control centre and helper suite.

The package is intentionally Python-standard-library only.  The live image
ships it inside every user's seeded ``~/.config/copper-desktop`` tree so the
desktop works before Ingot has installed anything else.  Nothing in this
package writes outside the user's own XDG directories, and every external
program is run through :func:`copper_desktop.core.run` with an argument list
rather than a shell string.
"""

from __future__ import annotations

from .core import APP_NAME, VERSION, CopperError, CommandResult, run

__all__ = [
    "APP_NAME",
    "VERSION",
    "CopperError",
    "CommandResult",
    "run",
]

__version__ = VERSION
