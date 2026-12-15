import AppKit
import Quartz

final class BrowserWindow: NSWindow {
    weak var quickLook: Preview?
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { quickLook != nil }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = quickLook
        panel.delegate = quickLook
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

// One item at a time, as in Finder. Moving the selection drives the panel,
// so Quick Look never requests unselected files from an SSH server.
@MainActor
final class Preview: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private weak var pane: Pane?
    private weak var panel: QLPreviewPanel?
    private var transfer: Task<Void, Never>?
    private var ticket = UUID()
    private var spaceDownAt: TimeInterval?
    private static let holdDuration: TimeInterval = 0.30
    private var temporary: URL?
    private var item: NSURL?
    private var node: Node?
    private let downloading = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 430, height: 134),
        styleMask: [.titled], backing: .buffered, defer: false)
    private let info = label("", 13)
    private let progress = NSProgressIndicator()
    var visible: Bool { panel?.isVisible == true || downloading.isVisible }
    var currentURL: URL? { item as URL? }

    override init() {
        super.init()
        downloading.isReleasedWhenClosed = false
        downloading.title = "正在下载预览"
        downloading.isFloatingPanel = true
        let cancel = NSButton(title: "取消下载", target: self, action: #selector(dismiss))
        cancel.keyEquivalent = "\u{1b}"
        cancel.box(310, 13, 100, 30)
        progress.box(20, 54, 390, 20)
        info.box(20, 87, 390, 24)
        for v in [info, progress, cancel] as [NSView] { downloading.contentView?.addSubview(v) }
    }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { item == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { item }
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        guard let p = pane, let window = p.window, let node else { return .zero }
        var source: NSView?
        if p.options.mode == .list {
            let row = p.list.row(forItem: node)
            if row >= 0 {
                let nameIndex = p.list.column(withIdentifier: .init(Field.name.rawValue))
                source = (p.list.view(atColumn: nameIndex, row: row, makeIfNecessary: false) as? FileCell)?.icon
            }
        } else if p.options.mode == .columns {
            if let col = p.columns.first(where: { $0.items.contains(node) }),
                let i = col.items.firstIndex(of: node)
            {
                source = (col.table.view(atColumn: 0, row: i, makeIfNecessary: false) as? FileCell)?.icon
            }
        } else if let i = p.visible.firstIndex(of: node) {
            source = (p.grid.item(at: IndexPath(item: i, section: 0)) as? Tile)?.icon
        }
        guard let source, !source.visibleRect.isEmpty else { return .zero }
        return window.convertToScreen(source.convert(source.bounds, to: nil))
    }
    func show(_ p: Pane, _ next: Node) {
        clear()
        pane = p
        node = next
        let entry = next.entry
        if entry.location.server == nil {
            present(URL(fileURLWithPath: entry.location.path))
            return
        }
        guard let remote = p.remote, !entry.folder, !entry.link else {
            dismiss()
            p.notice = "仅支持预览远程普通文件"
            p.updateBanner()
            return
        }
        panel?.orderOut(nil)
        let token = ticket
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent(entry.name)
        temporary = directory
        progress.isIndeterminate = entry.bytes == nil
        progress.maxValue = Double(max(1, entry.bytes ?? 1))
        progress.doubleValue = 0
        progress.startAnimation(nil)
        info.stringValue = entry.name + " · " + entry.displaySize
        downloading.center()
        downloading.makeKeyAndOrderFront(nil)
        transfer = Task { [self] in
            do {
                try Task.checkCancellation()
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try await remote.download(entry, to: file) { bytes in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.ticket == token, self.downloading.isVisible else { return }
                        self.progress.doubleValue = Double(bytes)
                        self.info.stringValue =
                            entry.name + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                            + " / " + entry.displaySize
                    }
                }
                guard token == ticket else { return }
                downloading.orderOut(nil)
                progress.stopAnimation(nil)
                p.window?.makeKeyAndOrderFront(nil)
                present(file)
            } catch {
                guard token == ticket else { return }
                dismiss()
                p.notice = error.localizedDescription
                p.updateBanner()
            }
        }
    }

    private func present(_ url: URL) {
        pane?.window?.makeMain()
        item = url as NSURL
        guard let shared = QLPreviewPanel.shared() else { return }
        panel = shared
        shared.updateController()
        shared.reloadData()
        shared.makeKeyAndOrderFront(nil)
    }

    private func clear() {
        ticket = UUID()
        transfer?.cancel()
        transfer = nil
        progress.stopAnimation(nil)
        downloading.orderOut(nil)
        item = nil
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
        temporary = nil
    }

    func startSpacePreview(_ pane: Pane, _ selected: Node, at timestamp: TimeInterval) {
        spaceDownAt = timestamp
        show(pane, selected)
    }

    // The key can go down in the browser and come up in Quick Look or the
    // download panel. Keep the press alive when arrow keys change the item.
    func releaseSpace(_ event: NSEvent) -> Bool {
        guard event.keyCode == 49, let start = spaceDownAt else { return false }
        spaceDownAt = nil
        if event.timestamp - start >= Self.holdDuration { dismiss() }
        return true
    }

    func cancelHeldSpace() {
        if spaceDownAt != nil { dismiss() }
    }

    func handles(_ e: NSEvent) -> Bool {
        guard visible, e.type == .keyDown, let pane,
            e.window === panel || e.window === downloading || e.window === pane.window,
            e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return false }
        if e.window?.firstResponder is NSTextView && e.window === pane.window { return false }
        switch e.keyCode {
        case 49:
            if !e.isARepeat { dismiss() }
        case 53: dismiss()
        case 123...126:
            guard let node else { return true }
            let entries = pane.itemsForPreview(node)
            guard let i = entries.firstIndex(of: node) else { return true }
            var step = 1
            if pane.options.mode == .icons && e.keyCode >= 125 {
                step = max(
                    1,
                    Int(
                        (pane.grid.bounds.width - 12 + pane.flow.minimumInteritemSpacing)
                            / (pane.flow.itemSize.width + pane.flow.minimumInteritemSpacing)))
            }
            let next = i + ([123, 126].contains(e.keyCode) ? -step : step)
            if entries.indices.contains(next) {
                let target = entries[next]
                pane.selectForPreview(target)
                if self.node !== target { show(pane, target) }
            }
        default: return false
        }
        return true
    }
    func selectionChanged(_ p: Pane, _ selected: Node?) {
        guard visible, p.focused, let selected, node !== selected else { return }
        show(p, selected)
    }
    func invalidate(_ p: Pane) { if pane === p { dismiss() } }
    @objc func dismiss() {
        spaceDownAt = nil
        if panel?.isVisible == true { panel?.close() }
        clear()
        node = nil
        pane = nil
    }
    func windowWillClose(_ notification: Notification) {
        if (notification.object as? QLPreviewPanel) === panel {
            spaceDownAt = nil
            clear()
            node = nil
            pane = nil
        }
    }
}

extension Pane {
    func selectForPreview(_ target: Node) {
        rendering = true
        if options.mode == .list {
            list.selectRowIndexes([list.row(forItem: target)], byExtendingSelection: false)
        } else if options.mode != .columns, let i = visible.firstIndex(of: target) {
            grid.selectionIndexPaths = [IndexPath(item: i, section: 0)]
        }
        rendering = false
        pick(target)
    }
}
extension Pane {
    func itemsForPreview(_ node: Node) -> [Node] {
        if options.mode == .list {
            return (0..<list.numberOfRows).compactMap { list.item(atRow: $0) as? Node }
        }
        if options.mode == .columns {
            return columns.first { $0.items.contains(node) }?.items ?? [node]
        }
        return visible
    }
}
