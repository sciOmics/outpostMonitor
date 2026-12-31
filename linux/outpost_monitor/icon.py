# SPDX-License-Identifier: GPL-3.0-or-later
"""Draws the top bar icon: each shown machine's name and its graphs. Mirrors menuBarIcon in MenuBar.swift."""
import io
import math

import cairo

from . import resource
from .monitor import HostMonitor
from .view import GRAPHS, HEAT, STYLES, color, points

HEIGHT, GAP = 18, 5  # the gap is between machines
INK = (1.0, 1.0, 1.0)  # GNOME's top bar is dark in both light and dark style


def rgb(text):
    return tuple(int(text[i:i + 2], 16) / 255 for i in (1, 3, 5))


def rounded(c, x, y, w, h, r):
    r = min(r, w / 2, h / 2)
    c.new_sub_path()
    c.arc(x + w - r, y + r, r, -1.5708, 0)
    c.arc(x + w - r, y + h - r, r, 0, 1.5708)
    c.arc(x + r, y + h - r, r, 1.5708, 3.14159)
    c.arc(x + r, y + r, r, 3.14159, 4.71239)
    c.close_path()


def _font(c, size, bold):
    c.select_font_face("Ubuntu Sans", cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD if bold else cairo.FONT_WEIGHT_NORMAL)
    c.set_font_size(size)


def _text(c, text, x, baseline, size, color, alpha, bold=False):
    _font(c, size, bold)
    c.set_source_rgba(*color, alpha)
    c.move_to(x, baseline)
    c.show_text(text)


class Layout:
    """Where each machine's name and graphs go. Names are beside the graphs, or small and under them."""

    def __init__(self, cells, settings):
        self.style = settings["menuBarStyle"] if settings["menuBarStyle"] in STYLES else "bars"
        # Numbers fill the height, so there is no room for a name under them.
        self.under = settings["menuBarNamePlace"] == "under" and self.style != "numbers"
        self.each = STYLES[self.style][1]
        self.top, self.height = (0, 9.5) if self.under else (2, 14)
        c = cairo.Context(cairo.ImageSurface(cairo.FORMAT_A8, 1, 1))
        self.places, x = [], GAP / 2  # x of the name, x of the first graph
        for name, _, bars, _ in cells:
            _font(c, self.font(bars)[0], True)
            n = math.ceil(c.text_extents(name).x_advance)
            # The last graph's gap is left out: the space between machines is the same for all.
            g = max(0, len(bars) * self.each - (1 if self.style == "bars" else 3))
            width = max(n, g) if self.under else n + (2 + g if g else 0)
            self.places.append((x + (width - n) / 2, x + (width - g) / 2) if self.under else (x, x + n + 2))
            x += width + GAP
        self.width = x - GAP / 2

    def font(self, bars):
        """Size and baseline of a name. Without graphs there is nothing to be under."""
        return (7.5, 16.5) if self.under and bars else (10, 12.5)


def draw(c, cells, at, settings):
    coloring, style, top, height = settings["menuBarColor"], at.style, at.top, at.height
    for (name, live, bars, heat), (name_x, start) in zip(cells, at.places):
        size, baseline = at.font(bars)
        _text(c, name, name_x, baseline, size, rgb(HEAT[heat][1]) if heat else INK, 1 if live else 0.4, bold=True)
        for j, (graph, v, past, text, grade) in enumerate(bars):
            left = start + j * at.each
            paint = INK if coloring == "mono" else rgb(color(graph if coloring == "graph" else grade, settings))
            if style == "bars":
                rounded(c, left, top, 4, height, 1)
                c.set_source_rgba(*INK, 0.28 if live else 0.15)
                c.fill()
                if live:
                    h = max(1, height * v)
                    c.rectangle(left, top + height - h, 4, h)
                    c.set_source_rgb(*paint)
                    c.fill()
            elif style == "lines":
                rounded(c, left, top, 22, height, 2)
                c.set_source_rgba(*INK, 0.12)
                c.fill()
                if len(past) > 1:
                    line = [(left + px, top + py) for px, py in points(past, 1, HostMonitor.recent_length(), 22, height, 0.5)]
                    for p in line:
                        c.line_to(*p)
                    c.set_source_rgb(*paint)
                    c.set_line_width(1)
                    c.stroke_preserve()
                    c.line_to(line[-1][0], top + height)
                    c.line_to(line[0][0], top + height)
                    c.set_source_rgba(*paint, 0.35)
                    c.fill()
            else:
                faded = 1 if live else 0.4
                _text(c, GRAPHS[graph][1], left, 7, 6.5, INK, 0.7 * faded)
                _text(c, text if live else "–", left, 16, 10, paint, faded)


def svg(cells, settings):
    """The icon as an SVG file's contents, so that it stays sharp on every display."""
    if not cells:  # always leave something to click
        with open(resource("MenuBarIcon.svg"), "rb") as f:
            return f.read().replace(b"#000", b"#fff")
    out, at = io.BytesIO(), Layout(cells, settings)
    # The tray squeezes anything narrower than this into a square.
    with cairo.SVGSurface(out, max(at.width, HEIGHT * 1.5), HEIGHT) as surface:
        surface.set_document_unit(cairo.SVGUnit.PX)
        draw(cairo.Context(surface), cells, at, settings)
    return out.getvalue()
