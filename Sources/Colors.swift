// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// A menu bar color that can be changed in Settings.
enum ColorSlot: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, disk, space, normal, high, critical
    static let levels: [ColorSlot] = [.normal, .high, .critical]
    var id: String { rawValue }
    var usual: NSColor {
        switch self {
        case .cpu: .systemBlue; case .memory: .systemGreen; case .gpu: .systemPurple; case .disk: .systemOrange; case .space: .systemTeal
        case .normal: .systemGreen; case .high: .systemOrange; case .critical: .systemRed
        }
    }
    static func level(_ v: Double) -> ColorSlot { v >= 0.9 ? .critical : v >= 0.75 ? .high : .normal }
}

extension NSColor {
    /// "#RRGGBB", or nil for anything else.
    convenience init?(hex: String) {
        guard hex.count == 7, hex.hasPrefix("#"), hex.dropFirst().allSatisfy(\.isHexDigit), let v = Int(hex.dropFirst(), radix: 16) else { return nil }
        self.init(srgbRed: Double(v >> 16) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255, alpha: 1)
    }
    var hex: String? {
        guard let c = usingColorSpace(.sRGB) else { return nil }
        let v = [c.redComponent, c.greenComponent, c.blueComponent].map { Int((min(1, max(0, $0)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", v[0], v[1], v[2])
    }
}
