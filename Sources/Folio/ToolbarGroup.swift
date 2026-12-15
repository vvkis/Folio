import AppKit

/// Separate hit targets inside one glass capsule. Hover and selection only
/// affect the button under the pointer, while the window is active.
final class ToolbarButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovering = false { didSet { needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let active = state == .on
        let pressed = isHighlighted && isEnabled
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink: NSColor = dark ? .white : .black
        let tint = isEnabled ? ink : ink.withAlphaComponent(0.38)
        if active || pressed || (hovering && isEnabled) {
            NSColor.labelColor.withAlphaComponent(pressed ? 0.22 : active ? 0.13 : 0.08).setFill()
            let rect = bounds.insetBy(dx: 1, dy: 3)
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        }
        guard let image else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                       .foregroundColor: tint]
        let text = title as NSString
        let size = text.size(withAttributes: attributes)
        let gap: CGFloat = title.isEmpty ? 0 : 4
        let x = floor((bounds.width - image.size.width - size.width - gap) / 2)
        let icon = image.withSymbolConfiguration(.init(paletteColors: [ink]))
        icon?.isTemplate = false
        (icon ?? image).draw(in: NSRect(x: x, y: floor((bounds.height - image.size.height) / 2),
                             width: image.size.width, height: image.size.height),
                  from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.38, respectFlipped: true, hints: nil)
        text.draw(at: NSPoint(x: x + image.size.width + gap, y: floor((bounds.height - size.height) / 2)),
                  withAttributes: attributes)
    }
}

final class ToolbarGroup: NSView {
    private(set) var buttons = [ToolbarButton]()
    var selectedSegment = -1
    var selection: Int = -1 {
        didSet {
            guard selection != oldValue else { return }
            for (index, button) in buttons.enumerated() {
                button.state = index == selection ? .on : .off
            }
            needsDisplay = true
        }
    }
    private var action: ((Int) -> Void)?
    func configure(_ items: [(String, String)], action: @escaping (Int) -> Void) {
        self.action = action
        for (index, item) in items.enumerated() {
            let button = ToolbarButton()
            button.isBordered = false
            button.title = ""
            button.image = symbol(item.0, item.1, 17)
            button.setAccessibilityLabel(item.1)
            button.toolTip = item.1
            button.target = self
            button.action = #selector(press(_:))
            button.tag = index
            buttons.append(button)
            addSubview(button)
        }
    }
    @objc private func press(_ sender: ToolbarButton) {
        selectedSegment = sender.tag
        action?(sender.tag)
    }
    override func layout() {
        super.layout()
        guard !buttons.isEmpty else { return }
        let unit = (bounds.width - 6 - (buttons[0].title.isEmpty ? 0 : 34)) / CGFloat(buttons.count)
        var x: CGFloat = 3
        for button in buttons {
            let width = unit + (button.title.isEmpty ? 0 : 34)
            button.box(x, 0, width, bounds.height)
            x += width
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.18).setStroke()
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 18.5, yRadius: 18.5)
        outline.lineWidth = 0.75
        outline.stroke()
        NSColor.labelColor.withAlphaComponent(0.23).setFill()
        for button in buttons.dropFirst() where button.tag != selection && button.tag - 1 != selection {
            NSRect(x: floor(button.frame.minX), y: 11, width: 1, height: bounds.height - 22).fill()
        }
    }
}

/// One shared, non-interactive hint for the window toolbar. Disabled buttons
/// also track the pointer so they can explain what would enable them.
final class ToolbarHint: NSVisualEffectView {
    private let caption = label("", 12, .medium)
    private var targets = [NSTrackingArea: NSView]()
    private weak var current: NSView?
    private var pending: DispatchWorkItem?

    init() {
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.cgColor
        isHidden = true
        caption.lineBreakMode = .byClipping
        caption.alignment = .center
        addSubview(caption)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func track(_ view: NSView, _ text: String) {
        view.toolTip = nil
        view.setAccessibilityHelp(text)
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow],
                                  owner: self)
        targets[area] = view
        view.addTrackingArea(area)
    }
    override func mouseEntered(with event: NSEvent) {
        guard let area = event.trackingArea, let view = targets[area] else { return }
        present(for: view)
    }
    override func mouseExited(with event: NSEvent) {
        if let area = event.trackingArea, targets[area] === current { dismiss() }
    }
    func dismiss() {
        pending?.cancel()
        pending = nil
        current = nil
        isHidden = true
    }
    func present(for view: NSView) {
        dismiss()
        current = view
        let job = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, self.current === view, !view.isHiddenOrHasHiddenAncestor,
                  let canvas = self.superview, let text = view.accessibilityHelp() else { return }
            self.caption.stringValue = text
            let anchor = view.convert(view.bounds, to: canvas)
            let width = min(canvas.bounds.width - 16, ceil(self.caption.attributedStringValue.size().width) + 32)
            let x = min(canvas.bounds.width - width - 8, max(8, anchor.midX - width / 2))
            self.box(round(x), 54, width, 28)
            self.caption.box(10, 6, width - 20, 16)
            canvas.addSubview(self, positioned: .above, relativeTo: nil)
            self.isHidden = false
        }
        pending = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: job)
    }
}
