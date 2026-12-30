# SPDX-License-Identifier: GPL-3.0-or-later
"""Draws the top bar icon: each shown machine's initial and its graphs. Mirrors menuBarIcon in MenuBar.swift."""
import io

import cairo

from . import resource
from .monitor import RECENT
from .view import GRAPHS, STYLES, color, level, percent, points

HEIGHT = 18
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


def _text(c, text, x, baseline, size, color, alpha, bold=False, room=None):
    c.select_font_face("Ubuntu Sans", cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD if bold else cairo.FONT_WEIGHT_NORMAL)
    c.set_font_size(size)
    if room and (width := c.text_extents(text).x_advance) > room:
        c.set_font_size(size * room / width)
    c.set_source_rgba(*color, alpha)
    c.move_to(x, baseline)
    c.show_text(text)


def draw(c, cells, style, settings):
    coloring = settings["menuBarColor"]
    each, x = STYLES[style][1], 0
    for letter, live, bars in cells:
        _text(c, letter, x + 1, 13, 11, INK, 1 if live else 0.4, bold=True, room=9)
        for j, (graph, v, past) in enumerate(bars):
            left = x + 11 + j * each
            paint = INK if coloring == "mono" else rgb(color(graph if coloring == "graph" else level(v), settings))
            if style == "bars":
                rounded(c, left, 2, 4, 14, 1)
                c.set_source_rgba(*INK, 0.28 if live else 0.15)
                c.fill()
                if live:
                    h = max(1, 14 * v)
                    c.rectangle(left, 16 - h, 4, h)
                    c.set_source_rgb(*paint)
                    c.fill()
            elif style == "lines":
                rounded(c, left, 2, 22, 14, 2)
                c.set_source_rgba(*INK, 0.12)
                c.fill()
                if len(past) > 1:
                    line = [(left + px, 2 + py) for px, py in points(past, 1, RECENT, 22, 14, 0.5)]
                    for p in line:
                        c.line_to(*p)
                    c.set_source_rgb(*paint)
                    c.set_line_width(1)
                    c.stroke_preserve()
                    c.line_to(line[-1][0], 16)
                    c.line_to(line[0][0], 16)
                    c.set_source_rgba(*paint, 0.35)
                    c.fill()
            else:
                faded = 1 if live else 0.4
                _text(c, GRAPHS[graph][1], left, 7, 6.5, INK, 0.7 * faded)
                _text(c, percent(v) if live else "–", left, 16, 10, paint, faded)
        x += 13 + len(bars) * each


def svg(cells, settings):
    """The icon as an SVG file's contents, so that it stays sharp on every display."""
    if not cells:  # always leave something to click
        with open(resource("MenuBarIcon.svg"), "rb") as f:
            return f.read().replace(b"#000", b"#fff")
    style = settings["menuBarStyle"] if settings["menuBarStyle"] in STYLES else "bars"
    out, width = io.BytesIO(), sum(13 + len(bars) * STYLES[style][1] for _, _, bars in cells)
    # The tray squeezes anything narrower than this into a square.
    with cairo.SVGSurface(out, max(width, HEIGHT * 1.5), HEIGHT) as surface:
        surface.set_document_unit(cairo.SVGUnit.PX)
        draw(cairo.Context(surface), cells, style, settings)
    return out.getvalue()
