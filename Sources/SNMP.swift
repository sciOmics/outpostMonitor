// SPDX-License-Identifier: GPL-3.0-or-later
import CommonCrypto
import Foundation

struct SNMPCredentials: Codable, Equatable { var user, auth, priv: String }

enum SNMPError: Error, Equatable {
    case timeout, unreachable(String), refused(String), malformed
    var message: String {
        switch self {
        case .timeout: "No answer. Check that SNMP is on and the firewall allows UDP port 161."
        case .unreachable(let m), .refused(let m): m
        case .malformed: "Unreadable reply"
        }
    }
}

enum SNMPValue {
    case number(Double), text(String), missing, end
    var double: Double? { if case .number(let n) = self { return n }; return nil }
    var string: String? { if case .text(let s) = self { return s }; return nil }
}

/// Read-only SNMPv3 client. Always uses authentication (SHA-1) and encryption
/// (AES-128), per RFC 3414 and RFC 3826. Not thread-safe: use from one queue.
final class SNMPClient {
    private let creds: SNMPCredentials
    private let host: String, port: UInt16
    private var fd: Int32 = -1
    private var engineID: [UInt8] = [], boots = 0, engineTime = 0, timeSetAt = 0.0
    private var authKey: [UInt8] = [], privKey: [UInt8] = []
    private var nextID = Int.random(in: 1...1_000_000)
    private var everAnswered = false
    /// Many devices drop requests they cannot decrypt without saying so.
    static let ignored = "The device is there but ignored the login. Check the privacy password, and that AES is selected."
    private var salt = UInt64.random(in: .min ... .max)

    init(host: String, port: UInt16 = 161, credentials: SNMPCredentials) {
        self.host = host; self.port = port; creds = credentials
    }
    deinit { if fd >= 0 { close(fd) } }

