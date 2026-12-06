import AppKit

/// Menu bar images: the fan with a small badge in its lower right corner, sized like the "A" of the
/// system's "fan.badge.automatic".
enum MenuBarIcon {
    static let baseSymbol = "fan"
    /// Diameter of the badge circle, as in "fan.badge.automatic".
    static let badgeSize: CGFloat = 8

    /// The fan with `badge` (an SF Symbol name) cut out of a small disc in its corner; just the fan
    /// when `badge` is nil.
    static func image(badge: String?, description: String) -> NSImage? {
        guard let base = NSImage(systemSymbolName: baseSymbol, accessibilityDescription: description) else { return nil }
        guard let badge,
              let symbol = NSImage(systemSymbolName: badge, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 6, weight: .heavy)) else {
            base.isTemplate = true
            return base
        }
        let b = base.size
        let d = badgeSize
        let gap: CGFloat = 1
        let size = NSSize(width: b.width + 1, height: b.height)
        let disc = NSRect(x: size.width - d, y: 0, width: d, height: d)
        // The symbol, scaled to fit inside the disc.
        let s = symbol.size
        let k = min(1, (d - 2.4) / max(s.width, s.height))
        let sw = s.width * k, sh = s.height * k
        let symbolRect = NSRect(x: disc.midX - sw / 2, y: disc.midY - sh / 2, width: sw, height: sh)
        let image = NSImage(size: size, flipped: false) { _ in
            base.draw(in: NSRect(x: 0, y: 0, width: b.width, height: b.height))
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: disc.insetBy(dx: -gap, dy: -gap)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill()
            NSBezierPath(ovalIn: disc).fill()
            symbol.draw(in: symbolRect, from: .zero, operation: .destinationOut, fraction: 1)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}
