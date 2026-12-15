import AppKit

extension Browser {
    func refreshColumns() {
        panes.forEach { $0.needsLayout = true }
        saveSoon()
    }
}

extension Pane {
    var fileLayout: ListLayout {
        if !query.isEmpty { return filteredLayout ?? browser.preferences.defaultListLayout ?? ListLayout() }
        return browser.preferences.columns(at: here)
    }

    func saveLayout(_ layout: ListLayout?) {
        if !query.isEmpty {
            filteredLayout = layout
            needsLayout = true
            return
        }
        browser.preferences.setColumns(layout, at: here)
        browser.refreshColumns()
    }

    func layoutFileColumns() {
        guard let header = list.headerView as? FileHeaderView, !header.trackingColumns else { return }
        let width = listScroll.contentSize.width
        guard width > 0 else { return }
        let layout = fileLayout
        if Set(layout.order) == Set(ListLayout.fields), layout.order.count == list.numberOfColumns {
            for (target, field) in layout.order.enumerated() {
                let current = list.column(withIdentifier: .init(field.rawValue))
                if current >= 0 && current != target { list.moveColumn(current, toColumn: target) }
            }
        }
        // Full-width AppKit headers add outside padding beyond the intercell spacing.
        var remaining = width - 7
        for column in list.tableColumns {
            guard let field = Field(rawValue: column.identifier.rawValue) else { continue }
            let hide = field == .date && width < 430 || field == .size && (!options.sizes || width < 240)
            if column.isHidden != hide { column.isHidden = hide }
            guard !hide else { continue }
            remaining -= list.intercellSpacing.width
            if field != .name {
                let preferred = max(column.minWidth, layout.width(field, fullDates: browser.showsFullDates))
                if column.width != preferred { column.width = preferred }
                remaining -= preferred
            }
        }
        // Name absorbs extra space. Keep explicit fitted widths when the pane gets narrower.
        if let name = list.outlineTableColumn {
            let target = max(layout.width(.name), remaining)
            if name.width != target { name.width = target }
        }
    }

    func fitFileColumns(_ columns: [NSTableColumn]) {
        let range = list.rows(in: list.visibleRect)
        var layout = fileLayout
        for column in columns {
            let key = column.identifier.rawValue
            let font = key == Field.name.rawValue ? NSFont.systemFont(ofSize: 13)
                : NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            var width = column.minWidth
            for row in range.location..<NSMaxRange(range) {
                guard let node = list.item(atRow: row) as? Node else { continue }
                let text: String
                var padding: CGFloat = 18
                switch key {
                case Field.name.rawValue:
                    text = node.entry.name
                    padding = 65 + CGFloat(list.level(forRow: row)) * list.indentationPerLevel
                case Field.date.rawValue:
                    text = browser.fileDates.labels(node.entry.modified).display(full: browser.showsFullDates)
                default: text = sizeText(node)
                }
                width = max(width, ceil((text as NSString).size(withAttributes: [.font: font]).width) + padding)
            }
            layout.widths[key] = range.length > 0 ? width : nil
        }
        saveLayout(layout)
    }
}

final class FileHeaderView: NSTableHeaderView {
    weak var pane: Pane?
    private var resize: (left: NSTableColumn, right: NSTableColumn, x: CGFloat, width: CGFloat, total: CGFloat)?
    private var press: (index: Int, x: CGFloat)?
    private var target: Int? { didSet { needsDisplay = true } }
    fileprivate var trackingColumns: Bool { resize != nil || press != nil }