    func get(_ oids: [String]) throws -> [String: SNMPValue] {
        let r = try request(0xA0, 0, 0, oids)
        return Dictionary(r.map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
    }

    /// One table column, as row index -> value.
    func column(_ base: String) throws -> [Int: SNMPValue] {
        var rows: [Int: SNMPValue] = [:], at = base
        let prefix = base + "."
        for _ in 0..<40 {
            let page = try request(0xA5, 0, 24, [at])
            if page.isEmpty { return rows }
            for (oid, v) in page {
                if case .end = v { return rows }
                guard oid.hasPrefix(prefix), let i = Int(oid.dropFirst(prefix.count)), rows[i] == nil else { return rows }
                rows[i] = v; at = oid
            }
        }
        return rows
    }

    // MARK: Requests

    private func request(_ tag: UInt8, _ a: Int, _ b: Int, _ oids: [String]) throws -> [(String, SNMPValue)] {
        if fd < 0 { try open() }
        if engineID.isEmpty { try discover() }
        var resynced = false, lost = 0
        while true {
            nextID += 1
            let id = nextID
            let pdu = BER.tlv(tag, BER.int(id) + BER.int(a) + BER.int(b)
                + BER.tlv(0x30, oids.flatMap { BER.tlv(0x30, BER.oid($0) + [5, 0]) }))
            do {
                let reply = try exchange(try secured(pdu, id), id)
                if reply.pduTag == 0xA8 {
                    // Clock out of step, for example after the NAS restarts. The reply is
                    // authenticated, so its time can be trusted. Retry once.
                    guard reply.report == 2, reply.authenticated, !resynced else { throw Self.refusal(reply.report) }
                    setTime(reply); resynced = true
                    continue
                }
                guard reply.authenticated, reply.encrypted, reply.pduTag == 0xA2, reply.requestID == id else { throw SNMPError.malformed }
                everAnswered = true
                return reply.values
            } catch SNMPError.timeout {
                lost += 1
                if lost > 1 { engineID = []; throw everAnswered ? SNMPError.timeout : .unreachable(Self.ignored) }
            }
        }
    }

    private static func refusal(_ code: Int) -> SNMPError {
        switch code {
        case 3: .refused("SNMP username not recognized")
        case 5: .refused("Wrong SNMP password")
        case 6: .refused("Wrong SNMP privacy password, or not using AES")
        case 1: .refused("The device does not allow SHA with AES for this user")
        default: .refused("The device refused the SNMP request")
        }
    }

    private func discover() throws {
        nextID += 1
        let pdu = BER.tlv(0xA0, BER.int(nextID) + BER.int(0) + BER.int(0) + BER.tlv(0x30, []))
        let scoped = BER.tlv(0x30, BER.tlv(4, []) + BER.tlv(4, []) + pdu)
        var reply: Message?
        for attempt in 0..<2 where reply == nil {
            do { reply = try exchange(envelope(nextID, flags: 4, user: "", auth: [], priv: [], payload: scoped), nextID) }
            catch SNMPError.timeout where attempt == 0 {}
        }
        guard let m = reply, (5...32).contains(m.engineID.count) else { throw SNMPError.malformed }
        engineID = m.engineID; setTime(m)
        authKey = Self.localizedKey(creds.auth, engineID)
        privKey = Array(Self.localizedKey(creds.priv, engineID).prefix(16))
    }

    /// Tests use this to act out a device restart.
    func skewClock(by s: Int) { engineTime += s }
    private func setTime(_ m: Message) { boots = m.boots; engineTime = m.time; timeSetAt = Self.now }
    static var now: Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

    // MARK: Messages

    private func envelope(_ id: Int, flags: UInt8, user: String, time: Int = 0, auth: [UInt8], priv: [UInt8], payload: [UInt8]) -> [UInt8] {
        let usm = BER.tlv(0x30, BER.tlv(4, engineID) + BER.int(engineID.isEmpty ? 0 : boots) + BER.int(time)
            + BER.tlv(4, Array(user.utf8)) + BER.tlv(4, auth) + BER.tlv(4, priv))
        return BER.tlv(0x30, BER.int(3) + BER.tlv(0x30, BER.int(id) + BER.int(65000) + BER.tlv(4, [flags]) + BER.int(3))
            + BER.tlv(4, usm) + payload)
    }

    private func secured(_ pdu: [UInt8], _ id: Int) throws -> [UInt8] {
        let t = engineTime + Int(Self.now - timeSetAt)
        salt &+= 1
        let s = BER.big(salt, 8)
        let scoped = BER.tlv(0x30, BER.tlv(4, engineID) + BER.tlv(4, []) + pdu)
        let cipher = try Self.aes(scoped, privKey, iv: BER.big(UInt64(boots), 4) + BER.big(UInt64(t), 4) + s, encrypt: true)
        var m = envelope(id, flags: 7, user: creds.user, time: t, auth: [UInt8](repeating: 0, count: 12), priv: s, payload: BER.tlv(4, cipher))
        let at = try Message.authRange(m)
        m.replaceSubrange(at, with: Self.hmac(authKey, m).prefix(12))
        return m
    }

    private struct Message {
        var id = 0, engineID: [UInt8] = [], boots = 0, time = 0
        var authenticated = false, encrypted = false
        var pduTag: UInt8 = 0, requestID = 0, report = 0
        var values: [(String, SNMPValue)] = []

        static func authRange(_ m: [UInt8]) throws -> Range<Int> {
            var outer = try BER.Reader(m).entering(0x30)
            _ = try outer.next(); _ = try outer.next()
            var usm = try outer.enter(4).entering(0x30)
            for _ in 0..<4 { _ = try usm.next() }
            return try usm.next(4).range
        }
    }

    private func decode(_ d: [UInt8]) throws -> Message {
        var m = Message()
        var outer = try BER.Reader(d).entering(0x30)
        guard try outer.integer() == 3 else { throw SNMPError.malformed }
        var head = try outer.enter(0x30)
        m.id = try head.integer(); _ = try head.next()
        guard let flags = try head.next(4).bytes.first else { throw SNMPError.malformed }
        var usm = try outer.enter(4).entering(0x30)
        m.engineID = try usm.next(4).bytes
        m.boots = try usm.integer(); m.time = try usm.integer()
        _ = try usm.next()
        let mac = try usm.next(4), privSalt = try usm.next(4).bytes
        guard (0...Int(Int32.max)).contains(m.boots), (0...Int(Int32.max)).contains(m.time) else { throw SNMPError.malformed }

        if flags & 1 != 0 {
            guard m.engineID == engineID, mac.bytes.count == 12 else { throw SNMPError.malformed }
            var blank = d
            blank.replaceSubrange(mac.range, with: [UInt8](repeating: 0, count: 12))
            let want = Self.hmac(authKey, blank).prefix(12)
            guard zip(want, mac.bytes).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0 else { throw SNMPError.malformed }
            m.authenticated = true
        }
        var scoped: BER.Reader
        if flags & 2 != 0 {
            guard m.authenticated, privSalt.count == 8 else { throw SNMPError.malformed }
            m.encrypted = true
            let iv = BER.big(UInt64(m.boots), 4) + BER.big(UInt64(m.time), 4) + privSalt
            scoped = try BER.Reader(try Self.aes(try outer.next(4).bytes, privKey, iv: iv, encrypt: false)).entering(0x30)
        } else { scoped = try outer.enter(0x30) }
        _ = try scoped.next(); _ = try scoped.next()
        let pdu = try scoped.next()
        m.pduTag = pdu.tag
        var p = BER.Reader(pdu.bytes)
        m.requestID = try p.integer(); _ = try p.next(); _ = try p.next()
        var list = try p.enter(0x30)
        while !list.atEnd {
            var vb = try list.enter(0x30)
            let oid = BER.oidString(try vb.next(6).bytes), v = try vb.next()
            m.values.append((oid, BER.value(v.tag, v.bytes)))
        }
        if m.pduTag == 0xA8, let o = m.values.first?.0, o.hasPrefix("1.3.6.1.6.3.15.1.1.") {
            m.report = Int(o.split(separator: ".")[9]) ?? 0
        }
        return m
    }

    // MARK: Network

    private func open() throws {
        var hints = addrinfo(), res: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_DGRAM
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { throw SNMPError.unreachable("Cannot find \(host)") }
        defer { freeaddrinfo(res) }
        let s = socket(ai.pointee.ai_family, SOCK_DGRAM, 0)
        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard s >= 0, connect(s, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else {
            let e = String(cString: strerror(errno)); if s >= 0 { close(s) }
            throw SNMPError.unreachable(e)
        }
        fd = s
    }

    private func exchange(_ out: [UInt8], _ id: Int) throws -> Message {
        func fail() -> SNMPError {
            let e = errno
            close(fd); fd = -1
            return e == ECONNREFUSED ? .unreachable("SNMP is not running on the device") : .unreachable(String(cString: strerror(e)))
        }
        guard send(fd, out, out.count, 0) == out.count else { throw fail() }
        let deadline = Self.now + 3
        var buf = [UInt8](repeating: 0, count: 65536)
        while Self.now < deadline {
            let n = recv(fd, &buf, buf.count, 0)
            if n < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw fail()
            }
            // Late, damaged or forged packets are ignored rather than trusted.
            if let m = try? decode(Array(buf[0..<n])), m.id == id { return m }
        }
        throw SNMPError.timeout
    }

    // MARK: Cryptography

    static func localizedKey(_ password: String, _ engine: [UInt8]) -> [UInt8] {
        let p = Array(password.utf8)
        guard !p.isEmpty else { return [UInt8](repeating: 0, count: 20) }
        let mega = (0..<1_048_576).map { p[$0 % p.count] }
        let ku = sha1(mega)
        return sha1(ku + engine + ku)
    }
    private static func sha1(_ d: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 20); CC_SHA1(d, CC_LONG(d.count), &h); return h
    }
    private static func hmac(_ key: [UInt8], _ d: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 20)
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), key, key.count, d, d.count, &h); return h
    }
    private static func aes(_ d: [UInt8], _ key: [UInt8], iv: [UInt8], encrypt: Bool) throws -> [UInt8] {
        var c: CCCryptorRef?
        guard CCCryptorCreateWithMode(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCMode(kCCModeCFB), CCAlgorithm(kCCAlgorithmAES),
                                      CCPadding(ccNoPadding), iv, key, key.count, nil, 0, 0, 0, &c) == kCCSuccess else { throw SNMPError.malformed }
        defer { CCCryptorRelease(c) }
        var out = [UInt8](repeating: 0, count: d.count + 16), n = 0
        guard CCCryptorUpdate(c, d, d.count, &out, out.count, &n) == kCCSuccess else { throw SNMPError.malformed }
        return Array(out[0..<n])
    }
}

