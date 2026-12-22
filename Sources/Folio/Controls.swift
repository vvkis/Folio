import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

class Flipped: NSView {
    override var isFlipped: Bool { true }
}
extension NSView {
    func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        frame = NSRect(x: x, y: y, width: max(0, width), height: max(0, height))
    }
    func paint(_ color: NSColor, _ radius: CGFloat = 0) {
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
    }
}

@MainActor func label(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSTextField {
    let view = NSTextField(labelWithString: text)
    view.font = .systemFont(ofSize: size, weight: weight)
    view.lineBreakMode = .byTruncatingMiddle
    view.maximumNumberOfLines = 1
    return view
}

@MainActor func symbol(_ name: String, _ hint: String, _ size: CGFloat = 16) -> NSImage {
    let icon = NSImage(systemSymbolName: name, accessibilityDescription: hint) ?? NSImage()
    return icon.withSymbolConfiguration(.init(pointSize: size, weight: .medium)) ?? icon
}

final class Button: NSButton {
    var actionBlock: () -> Void = {}
    convenience init(_ icon: String, _ hint: String, _ block: @escaping () -> Void) {
        self.init(frame: .zero)
        isBordered = false
        image = symbol(icon, hint, 14)
        toolTip = hint
        setAccessibilityLabel(hint)
        actionBlock = block
        target = self
        action = #selector(runAction)
        focusRingType = .none
    }
    convenience init(text: String, _ block: @escaping () -> Void) {
        self.init("", text, block)
        title = text
        image = nil
        font = .systemFont(ofSize: 13)
        sizeToFit()
    }
    @objc func runAction() { actionBlock() }
}

final class ActionItem: NSMenuItem {
    private var block: () -> Void = {}
    convenience init(_ title: String, key: String = "", checked: Bool = false, action: @escaping () -> Void) {
        self.init(title: title, action: #selector(runAction), keyEquivalent: key)
        target = self
        block = action
        state = checked ? .on : .off
    }
    @objc func runAction() { block() }
}

@MainActor final class Thumbnail {
    private static let cache = NSCache<NSString, NSImage>()
    private var request: QLThumbnailGenerator.Request?
    init(_ entry: Entry, _ size: CGFloat, in view: NSImageView) {
        let type: UTType = entry.folder ? .folder : (UTType(filenameExtension: entry.ext) ?? .data)
        view.image = NSWorkspace.shared.icon(for: type)
        view.imageScaling = .scaleProportionallyUpOrDown
        guard !entry.placeholder, !entry.folder, !entry.link, entry.location.server == nil else { return }
        if size <= 32 && !type.conforms(to: .image) && !type.conforms(to: .movie) { return }
        let url = URL(fileURLWithPath: entry.location.path)
        let key = "\(url.path)-\(entry.identity)-\(entry.modified?.timeIntervalSince1970 ?? 0)-\(size)"
        if let cached = Self.cache.object(forKey: key as NSString) {
            view.image = cached
            return
        }
        let req = QLThumbnailGenerator.Request(
            fileAt: url, size: NSSize(width: size, height: size),
            scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .thumbnail)
        request = req
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { [weak self, weak view] result, _ in
            DispatchQueue.main.async {
                guard let self, self.request != nil, let image = result?.nsImage else { return }
                Self.cache.totalCostLimit = 72 * 1024 * 1024
                Self.cache.setObject(image, forKey: key as NSString, cost: Int(size * size * 16))
                view?.image = image
                self.request = nil
            }
        }
    }
    func cancel() {
        if let request { QLThumbnailGenerator.shared.cancel(request) }
        request = nil
    }
    deinit { if let request { QLThumbnailGenerator.shared.cancel(request) } }
}

final class FileCell: NSTableCellView {
    let icon = NSImageView()
    let text = label("", 13)
    var preview: Thumbnail?
    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(icon)
        addSubview(text)
        textField = text
        imageView = icon
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let edge = min(24, bounds.height - 5)
        icon.box(0, (bounds.height - edge) / 2, edge, edge)
        text.box(edge + 6, floor((bounds.height - 17) / 2), bounds.width - edge - 7, 17)
    }
    func show(_ node: Node, query: String) {
        icon.alphaValue = node.entry.hidden ? 0.5 : 1
        text.showName(node.entry.name, query: query)
        toolTip = node.entry.name
        preview = Thumbnail(node.entry, 32, in: icon)
    }
}

final class Tile: NSCollectionViewItem {
    let canvas = Flipped()
    let icon = NSImageView()
    let name = label("", 12)
    let sizeLabel = label("", 11)
    var preview: Thumbnail?
    override func loadView() {
        view = canvas
        for child in [icon, name, sizeLabel] { canvas.addSubview(child) }
        name.alignment = .center
        sizeLabel.alignment = .center
    }
    override var isSelected: Bool { didSet { highlight() } }
    weak var pane: Pane?
    func highlight() {
        let active = pane?.focused == true && isSelected
        canvas.paint(active ? .systemBlue : isSelected ? .unemphasizedSelectedContentBackgroundColor : .clear, 7)
        name.textColor = active ? .white : .labelColor
        sizeLabel.textColor = active ? .white : .secondaryLabelColor
    }
    func show(_ node: Node, _ pane: Pane) {
        self.pane = pane
        let strip = pane.options.mode == .gallery
        let edge = strip ? CGFloat(42) : pane.options.edge
        let width = pane.flow.itemSize.width
        icon.box((width - edge) / 2, 4, edge, edge)
        name.box(3, edge + 6, width - 6, 16)
        sizeLabel.box(3, edge + 22, width - 6, 15)
        name.isHidden = strip
        sizeLabel.isHidden = !pane.options.sizes || strip
        icon.alphaValue = node.entry.hidden ? 0.5 : 1
        name.showName(node.entry.name, query: pane.query)
        view.toolTip = node.entry.name
        if !sizeLabel.isHidden { sizeLabel.stringValue = pane.sizeText(node) }
        preview = Thumbnail(node.entry, edge, in: icon)
        highlight()
    }
}

@MainActor final class Column: NSObject, NSTableViewDelegate, NSTableViewDataSource {
    let scroll = NSScrollView()
    let table = NSTableView()
    var directory: Location?
    var items = [Node]()
    weak var pane: Pane?
    init(_ pane: Pane) {
        self.pane = pane
        super.init()
        table.menu = pane.list.menu
        scroll.menu = pane.list.menu
        table.headerView = nil
        table.style = .fullWidth
        table.addTableColumn(NSTableColumn(identifier: .init("file")))
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(open)
        table.intercellSpacing = .zero
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .lineBorder
    }
    @objc func open() { if items.indices.contains(table.clickedRow) { pane?.enter(items[table.clickedRow]) } }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("branch")
        let view = table.makeView(withIdentifier: id, owner: self) as? FileCell ?? FileCell(frame: .zero)
        view.identifier = id
        view.show(items[row], query: directory == pane?.here ? pane?.query ?? "" : "")
        return view
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        if items.indices.contains(table.selectedRow) { pane?.pick(items[table.selectedRow]) }
    }
}