    init(_ pane: Pane) {
        self.pane = pane
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: 26))
    }
    required init?(coder: NSCoder) { fatalError() }

    private var columns: [NSTableColumn] { tableView?.tableColumns.filter { !$0.isHidden } ?? [] }
    private func boundary(_ column: NSTableColumn) -> CGFloat {
        guard let tableView else { return 0 }
        return headerRect(ofColumn: tableView.column(withIdentifier: column.identifier)).maxX
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let press, let target, target >= 0, target != press.index {
            let rect = headerRect(ofColumn: target)
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            rect.fill()
            NSColor.controlAccentColor.setFill()
            NSRect(x: target < press.index ? rect.minX : rect.maxX - 2, y: 2, width: 2, height: bounds.height - 4).fill()
        }
        for column in columns.dropLast() {
            let x = boundary(column)
            NSColor.separatorColor.setFill()
            NSRect(x: x - 1, y: 6, width: 1, height: bounds.height - 12).fill()
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for col in columns.dropLast() {
            addCursorRect(NSRect(x: boundary(col) - 5, y: 0, width: 10, height: bounds.height), cursor: .resizeLeftRight)
        }
    }

    func cancelTrackingColumns() -> Bool {
        guard trackingColumns else { return false }
        press = nil
        target = nil
        resize = nil
        pane?.needsLayout = true
        return true
    }

    override func mouseDown(with event: NSEvent) {
        guard let pane else { return }
        resize = nil
        press = nil
        target = nil
        let x = convert(event.locationInWindow, from: nil).x
        let shown = columns
        if let i = shown.dropLast().firstIndex(where: { abs(boundary($0) - x) <= 5 }) {
            let left = shown[i], right = shown[i + 1]
            if event.clickCount == 2 { pane.fitFileColumns([left]); return }
            resize = (left, right, event.locationInWindow.x, left.width, left.width + right.width)
            return
        }
        let index = column(at: convert(event.locationInWindow, from: nil))
        guard pane.list.tableColumns.indices.contains(index) else { return }
        press = (index, event.locationInWindow.x)
    }

    override func mouseDragged(with event: NSEvent) {
        if let press {
            if target != nil || abs(event.locationInWindow.x - press.x) >= 5 {
                autoscroll(with: event)
                let point = convert(event.locationInWindow, from: nil)
                target = bounds.insetBy(dx: 0, dy: -20).contains(point) ? column(at: point) : -1
            }
            return
        }
        guard let r = resize else { return }
        let width = min(r.total - r.right.minWidth, max(r.left.minWidth, r.width + event.locationInWindow.x - r.x))
        r.left.width = width
        r.right.width = r.total - width
    }

    override func mouseUp(with event: NSEvent) {
        guard let pane else { return }
        if let start = press {
            let end = target
            press = nil
            target = nil
            let columns = pane.list.tableColumns
            guard columns.indices.contains(start.index) else { return }
            if let end, columns.indices.contains(end), start.index != end {
                var layout = pane.fileLayout
                var order = columns.compactMap { Field(rawValue: $0.identifier.rawValue) }
                let moved = order.remove(at: start.index)
                order.insert(moved, at: end)
                layout.order = order
                pane.saveLayout(layout)
            } else if end == nil, column(at: convert(event.locationInWindow, from: nil)) == start.index {
                pane.outlineView(pane.list, didClick: columns[start.index])
            }
            return
        }
        guard let r = resize else { return }
        resize = nil
        if r.width != r.left.width {
            var layout = pane.fileLayout
            for column in [r.left, r.right] {
                let key = column.identifier.rawValue
                layout.widths[key] = key == Field.name.rawValue ? nil : column.width
            }
            pane.saveLayout(layout)
        }
        window?.invalidateCursorRects(for: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let pane else { return nil }
        let menu = NSMenu()
        let index = column(at: convert(event.locationInWindow, from: nil))
        if pane.list.tableColumns.indices.contains(index) {
            let col = pane.list.tableColumns[index]
            menu.addItem(ActionItem("适配“\(col.identifier.rawValue)”列宽") { [weak pane] in pane?.fitFileColumns([col]) })
        }
        let shown = columns
        menu.addItem(ActionItem("适配所有可见列") { [weak pane] in pane?.fitFileColumns(shown) })
        menu.addItem(.separator())
        if pane.query.isEmpty && pane.browser.preferences.rememberColumns != false {
            menu.addItem(ActionItem("将列布局设为全局默认") { [weak pane] in
                guard let pane else { return }
                pane.browser.preferences.defaultListLayout = pane.fileLayout
                pane.browser.refreshColumns()
            })
            menu.addItem(ActionItem("恢复继承的列布局") { [weak pane] in pane?.saveLayout(nil) })
        }
        menu.addItem(ActionItem("恢复初始列布局") { [weak pane] in pane?.saveLayout(ListLayout()) })
        return menu
    }
}
