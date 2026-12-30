# SPDX-License-Identifier: GPL-3.0-or-later
"""Read-only SNMPv3 client. Always uses authentication (SHA-1) and encryption (AES-128),
per RFC 3414 and RFC 3826. Mirrors SNMP.swift. Not thread-safe: use from one thread."""
import hashlib
import hmac
import os
import random
import re
import socket
import time
from dataclasses import dataclass, field

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms

try:
    from cryptography.hazmat.decrepit.ciphers.modes import CFB
except ImportError:  # before cryptography 47
    from cryptography.hazmat.primitives.ciphers.modes import CFB

TIMEOUT = 3.0
# Many devices drop requests they cannot decrypt without saying so.
IGNORED = "The device is there but ignored the login. Check the privacy password, and that AES is selected."
END = object()  # end of the device's data; None stands for a missing value


@dataclass
class Credentials:
    user: str
    auth: str = field(repr=False)
    priv: str = field(repr=False)


class SNMPError(Exception):
    pass


class Unreachable(SNMPError):
    pass


class Refused(SNMPError):
    """The login was turned down. Never retried automatically."""


class Timeout(SNMPError):
    def __init__(self):
        super().__init__("No answer. Check that SNMP is on and the firewall allows UDP port 161.")


class Malformed(SNMPError):
    def __init__(self):
        super().__init__("Unreadable reply")


REFUSALS = {3: "SNMP username not recognized", 5: "Wrong SNMP password",
            6: "Wrong SNMP privacy password, or not using AES",
            1: "The device does not allow SHA with AES for this user"}


# The small part of ASN.1 BER that SNMP uses.

def tlv(tag, body):
    n = len(body)
    if n < 128:
        return bytes([tag, n]) + body
    size = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([tag, 0x80 | len(size)]) + size + body


