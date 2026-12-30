# SPDX-License-Identifier: GPL-3.0-or-later
"""Outpost Monitor for Linux desktops. Follows the same rules as the macOS app in Sources/."""
import os

APP_ID = "io.github.sciomics.OutpostMonitor"


def resource(name):
    """A file from Resources/, next to the installed app or at the top of the repository."""
    here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    for folder in (here, os.path.dirname(here)):
        path = os.path.join(folder, "Resources", name)
        if os.path.exists(path):
            return path
    raise FileNotFoundError(f"{name} is missing from the app")