final class DetailCell: NSTableCellView {
    let detail = label("", 12)
    override init(frame: NSRect) {
        super.init(frame: frame)
        detail.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        detail.alignment = .right
        detail.textColor = .secondaryLabelColor
        textField = detail
        addSubview(detail)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        detail.box(0, floor((bounds.height - 16) / 2), bounds.width - 6, 16)
    }
}

final class SelectionRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected, selectionHighlightStyle != .none else { return }
        if isEmphasized {
            NSColor(srgbRed: 0.13, green: 0.43, blue: 0.80, alpha: 1).setFill()
        } else {
            NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
        }
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 0), xRadius: 5, yRadius: 5).fill()
    }
    static func make(_ table: NSTableView) -> SelectionRow {
        let id = NSUserInterfaceItemIdentifier("selectionRow")
        let row = table.makeView(withIdentifier: id, owner: nil) as? SelectionRow ?? SelectionRow(frame: .zero)
        row.identifier = id
        return row
    }
}

extension Pane {
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        SelectionRow.make(outlineView)
    }
}
extension Column {
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        SelectionRow.make(tableView)
    }
}

// All path segments use the same text metrics and icon center as the navigation buttons.
final class PathButton: NSButton {
    var onPress: () -> Void = {}
    var tint: NSColor = .secondaryLabelColor { didSet { needsDisplay = true } }
    var arrow = false
    init(_ text: String, arrow: Bool = false, action: @escaping () -> Void = {}) {
        super.init(frame: .zero)
        title = text
        self.arrow = arrow
        font = .systemFont(ofSize: 13, weight: .medium)
        isBordered = false
        target = self
        self.action = #selector(press)
        onPress = action
        focusRingType = .none
        setAccessibilityLabel(text)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc func press() { onPress() }
    override var intrinsicContentSize: NSSize {
        let width = (title as NSString).size(withAttributes: [.font: font!]).width
        return NSSize(width: ceil(width) + (arrow ? 24 : 6), height: 28)
    }
    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingMiddle
        let attr: [NSAttributedString.Key: Any] = [.font: font!, .foregroundColor: tint, .paragraphStyle: style]
        let h = ceil((title as NSString).size(withAttributes: attr).height)
        let w = bounds.width - (arrow ? 14 : 0)
        (title as NSString).draw(
            in: NSRect(x: 0, y: floor(bounds.midY - h / 2), width: w, height: h), withAttributes: attr)
        if arrow {
            tint.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 1.4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: NSPoint(x: w + 1, y: bounds.midY - 1.5))
            path.line(to: NSPoint(x: w + 4, y: bounds.midY + 1.5))
            path.line(to: NSPoint(x: w + 7, y: bounds.midY - 1.5))
            path.stroke()
        }
    }
}

final class FileHeader: NSTableHeaderCell {
    override func draw(withFrame frame: NSRect, in view: NSView) {
        NSColor.textBackgroundColor.setFill()
        frame.fill()
        let align = NSMutableParagraphStyle()
        align.alignment = alignment
        align.lineBreakMode = .byTruncatingTail
        let inset: CGFloat = alignment == .right ? 4 : 23
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: align,
        ]
        let box = NSRect(
            x: frame.minX + inset, y: floor(frame.midY - 7.5), width: frame.width - inset - 10, height: 16)
        (stringValue as NSString).draw(in: box, withAttributes: attributes)
    }
}
