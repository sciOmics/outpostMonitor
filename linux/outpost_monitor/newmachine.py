# SPDX-License-Identifier: GPL-3.0-or-later
"""What is typed into the Add machine window, and a server's key. Mirrors NewMachine.swift."""
import os
import subprocess
from dataclasses import dataclass

from . import monitor
from .model import HostConfig
from .snmp import Credentials

KINDS = {"ssh": "Linux or Mac", "synology": "Synology NAS", "local": "This computer"}


def _plain(s):
    # ssh would read a leading "-" as one of its options.
    return bool(s) and not s.startswith("-") and not any(c.isspace() for c in s)


@dataclass
class NewMachine:
    kind: str = "ssh"
    name: str = ""
    address: str = ""
    user: str = ""
    port: str = ""
    key: str = ""
    login_user: str = ""
    login_auth: str = ""
    login_priv: str = ""

    def __repr__(self):
        return f"NewMachine({self.kind}, {self.name})"  # no passwords in error messages

    @property
    def login(self):
        return Credentials(self.login_user, self.login_auth, self.login_priv) if self.kind == "synology" else None

    def problem(self, taken):
        """What to change before it can be used, or None. `taken`: the machines already in the list."""
        name, address, user, port = (s.strip() for s in (self.name, self.address, self.user, self.port))
        if not name:
            return "Give it a name."
        if any(h.name.casefold() == name.casefold() for h in taken):
            return f"There already is a machine named {name}."
        if self.kind == "local":
            return "This computer is already in the list." if any(h.local for h in taken) else None
        if not _plain(address):
            return 'The address can\'t start with "-" or contain spaces.' if address else "Enter its address."
        if port and not (port.isascii() and port.isdigit() and 1 <= int(port) <= 65535):
            return "The port is a number from 1 to 65535."
        if self.kind == "ssh":
            if user and (not _plain(user) or "@" in user):
                return 'The user name can\'t start with "-" or contain spaces or "@".'
        elif ":" in address:
            return "Enter the address without a port."
        # SNMPv3 itself requires at least 8 characters.
        elif not self.login_user or len(self.login_auth) < 8 or len(self.login_priv) < 8:
            return "Enter the username and both passwords (at least 8 characters each)."
        return None

    @property
    def config(self):
        name, address, user, port, key = (s.strip() for s in (self.name, self.address, self.user, self.port, self.key))
        if self.kind == "local":
            return HostConfig(name, local=True)
        if self.kind == "synology":
            return HostConfig(name, snmp=address if port in ("", "161") else f"{address}:{port}")
        return HostConfig(name, ssh=(["-i", key] if key else []) + (["-p", port] if port else []) + [f"{user}@{address}" if user else address])


def rename_problem(old, new, taken):
    """What is wrong with a new name for a machine that is in the list, or None."""
    if not new.strip():
        return "Give it a name."
    if any(n != old and n.casefold() == new.strip().casefold() for n in taken):
        return f"There already is a machine named {new.strip()}."
    return None


def terminal_command(ssh):
    """What to run in a terminal to work on a machine. What is typed there is between the user and the
    machine; the app takes no part in it. When ssh can't connect, the window stays open to say why."""
    # With a key file, only that key is offered: servers ban addresses after a few wrong ones.
    only = ["-o", "IdentitiesOnly=yes"] if any(a.startswith("-i") for a in ssh) else []
    wait = '"$@"; s=$?; [ $s = 255 ] && { printf "\\nPress Enter to close. "; read -r _; }; exit $s'
    return ["/bin/sh", "-c", wait, "ssh", monitor.SSH, *only, *map(os.path.expanduser, ssh)]


@dataclass
class ServerKey:
    """The key a server shows the first time. It is saved only after the user has seen it."""
    line: str
    fingerprint: str
    file: str


class UseTerminal(Exception):
    """The server is reached through another machine, which ssh-keyscan can't do."""


def _run(*args, text="", seconds=12):
    try:
        return subprocess.run(args, input=text, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace",
                              timeout=seconds, start_new_session=True).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def fetch_key(ssh):
    """Asks the server for its key. Returns None when that fails. Takes a while, so call it from a thread."""
    # ssh itself says which address, port and file it would use, including ~/.ssh/config.
    use = {}
    for line in _run(monitor.SSH, "-G", *map(os.path.expanduser, ssh)).splitlines():
        name, _, value = line.partition(" ")
        use.setdefault(name, value)
    host = use.get("hostname", "")
    if not _plain(host):
        return None
    if any(use.get(o, "none") != "none" for o in ("proxyjump", "proxycommand", "hostkeyalias")):
        raise UseTerminal
    scan = [x for x in _run("/usr/bin/ssh-keyscan", "-T", "8", "-p", use.get("port", "22"), "-t", "ed25519,ecdsa,rsa", host).splitlines()
            if not x.startswith("#") and len(x.split()) == 3]
    line = next((x for kind in ("ssh-ed25519", "ecdsa-", "ssh-rsa") for x in scan if x.split()[1].startswith(kind)), None)
    if not line:
        return None
    fingerprint = next((w for w in _run("/usr/bin/ssh-keygen", "-lf", "-", text=line + "\n").split() if w.startswith("SHA256:")), None)
    file = (use.get("userknownhostsfile") or "~/.ssh/known_hosts").split()[0]
    return ServerKey(line, fingerprint, os.path.expanduser(file)) if fingerprint else None


def save_key(key):
    path = os.path.realpath(key.file)
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    with open(os.open(path, os.O_RDWR | os.O_CREAT, 0o600), "r+b") as f:
        text = key.line.encode() + b"\n"
        if f.seek(0, os.SEEK_END) > 0:
            f.seek(-1, os.SEEK_END)
            if f.read(1) != b"\n":
                text = b"\n" + text
        f.seek(0, os.SEEK_END)
        f.write(text)