/// The small part of ASN.1 BER that SNMP uses.
enum BER {
    static func big(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).reversed().map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }
    static func tlv(_ tag: UInt8, _ b: [UInt8]) -> [UInt8] {
        if b.count < 128 { return [tag, UInt8(b.count)] + b }
        let l = Array(big(UInt64(b.count), 8).drop { $0 == 0 })
        return [tag, 0x80 | UInt8(l.count)] + l + b
    }
    static func int(_ v: Int) -> [UInt8] {
        var b = big(UInt64(bitPattern: Int64(v)), 8)
        while b.count > 1, (b[0] == 0 && b[1] < 128) || (b[0] == 255 && b[1] >= 128) { b.removeFirst() }
        return tlv(2, b)
    }
    static func oid(_ s: String) -> [UInt8] {
        let p = s.split(separator: ".").compactMap { Int($0) }
        var b = [UInt8(p[0] * 40 + p[1])]
        for v in p.dropFirst(2) {
            var part = [UInt8(v & 127)], r = v >> 7
            while r > 0 { part.insert(UInt8(r & 127) | 128, at: 0); r >>= 7 }
            b += part
        }
        return tlv(6, b)
    }
    static func oidString(_ b: [UInt8]) -> String {
        guard let f = b.first else { return "" }
        var parts = [Int(f) / 40, Int(f) % 40], v = 0
        for x in b.dropFirst() { v = (v & 0xFFFF_FFFF) << 7 | Int(x & 127); if x < 128 { parts.append(v); v = 0 } }
        return parts.map(String.init).joined(separator: ".")
    }
    static func value(_ tag: UInt8, _ b: [UInt8]) -> SNMPValue {
        switch tag {
        case 0x02:
            guard b.count <= 8, let f = b.first else { return .missing }
            return .number(Double(b.dropFirst().reduce(Int64(Int8(bitPattern: f))) { $0 << 8 | Int64($1) }))
        case 0x41, 0x42, 0x43, 0x46: return b.count <= 9 ? .number(Double(b.reduce(UInt64(0)) { $0 << 8 | UInt64($1) })) : .missing
        case 0x04: return .text(String(decoding: b, as: UTF8.self))
        case 0x82: return .end
        default: return .missing
        }
    }

    struct Reader {
        let d: [UInt8]; var pos: Int; let end: Int
        init(_ d: [UInt8]) { self.d = d; pos = 0; end = d.count }
        private init(_ d: [UInt8], _ r: Range<Int>) { self.d = d; pos = r.lowerBound; end = r.upperBound }
        var atEnd: Bool { pos >= end }
        struct Item { let tag: UInt8, bytes: [UInt8], range: Range<Int> }

        mutating func next(_ want: UInt8? = nil) throws -> Item {
            guard pos + 2 <= end else { throw SNMPError.malformed }
            let tag = d[pos]
            var len = Int(d[pos + 1]), p = pos + 2
            if len >= 128 {
                let n = len & 127
                guard (1...4).contains(n), p + n <= end else { throw SNMPError.malformed }
                len = d[p..<p + n].reduce(0) { $0 << 8 | Int($1) }; p += n
            }
            guard p + len <= end, want == nil || want == tag else { throw SNMPError.malformed }
            pos = p + len
            return Item(tag: tag, bytes: Array(d[p..<pos]), range: p..<pos)
        }
        mutating func enter(_ tag: UInt8) throws -> Reader { Reader(d, try next(tag).range) }
        func entering(_ tag: UInt8) throws -> Reader { var c = self; return try c.enter(tag) }
        mutating func integer() throws -> Int {
            guard let v = BER.value(2, try next(2).bytes).double, abs(v) < 1e15 else { throw SNMPError.malformed }
            return Int(v)
        }
    }
}
