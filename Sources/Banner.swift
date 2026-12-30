// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// The app's own alert, for when macOS notifications are not allowed for it.
/// Stays until clicked, so nothing is missed.
final class Banner: ObservableObject {
    struct Item: Identifiable { let id = UUID(); let title: String; let body: String; let at = Date() }
    @Published var items: [Item] = []
    private var panel: NSPanel?

    func show(_ title: String, _ body: String) {
        items = Array(([Item(title: title, body: body)] + items).prefix(4))
        let p = panel ?? makePanel()
        panel = p
        p.contentView?.layoutSubtreeIfNeeded()
        let size = p.contentView?.fittingSize ?? .zero
        if let area = NSScreen.screens.first?.visibleFrame {
            p.setFrame(NSRect(x: area.maxX - size.width - 12, y: area.maxY - size.height - 12, width: size.width, height: size.height), display: true)
        }
        p.orderFrontRegardless()
        NSSound(named: "Ping")?.play()
    }

    func dismiss() { items = []; panel?.orderOut(nil) }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = true; p.hidesOnDeactivate = false
        p.contentView = NSHostingView(rootView: BannerView(banner: self))
        return p
    }
}

struct BannerView: View {
    @ObservedObject var banner: Banner
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(banner.items) { i in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(i.title).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text(i.at, style: .time).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if !i.body.isEmpty { Text(i.body).font(.system(size: 12)).foregroundStyle(.secondary) }
                }
            }
            Text("Outpost Monitor · click to dismiss").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(12).frame(width: 320, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.15)))
        .contentShape(Rectangle()).onTapGesture { banner.dismiss() }
        .accessibilityAddTraits(.isButton)
    }
}
