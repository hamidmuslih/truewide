import AppKit

/// Shared metrics so custom rows line up with standard menu items that carry an icon.
enum MenuStyle {
    static let width: CGFloat = 300
    static let inset: CGFloat = 14
    static let iconSize: CGFloat = 16
    static let gap: CGFloat = 5
    static var textX: CGFloat { inset + iconSize + gap }

    static func symbol(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))
    }

    /// "Title" followed by a quieter value, for items that open a submenu.
    static func titled(_ title: String, value: String) -> NSAttributedString {
        let s = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        s.append(NSAttributedString(string: "   " + value, attributes: [
            .font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return s
    }

    /// A small picture of a split layout: one rounded bar per screen, widths to scale.
    static func layoutGlyph(_ fractions: [Double]) -> NSImage {
        let size = NSSize(width: 26, height: 12), gap: CGFloat = 1.5
        let img = NSImage(size: size, flipped: false) { rect in
            let usable = rect.width - gap * CGFloat(fractions.count - 1)
            var x: CGFloat = 0
            NSColor.black.setFill()
            for f in fractions {
                let w = usable * CGFloat(f)
                NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: w, height: rect.height), xRadius: 2, yRadius: 2).fill()
                x += w + gap
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    return l
}

/// Display name with a coloured status line underneath.
final class HeaderRow: NSView {
    init(name: String, status: String, statusColor: NSColor, detail: String?, note: String?) {
        let height: CGFloat = note == nil ? 46 : 62
        super.init(frame: NSRect(x: 0, y: 0, width: MenuStyle.width, height: height))
        autoresizingMask = [.width]

        let icon = NSImageView(frame: NSRect(x: MenuStyle.inset - 2, y: height - 37, width: 26, height: 26))
        icon.image = MenuStyle.symbol("display", size: 19, weight: .medium)
        icon.contentTintColor = .secondaryLabelColor
        addSubview(icon)

        let x = MenuStyle.inset + 32
        let title = label(name, size: 13, weight: .semibold)
        title.frame = NSRect(x: x, y: height - 26, width: MenuStyle.width - x - MenuStyle.inset, height: 17)
        title.autoresizingMask = [.width]
        addSubview(title)

        let dot = NSView(frame: NSRect(x: x + 1, y: height - 39, width: 7, height: 7))
        dot.wantsLayer = true
        dot.layer?.backgroundColor = statusColor.cgColor
        dot.layer?.cornerRadius = 3.5
        addSubview(dot)

        let line = detail.map { "\(status)  ·  \($0)" } ?? status
        let sub = label(line, size: 11, color: .secondaryLabelColor)
        sub.frame = NSRect(x: x + 13, y: height - 43, width: MenuStyle.width - x - 13 - MenuStyle.inset, height: 14)
        sub.autoresizingMask = [.width]
        addSubview(sub)

        if let note {
            let n = label(note, size: 11, color: .tertiaryLabelColor)
            n.frame = NSRect(x: x, y: 6, width: MenuStyle.width - x - MenuStyle.inset, height: 14)
            n.autoresizingMask = [.width]
            addSubview(n)
            toolTip = note
        }
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// A row with an icon, a title and a real switch. Clicking anywhere on the row flips it.
final class SwitchRow: NSView {
    private let toggle = NSSwitch()
    private let handler: (Bool) -> Void

    init(title: String, symbol: String, isOn: Bool, handler: @escaping (Bool) -> Void) {
        self.handler = handler
        let height: CGFloat = 30
        super.init(frame: NSRect(x: 0, y: 0, width: MenuStyle.width, height: height))
        autoresizingMask = [.width]

        let icon = NSImageView(frame: NSRect(x: MenuStyle.inset, y: (height - MenuStyle.iconSize) / 2, width: MenuStyle.iconSize, height: MenuStyle.iconSize))
        icon.image = MenuStyle.symbol(symbol)
        icon.contentTintColor = .labelColor
        addSubview(icon)

        let text = label(title, size: NSFont.menuFont(ofSize: 0).pointSize)
        text.font = .menuFont(ofSize: 0)
        text.frame = NSRect(x: MenuStyle.textX, y: (height - 17) / 2, width: 180, height: 17)
        addSubview(text)

        toggle.controlSize = .small
        toggle.state = isOn ? .on : .off
        toggle.target = self
        toggle.action = #selector(switched)
        toggle.sizeToFit()
        toggle.frame.origin = NSPoint(x: MenuStyle.width - MenuStyle.inset - toggle.frame.width, y: (height - toggle.frame.height) / 2)
        toggle.autoresizingMask = [.minXMargin]
        addSubview(toggle)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func switched() { handler(toggle.state == .on) }

    override func mouseUp(with event: NSEvent) {
        toggle.state = toggle.state == .on ? .off : .on
        switched()
    }
}

extension NSMenuItem {
    static func row(_ view: NSView) -> NSMenuItem {
        let i = NSMenuItem()
        i.view = view
        return i
    }

    @discardableResult
    func icon(_ name: String) -> NSMenuItem {
        image = MenuStyle.symbol(name)
        return self
    }
}
