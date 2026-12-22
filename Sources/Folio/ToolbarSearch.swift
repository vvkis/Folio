import AppKit
import SwiftUI

@MainActor final class SearchSession: ObservableObject {
    @Published var revision = 0
    @Published var text: String
    @Published var results = [SearchHit]()
    @Published var selected: String?
    init(_ text: String) { self.text = text }
    var choice: SearchHit? { results.first { $0.path == selected } }

    func change(_ value: String) {
        guard text != value else { return }
        selected = nil
        results = []
        text = value
    }
}

extension Browser {
    func searchContainer(_ content: NSView, radius: CGFloat) -> NSView {
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            glass.contentView = content
            return glass
        }
        let background = NSVisualEffectView()
        background.material = .popover
        background.wantsLayer = true
        background.layer?.cornerRadius = radius
        background.layer?.masksToBounds = true
        content.frame = background.bounds
        content.autoresizingMask = [.width, .height]
        background.addSubview(content)
        return background
    }

    func setupSearch() {
        searchHint.textColor = .tertiaryLabelColor
        searchHint.alignment = .right
        searchButton.title = " 搜索"
        searchButton.font = .systemFont(ofSize: 14)
        searchButton.imagePosition = .imageLeading
        searchButton.contentTintColor = .labelColor
        searchButton.alignment = .left
        lens.image = symbol("magnifyingglass", "搜索", 14)
        lens.contentTintColor = .labelColor
        closeFilter.contentTintColor = .secondaryLabelColor
        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.font = .systemFont(ofSize: 14)
        search.usesSingleLineMode = true
        search.delegate = self
        search.setAccessibilityLabel("搜索文件名")
        scope.target = self
        scope.action = #selector(changeScope)
        scope.selectedSegment = 0
        scope.setAccessibilityLabel("搜索范围")
        for view in [lens, search, scope, closeFilter, searchHint, searchButton] as [NSView] {
            searchContent.addSubview(view)
        }
    }

    func layoutSearch(width w: CGFloat, height h: CGFloat, start: CGFloat) {
        let expanded = current.searching
        let available = w - start - 16
        let width: CGFloat = expanded ? min(530, max(365, (available * 0.52).rounded())) : min(184, max(108, available - 555))
        let x = w - 16 - width
        searchSurface.box(x, 11, width, 38)
        searchButton.isHidden = expanded
        searchButton.box(12, 0, width - 12, 38)
        searchHint.isHidden = expanded
        searchHint.box(width - 46, 10, 32, 18)
        for v in [search, scope, closeFilter, lens] as [NSView] { v.isHidden = !expanded }
        if expanded {
            lens.box(12, 9, 18, 20)
            search.box(35, 9, width - 237, 20)
            scope.box(width - 198, 4, 162, 30)
            closeFilter.box(width - 34, 4, 29, 30)
        }
        // Drop secondary controls as space narrows, keeping the navigation and search targets fixed.
        var right = x - 8
        let compact = right - start < 540
        for (i, size) in [(4, 86), (3, 120), (2, 46), (1, 162)] {
            let view = toolSurfaces[i]
            view.isHidden = compact && (i == 2 || i == 3 || right - start < CGFloat(size + 130))
            guard !view.isHidden else { continue }
            right -= CGFloat(size)
            view.box(right, 11, CGFloat(size), 38)
            right -= 8
        }
        title.box(start + 96, 18, max(0, right - start - 100), 25)
        title.isHidden = title.frame.width < 40
        layoutResults()
    }

    func layoutResults() {
        guard let panel = resultsPanel, let global else { return }
        let width = max(510, searchSurface.frame.width)
        let rows = min(7, max(3, global.results.count))
        let height = min(canvas.bounds.height - 76, 142 + CGFloat(rows * 47))
        panel.box(searchSurface.frame.maxX - width, 56, width, height)
    }

    func syncSearch() {
        let pane = current
        guard searchOwner !== pane || pane.searching != searchButton.isHidden else { return }
        if let previous = searchOwner, previous !== pane, previous.query.isEmpty { previous.searching = false }
        removeResults()
        searchOwner = pane
        search.stringValue = pane.query
        scope.selectedSegment = 0
        search.placeholderString = "按名称筛选"
        resize()
    }

    private func removeResults() {
        resultsPanel?.removeFromSuperview()
        resultsPanel = nil
        global = nil
    }

    @objc func changeScope() { beginSearch(all: scope.selectedSegment == 1) }
    func globalSearch() { beginSearch(all: true) }

    func beginSearch(all: Bool) {
        let pane = current
        let text = search.stringValue
        pane.searching = true
        searchOwner = pane
        scope.selectedSegment = all ? 1 : 0
        search.placeholderString = all ? "搜索这台 Mac" : "按名称筛选"
        if all, global == nil {
            let session = SearchSession(text)
            global = session
            let body = NSHostingView(rootView: SearchPanel(browser: self, pane: pane, session: session))
            body.sizingOptions = []
            let panel = searchContainer(body, radius: 18)
            resultsPanel = panel
            canvas.addSubview(panel)
        } else if !all { removeResults() }
        resize()
        applySearch()
        window.makeFirstResponder(search)
        search.currentEditor()?.selectedRange = NSRange(location: text.utf16.count, length: 0)
    }

    func endSearch() {
        current.searching = false
        removeResults()
        search.stringValue = ""
        applySearch()
        focus(preferences.active)
    }

    func controlTextDidChange(_ obj: Notification) { applySearch() }

    func applySearch() {
        global?.change(search.stringValue)
        let query = global == nil ? search.stringValue : ""
        if current.query != query {
            current.query = query
            current.render()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        guard let global else {
            guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
            focus(preferences.active)
            return true
        }
        switch command {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            let items = global.results
            guard !items.isEmpty else { return true }
            let i = items.firstIndex { $0.path == global.selected } ?? 0
            let step = command == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            global.selected = items[max(0, min(items.count - 1, i + step))].path
        case #selector(NSResponder.insertNewline(_:)):
            if let choice = global.choice { revealResult(choice) }
        default: return false
        }
        return true
    }

    func revealResult(_ item: SearchHit) {
        endSearch()
        current.navigate(Location(path: item.folder ? item.path : item.parent), reveal: item.folder ? nil : item.path)
    }
}