def ber_int(v):
    return tlv(2, v.to_bytes(v.bit_length() // 8 + 1, "big", signed=True))


def ber_oid(text):
    p = [int(x) for x in text.split(".")]
    out = bytearray([p[0] * 40 + p[1]])
    for v in p[2:]:
        part = [v & 127]
        v >>= 7
        while v:
            part.insert(0, v & 127 | 128)
            v >>= 7
        out += bytes(part)
    return tlv(6, bytes(out))


def oid_text(b):
    if not b:
        return ""
    parts, v = [b[0] // 40, b[0] % 40], 0
    for x in b[1:]:
        v = (v & 0xFFFFFFFF) << 7 | x & 127
        if x < 128:
            parts.append(v)
            v = 0
    return ".".join(map(str, parts))


def ber_value(tag, b):
    if tag == 0x02:
        return float(int.from_bytes(b, "big", signed=True)) if 0 < len(b) <= 8 else None
    if tag in (0x41, 0x42, 0x43, 0x46):
        return float(int.from_bytes(b, "big")) if len(b) <= 9 else None
    if tag == 0x04:
        return b.decode("utf-8", "replace")
    return END if tag == 0x82 else None


class Reader:
    def __init__(self, data, start=0, end=None):
        self.d, self.pos, self.end = data, start, len(data) if end is None else end

    def next(self, want=None):
        """Returns (tag, start, end) of the next item and moves past it."""
        if self.pos + 2 > self.end:
            raise Malformed
        tag, n, p = self.d[self.pos], self.d[self.pos + 1], self.pos + 2
        if n >= 128:
            size = n & 127
            if not 1 <= size <= 4 or p + size > self.end:
                raise Malformed
            n = int.from_bytes(self.d[p:p + size], "big")
            p += size
        if p + n > self.end or want not in (None, tag):
            raise Malformed
        self.pos = p + n
        return tag, p, p + n

    def bytes(self, want):
        _, a, b = self.next(want)
        return self.d[a:b]

    def enter(self, tag):
        _, a, b = self.next(tag)
        return Reader(self.d, a, b)

    def integer(self):
        v = ber_value(2, self.bytes(2))
        if v is None or abs(v) >= 1e15:
            raise Malformed
        return int(v)

    @property
    def at_end(self):
        return self.pos >= self.end


def localized_key(password, engine):
    p = password.encode()
    if not p:
        return bytes(20)
    ku = hashlib.sha1((p * (1048576 // len(p) + 1))[:1048576]).digest()
    return hashlib.sha1(ku + engine + ku).digest()


def _mac(key, message):
    return hmac.digest(key, message, "sha1")[:12]


def _aes(data, key, iv, encrypt):
    c = Cipher(algorithms.AES(key), CFB(iv))
    c = c.encryptor() if encrypt else c.decryptor()
    return c.update(data) + c.finalize()


@dataclass
class Message:
    id: int = 0
    engine: bytes = b""
    boots: int = 0
    time: int = 0
    authenticated: bool = False
    encrypted: bool = False
    pdu_tag: int = 0
    request_id: int = 0
    report: int = 0
    values: list = field(default_factory=list)


class Client:
    def __init__(self, host, port, credentials):
        self.host, self.port, self.creds = host, port, credentials
        self.sock = None
        self.engine, self.boots, self.engine_time, self.time_set_at = b"", 0, 0, 0.0
        self.auth_key = self.priv_key = b""
        self.next_id = random.randint(1, 1_000_000)
        self.salt = int.from_bytes(os.urandom(8), "big")
        self.ever_answered = False

    def close(self):
        if self.sock:
            self.sock.close()
            self.sock = None

    def get(self, oids):
        return dict(reversed(self._request(0xA0, 0, 0, oids)))

    def column(self, base):
        """One table column, as row index -> value."""
        rows, at, prefix = {}, base, base + "."
        for _ in range(40):
            page = self._request(0xA5, 0, 24, [at])
            if not page:
                return rows
            for oid, v in page:
                index = oid[len(prefix):]
                if v is END or not oid.startswith(prefix) or not index.isdigit() or int(index) in rows:
                    return rows
                rows[int(index)] = v
                at = oid
        return rows

    # Requests

    def _request(self, tag, a, b, oids):
        if not self.sock:
            self._open()
        if not self.engine:
            self._discover()
        resynced, lost = False, 0
        while True:
            self.next_id += 1
            id = self.next_id
            pdu = tlv(tag, ber_int(id) + ber_int(a) + ber_int(b)
                      + tlv(0x30, b"".join(tlv(0x30, ber_oid(o) + b"\x05\x00") for o in oids)))
            try:
                reply = self._exchange(self._secured(pdu, id), id)
            except Timeout:
                lost += 1
                if lost > 1:
                    self.engine = b""
                    if self.ever_answered:
                        raise
                    raise Unreachable(IGNORED) from None
                continue
            if reply.pdu_tag == 0xA8:
                # Clock out of step, for example after the NAS restarts. The reply is
                # authenticated, so its time can be trusted. Retry once.
                if reply.report != 2 or not reply.authenticated or resynced:
                    raise Refused(REFUSALS.get(reply.report, "The device refused the SNMP request"))
                self._set_time(reply)
                resynced = True
                continue
            if not (reply.authenticated and reply.encrypted and reply.pdu_tag == 0xA2 and reply.request_id == id):
                raise Malformed
            self.ever_answered = True
            return reply.values

    def _discover(self):
        self.next_id += 1
        pdu = tlv(0xA0, ber_int(self.next_id) + ber_int(0) + ber_int(0) + tlv(0x30, b""))
        out = self._envelope(self.next_id, 4, b"", 0, b"", b"", tlv(0x30, tlv(4, b"") + tlv(4, b"") + pdu))
        try:
            m = self._exchange(out, self.next_id)
        except Timeout:
            m = self._exchange(out, self.next_id)
        if not 5 <= len(m.engine) <= 32:
            raise Malformed
        self.engine = m.engine
        self._set_time(m)
        self.auth_key = localized_key(self.creds.auth, self.engine)
        self.priv_key = localized_key(self.creds.priv, self.engine)[:16]

    def _set_time(self, m):
        self.boots, self.engine_time, self.time_set_at = m.boots, m.time, time.monotonic()

    # Messages

    def _envelope(self, id, flags, user, at, auth, priv, payload):
        usm = tlv(0x30, tlv(4, self.engine) + ber_int(self.boots if self.engine else 0) + ber_int(at)
                  + tlv(4, user) + tlv(4, auth) + tlv(4, priv))
        head = tlv(0x30, ber_int(id) + ber_int(65000) + tlv(4, bytes([flags])) + ber_int(3))
        return tlv(0x30, ber_int(3) + head + tlv(4, usm) + payload)

    def _secured(self, pdu, id):
        t = self.engine_time + int(time.monotonic() - self.time_set_at)
        self.salt = (self.salt + 1) % 2**64
        salt = self.salt.to_bytes(8, "big")
        scoped = tlv(0x30, tlv(4, self.engine) + tlv(4, b"") + pdu)
        cipher = _aes(scoped, self.priv_key, self.boots.to_bytes(4, "big") + t.to_bytes(4, "big") + salt, True)
        m = self._envelope(id, 7, self.creds.user.encode(), t, bytes(12), salt, tlv(4, cipher))
        outer = Reader(m).enter(0x30)
        outer.next(), outer.next()
        usm = outer.enter(4).enter(0x30)
        for _ in range(4):
            usm.next()
        _, a, b = usm.next(4)
        return m[:a] + _mac(self.auth_key, m) + m[b:]

    def _decode(self, d):
        m = Message()
        outer = Reader(d).enter(0x30)
        if outer.integer() != 3:
            raise Malformed
        head = outer.enter(0x30)
        m.id = head.integer()
        head.next()
        flags = head.bytes(4)
        if not flags:
            raise Malformed
        usm = outer.enter(4).enter(0x30)
        m.engine, m.boots, m.time = usm.bytes(4), usm.integer(), usm.integer()
        usm.next()
        _, a, b = usm.next(4)
        salt = usm.bytes(4)
        if not (0 <= m.boots < 2**31 and 0 <= m.time < 2**31):
            raise Malformed
        if flags[0] & 1:
            if m.engine != self.engine or b - a != 12 \
                    or not hmac.compare_digest(_mac(self.auth_key, d[:a] + bytes(12) + d[b:]), d[a:b]):
                raise Malformed
            m.authenticated = True
        if flags[0] & 2:
            if not m.authenticated or len(salt) != 8:
                raise Malformed
            m.encrypted = True
            iv = m.boots.to_bytes(4, "big") + m.time.to_bytes(4, "big") + salt
            scoped = Reader(_aes(outer.bytes(4), self.priv_key, iv, False)).enter(0x30)
        else:
            scoped = outer.enter(0x30)
        scoped.next(), scoped.next()
        m.pdu_tag, a, b = scoped.next()
        p = Reader(scoped.d, a, b)
        m.request_id = p.integer()
        p.next(), p.next()
        items = p.enter(0x30)
        while not items.at_end:
            vb = items.enter(0x30)
            oid = oid_text(vb.bytes(6))
            tag, a, b = vb.next()
            m.values.append((oid, ber_value(tag, vb.d[a:b])))
        report = re.match(r"1\.3\.6\.1\.6\.3\.15\.1\.1\.(\d+)", m.values[0][0]) if m.values else None
        if m.pdu_tag == 0xA8 and report:
            m.report = int(report[1])
        return m

    # Network

    def _open(self):
        try:
            family, kind, proto, _, address = socket.getaddrinfo(self.host, self.port, type=socket.SOCK_DGRAM)[0]
        except (OSError, UnicodeError):
            raise Unreachable(f"Cannot find {self.host}") from None
        s = socket.socket(family, kind, proto)
        try:
            s.connect(address)
        except OSError as e:
            s.close()
            raise Unreachable(e.strerror or str(e)) from None
        self.sock = s

    def _exchange(self, out, id):
        deadline = time.monotonic() + TIMEOUT
        try:
            self.sock.send(out)
            while (left := deadline - time.monotonic()) > 0:
                self.sock.settimeout(left)
                data = self.sock.recv(65536)
                # Late, damaged or forged packets are ignored rather than trusted.
                try:
                    m = self._decode(data)
                except (SNMPError, ValueError, IndexError):
                    continue
                if m.id == id:
                    return m
        except TimeoutError:
            pass
        except ConnectionRefusedError:
            self.close()
            raise Unreachable("SNMP is not running on the device") from None
        except OSError as e:
            self.close()
            raise Unreachable(e.strerror or str(e)) from None
        raise Timeout
