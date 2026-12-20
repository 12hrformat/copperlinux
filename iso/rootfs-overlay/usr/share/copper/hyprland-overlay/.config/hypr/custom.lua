-- SPDX-License-Identifier: GPL-3.0-only
-- Copper defaults for the ML4W based Hyprland skeleton.
-- This file is loaded by the skeleton's custom.lua hook.
local low_graphics = os.getenv("COPPER_LOW_GRAPHICS") == "1"
local reduce_motion = os.getenv("COPPER_REDUCE_MOTION") == "1"

hl.config({
    general = {
        gaps_in = 5,
        gaps_out = 10,
        border_size = 2,
        col = {
            active_border = { colors = { "rgba(d99a68ff)", "rgba(77a9baff)" }, angle = 90 },
            inactive_border = "rgba(384451ff)",
        },
    },
    decoration = {
        rounding = 10,
        active_opacity = 1.0,
        inactive_opacity = 1.0,
        blur = { enabled = not low_graphics, size = 4, passes = 2 },
    },
    animations = { enabled = not reduce_motion },
})

if not reduce_motion then
    hl.curve("copper_settle", { type = "bezier", points = { {0.16, 1}, {0.3, 1} } })
    hl.animation({ leaf = "windows", enabled = true, speed = 6, bezier = "copper_settle" })
    hl.animation({ leaf = "windowsIn", enabled = true, speed = 6, bezier = "copper_settle" })
    hl.animation({ leaf = "windowsOut", enabled = true, speed = 6, bezier = "copper_settle" })
    hl.animation({ leaf = "workspaces", enabled = true, speed = 5.5, bezier = "copper_settle" })
end
