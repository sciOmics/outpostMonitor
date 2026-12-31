// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// A menu bar color that can be changed in Settings.
enum ColorSlot: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, vram, temperature, disk, space, normal, high, critical
    static let levels: [ColorSlot] = [.normal, .high, .critical]
    var id: String { rawValue }
    var usual: NSColor {
        switch self {
        case .cpu: .systemBlue; case .memory: .systemGreen; case .gpu: .systemPurple; case .vram: NSColor(hex: "#FF6FB5")!; case .temperature: .systemRed; case .disk: .systemOrange; case .space: .systemTeal
        case .normal: .systemGreen; case .high: .systemOrange; case .critical: .systemRed
        }
    }
    static func level(_ v: Double) -> ColorSlot { v >= 0.9 ? .critical : v >= 0.75 ? .high : .normal }
}

/// Colors for temperatures. The system's own are too pale to read as text on a light card.
extension Heat {
    /// Of a reading other than a temperature, where 1 is full.
    init(share: Double) { self = switch ColorSlot.level(share) { case .critical: .hot; case .high: .warm; default: .cool } }
    func nsColor(dark: Bool) -> NSColor {
        let (onLight, onDark) = switch self { case .cool: ("#1B7A38", "#32D74B"); case .warm: ("#B25000", "#FF9F0A"); case .hot: ("#C9201A", "#FF6961") }
        return NSColor(hex: dark ? onDark : onLight)!
    }
    var level: ColorSlot { switch self { case .cool: .normal; case .warm: .high; case .hot: .critical } }
    var color: Color { Color(nsColor: NSColor(name: nil) { nsColor(dark: $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) }) }
}
extension Alerts {
    /// "67°C", colored by how close it is to this machine's limit.
    func text(_ l: Limit, _ t: Double, _ machine: String) -> Text { Text(verbatim: "\(Int(t))°C").foregroundStyle(l.heat(t, limit: limit(l, machine)).color) }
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
