#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Writes the icon as SVG: icon.py <app icon file> <menu bar file>"""
import math, sys

RED, YELLOW, GREEN, WHITE = "#FF6B5E", "#F2C14E", "#4CC38A", "#F4F1E8"
START, SWEEP = 135, 270  # degrees, clockwise from the right
ANGLE = 305  # needle

def point(cx, cy, r, a): return cx + r * math.cos(math.radians(a)), cy + r * math.sin(math.radians(a))
def stroke(d, color, w, o=1):
    return f'<path d="{d}" fill="none" stroke="{color}" stroke-opacity="{o}" stroke-width="{w}" stroke-linecap="round"/>'
def ring(cx, cy, r, w, fill, color, track, track_o):
    def arc(f):
        (x0, y0), (x1, y1) = point(cx, cy, r, START), point(cx, cy, r, START + SWEEP * f)
        return f"M{x0:.2f} {y0:.2f}A{r} {r} 0 {int(SWEEP * f > 180)} 1 {x1:.2f} {y1:.2f}"
    return stroke(arc(1), track, w, track_o) + stroke(arc(fill), color, w)
def needle(cx, cy, r, w, color):
    x, y = point(cx, cy, r, ANGLE)
    return stroke(f"M{cx} {cy}L{x:.2f} {y:.2f}", color, w)
def dot(cx, cy, r, color): return f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="{color}"/>'

def app():
    cx, cy = 512, 536
    s = "".join(ring(cx, cy, r, 50, f, c, "#FFFFFF", .13) for r, f, c in ((306, .88, RED), (232, .66, YELLOW), (158, .42, GREEN)))
    s += needle(cx, cy, 96, 32, WHITE) + dot(cx, cy, 42, WHITE)
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><defs><linearGradient id="g" x1="0" y1="0" x2="0" y2="1">'
            '<stop offset="0" stop-color="#3A3F47"/><stop offset="1" stop-color="#1B1E23"/></linearGradient></defs>'
            f'<rect x="100" y="100" width="824" height="824" rx="185" fill="url(#g)"/>{s}</svg>')

def menu_bar():  # one color, tinted by macOS
    s = ring(9, 9.6, 7.4, 1.6, .8, "#000", "#000", .35) + ring(9, 9.6, 4.7, 1.6, .5, "#000", "#000", .35)
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 18 18">'
            + s + needle(9, 9.6, 2.6, 1.2, "#000") + dot(9, 9.6, 1.4, "#000") + "</svg>")

if __name__ == "__main__":
    open(sys.argv[1], "w").write(app())
    open(sys.argv[2], "w").write(menu_bar())
