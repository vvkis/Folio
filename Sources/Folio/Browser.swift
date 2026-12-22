import AppKit
import SwiftUI

@MainActor
final class Browser: NSObject, NSApplicationDelegate, NSWindowDelegate, NSSplitViewDelegate, NSSearchFieldDelegate
{
    let sessionStore = SessionStore()
    var preferences = Preferences.initial
    var panes = [Pane]()
    lazy var book = WorkspaceBook(preferences)
    let sideState = SidebarState()
    lazy var sidebar = NSHostingView(rootView: Sidebar(browser: self, state: sideState))
    let backing = NSVisualEffectView()
    let navigation = Flipped()
    let toolbarBackground = NSView()
    let sideRule = NSBox()
    var toolSurfaces = [NSView]()
    lazy var toggleSide = Button("sidebar.left", "显示或隐藏侧边栏  ⌃⌘S") { [weak self] in self?.toggleSidebar() }
    var zoomed = false
    var shown: [Int] { preferences.visible(zoom: zoomed) }
    var current: Pane { panes[preferences.active] }
    let window = BrowserWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1280, height: 746),
        styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
        backing: .buffered, defer: false)
    let canvas = Flipped()
    let host = Flipped()
    let title = label("", 17, .semibold)
    let status = label("", 12)
    let count = label("", 12)
    let search = NSTextField()
    let searchContent = Flipped()
    lazy var searchSurface = searchContainer(searchContent, radius: 19)
    let scope = NSSegmentedControl(labels: ["当前文件夹", "所有文件夹"], trackingMode: .selectOne, target: nil, action: nil)
    let lens = NSImageView()
    let searchHint = label("⌘F", 12, .medium)
    lazy var searchButton = Button("magnifyingglass", "搜索 · ⌘F") { [weak self] in self?.beginSearch(all: false) }
    lazy var closeFilter = Button("xmark.circle.fill", "结束搜索 · Esc") { [weak self] in self?.endSearch() }
    var resultsPanel: NSView?
    var global: SearchSession?
    weak var searchOwner: Pane?
    let preview = Preview()
    var settingsWindow: NSWindow?
    var monitor: Any?
    var saveJob: DispatchWorkItem?
    var building = false
    var splits = [String: NSSplitView]()
    let hint = ToolbarHint()
    let history = ToolbarGroup()
    let modes = ToolbarGroup()
    let actions = ToolbarGroup()
    let tools = ToolbarGroup()
    let sort = ToolbarGroup()
    var showHidden: Bool { preferences.showHidden == true }
    lazy var hiddenItem = ActionItem("显示隐藏文件", key: ".") { [weak self] in self?.toggleHidden() }
    lazy var searchIndex = SearchIndex(policy: preferences.indexPolicy ?? IndexPolicy())
    var fileDates = FileDates()
    var testMode = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
            if CommandLine.arguments.contains("--smoke-test") {
                testMode = true
                let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                let sample = base.appendingPathComponent("Tests/Fixtures/Example")
                preferences = Preferences(paths: [
                    sample.path, sample.appendingPathComponent("crates").path,
                    base.appendingPathComponent("docs").path, base.appendingPathComponent("Sources").path,
                ])
                setup()
                Task { await smokeTest() }
                return
            }
        #endif
        preferences = sessionStore.load()
        SizeStore.shared.observeMoves(for: searchIndex)
        setup()
        if let warning = sessionStore.warning {
            let alert = NSAlert()
            alert.messageText = "Folio 配置恢复"
            alert.informativeText = warning
            alert.beginSheetModal(for: window)
        }
    }
    func setup() {
        if let saved = preferences.library, saved.valid {
            book = saved
        }
        preferences.library = nil
        window.quickLook = preview
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.toolbar = NSToolbar(identifier: "FolioTitlebar")
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = false
        window.collectionBehavior = [.fullScreenPrimary, .fullScreenAllowsTiling]
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 660, height: 515)
        window.minFullScreenContentSize = window.minSize
        window.contentView = canvas
        window.center()
        if !testMode { window.setFrameAutosaveName("FolioMain") }
        window.isOpaque = false
        window.backgroundColor = .clear
        sideRule.boxType = .separator
        toolbarBackground.wantsLayer = true
        backing.material = .sidebar
        backing.blendingMode = .behindWindow
        backing.state = .active
        sidebar.sizingOptions = []
        canvas.addSubview(backing)
        canvas.addSubview(toolbarBackground)
        canvas.addSubview(sideRule)
        canvas.addSubview(navigation)
        navigation.addSubview(sidebar)
        canvas.addSubview(toggleSide)
        toggleSide.contentTintColor = .labelColor
        host.paint(.controlBackgroundColor.withAlphaComponent(0.25))
        panes = (0..<4).map { Pane(self, index: $0) }
        if current.here == book.tab.location { current.tabID = book.tab.id }
        window.delegate = self
        watchFileDates()
        setupTools()
        installMenu()
        arrange()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .keyUp]) {
            [weak self] e in
            guard let self else { return e }
            if e.type == .keyUp { return self.preview.releaseSpace(e) ? nil : e }
            self.hint.dismiss()
            if self.handleSettingsEvent(e) { return nil }
            if self.preview.handles(e) { return nil }
            guard e.window === self.window, self.window.attachedSheet == nil else { return e }
            if e.type == .keyDown { return self.handle(e) ? nil : e }
            if self.handleTitleBar(e) { return nil }
            let point = self.canvas.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow
            if e.type == .leftMouseDown || e.type == .rightMouseDown {
                let location = self.canvas.convert(e.locationInWindow, from: nil)
                if self.current.searching, location.y > 53,
                    self.resultsPanel?.frame.contains(location) != true,
                    self.global != nil || self.search.stringValue.isEmpty {
                    self.endSearch()
                }
            }
            var view = self.canvas.hitTest(point)
            while let v = view {
                if let p = v as? Pane {
                    self.focus(p.index)
                    break
                }
                view = v.superview
            }
            return e
        }
        focus(preferences.active)
    }

    // The toolbar extends into the title bar. Leave the traffic lights and
    // controls entirely to AppKit, including the system green-button menu.
    func handleTitleBar(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown else { return false }
        let point = canvas.convert(event.locationInWindow, from: nil)
        guard point.y >= 0, point.y < 54, point.x > 80,
              !([toggleSide, searchSurface] + toolSurfaces).contains(where: {
                  !$0.isHidden && $0.frame.contains(point)
              }) else { return false }
        if event.clickCount == 2 {
            // Zoom fills this desktop, unlike toggleFullScreen which creates a Space.
            if !window.styleMask.contains(.fullScreen) { window.performZoom(nil) }
        } else if !window.styleMask.contains(.fullScreen) {
            window.performDrag(with: event)
        }
        return true
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    func setupTools() {
        func group(_ control: ToolbarGroup, _ items: [(String, String)], _ action: Selector) {
            control.configure(items) { [weak self] _ in
                guard let self else { return }
                NSApp.sendAction(action, to: self, from: nil)
            }
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView()
                glass.cornerRadius = 19
                if #available(macOS 27, *) { glass.effectIsInteractive = true }
                glass.contentView = control
                toolSurfaces.append(glass)
                canvas.addSubview(glass)
            } else {
                toolSurfaces.append(control)
                canvas.addSubview(control)
            }
        }
        group(history, [("chevron.left", "后退"), ("chevron.right", "前进")], #selector(historyClick))
        group(
            modes,
            [
                ("square.grid.2x2", "以图标显示文件"), ("list.bullet", "以列表显示文件详情"), ("rectangle.split.3x1", "分栏浏览子文件夹"),
                ("rectangle.stack", "以画廊方式浏览文件"),
            ], #selector(viewClick))
        group(sort, [("line.3.horizontal.decrease", "选择排序方式和文件夹置顶规则")], #selector(sortClick))
        group(actions, [("doc.text.magnifyingglass", "快速查看 · 空格"), ("terminal.fill", "终端 · ⌃⌥T")], #selector(actionClick))
        actions.buttons[0].title = "预览"
        group(tools, [("eye", "显示隐藏文件 · ⇧⌘."), ("gearshape", "打开 Folio 设置 · ⌘,")], #selector(toolClick))
        setupSearch()
        canvas.addSubview(hint)
        for group in [history, modes, sort, actions, tools] {
            for button in group.buttons { hint.track(button, button.toolTip ?? "") }
        }
        hint.track(toggleSide, "显示或隐藏侧边栏 · ⌃⌘S")
        hint.track(searchButton, "搜索当前文件夹 ⌘F 或所有文件夹 ⇧⌘F")
        hint.track(closeFilter, "结束搜索 · Esc")
        hint.track(scope, "选择搜索范围，所有文件夹使用全局索引")
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = .secondaryLabelColor
        count.textColor = .secondaryLabelColor
        for view in [title, status, count, host, searchSurface] as [NSView] { canvas.addSubview(view) }
        resize()
    }

    func applicationDidResignActive(_ notification: Notification) { preview.cancelHeldSpace() }
    func windowDidResignKey(_ notification: Notification) { hint.dismiss() }
    func resize() {
        hint.dismiss()
        let w = canvas.bounds.width
        let h = canvas.bounds.height
        let side: CGFloat = book.hidden ? 0 : min(212, max(174, w * 0.168)).rounded()
        sidebar.isHidden = book.hidden
        navigation.isHidden = book.hidden
        backing.isHidden = book.hidden
        sideRule.isHidden = book.hidden
        backing.box(0, 0, side, h)
        navigation.box(0, 0, side, h)
        sidebar.box(0, 55, side, h - 61)
        sideRule.box(side - 1, 0, 1, h)
        toolbarBackground.box(side, 0, w - side, h)
        toolbarBackground.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        toggleSide.setAccessibilityHelp(book.hidden ? "显示侧边栏 · ⌃⌘S" : "隐藏侧边栏 · ⌃⌘S")
        toggleSide.box(book.hidden ? 87 : side - 44, 15, 32, 30)
        let start = book.hidden ? 124 : side + 9
        toolSurfaces[0].box(start, 11, 86, 38)
        layoutSearch(width: w, height: h, start: start)
        let top: CGFloat = 60
        host.box(side, top, w - side, h - top - 34)
        host.subviews.first?.frame = host.bounds.insetBy(dx: 9, dy: 5)
        status.box(side + 14, h - 25, w - side - 144, 19)
        count.box(w - 126, h - 25, 112, 19)
        count.alignment = .right
    }
    func windowDidResize(_ notification: Notification) { resize() }

    func arrange() {
        if preferences.layout > 1 && preferences.active >= preferences.layout {
            preferences.active = preferences.layout - 1
        }
        building = true
        defer { building = false }
        for split in splits.values { split.delegate = nil }
        for p in panes {
            p.captureScroll()
            if !shown.contains(p.index) {
                p.watch = nil
                p.cancelSizes()
                preview.invalidate(p)
            }
            p.removeFromSuperview()
            p.autoresizingMask = []
        }
        host.subviews = []
        splits = [:]
        func split(_ name: String, _ first: NSView, _ second: NSView) -> NSSplitView {
            let view = Divider(frame: host.bounds.insetBy(dx: 9, dy: 5))
            view.isVertical = name == "main"
            view.dividerStyle = .thin
            view.addSubview(first)
            view.addSubview(second)
            view.fitPanes()
            splits[name] = view
            view.delegate = self
            return view
        }
        let v = shown.map { panes[$0] }
        let root: NSView
        switch v.count {
        case 1: root = v[0]
        case 2: root = split("main", v[0], v[1])
        case 3: root = split("main", v[0], split("right", v[1], v[2]))
        default: root = split("main", split("left", v[0], v[2]), split("right", v[1], v[3]))
        }
        host.addSubview(root)
        root.frame = host.bounds.insetBy(dx: 9, dy: 5)
        root.autoresizingMask = [.width, .height]
        for pane in v {
            pane.activate()
            if pane.watch == nil { pane.watchDirectory() }
            pane.render(restore: true)
        }
        focus(preferences.active)
    }
    func splitView(
        _ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        (splitView as? Divider)?.minimum ?? proposedMinimumPosition
    }
    func splitView(
        _ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        guard let split = splitView as? Divider else { return proposedMaximumPosition }
        return split.available - split.minimum
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !building, let split = notification.object as? Divider, !split.fitting,
            let first = split.subviews.first,
            split.available > 0 else { return }
        let length = split.isVertical ? first.frame.width : first.frame.height
        guard length >= split.minimum - 1, split.available - length >= split.minimum - 1 else { return }
        // AppKit also sends this notification after a window resize. A
        // temporary minimum-width clamp must not replace the user's ratio.
        guard abs(length - split.preferredLength) > 0.5 else { return }
        split.ratio = length / split.available
    }

    func zoom() {
        guard preferences.layout > 1 else { return }
        zoomed.toggle()
        arrange()
    }
    func focus(_ i: Int) {
        if preferences.active != i { preview.dismiss() }
        preferences.active = i
        if let id = current.tabID, let selected = book.space.tabs.firstIndex(where: { $0.id == id }) {
            book.space.selected = selected
        }
        for pane in panes { pane.syncFocus() }
        let p = current
        switch p.options.mode {
        case .list: window.makeFirstResponder(p.list)
        case .columns: window.makeFirstResponder(p.columns.first?.table)
        default: window.makeFirstResponder(p.grid)
        }
        sync()
    }
    func sync() {
        guard panes.count == 4 else { return }
        sideState.update(self)
        let p = current
        title.stringValue = p.here.name
        title.toolTip = p.fullPath
        window.title = "Folio · " + p.here.name
        count.stringValue = p.online ? "\(p.visible.count) 项" : ""
        status.stringValue = "窗格 \(p.index+1)   ·   " + p.fullPath
        if let node = p.selected {
            status.stringValue += "   ·   " + node.entry.name + (p.options.sizes ? "   " + p.sizeText(node) : "")
        }
        status.toolTip = p.fullPath
        history.buttons[0].isEnabled = !p.busy && !p.state.back.isEmpty
        history.buttons[1].isEnabled = !p.busy && !p.state.forward.isEmpty
        history.buttons[0].setAccessibilityHelp(p.busy ? "正在切换目录" : p.state.back.isEmpty ? "没有可后退的目录" : "回到上一目录 · ⌘[")
        history.buttons[1].setAccessibilityHelp(p.busy ? "正在切换目录" : p.state.forward.isEmpty ? "没有可前进的目录" : "前往下一目录 · ⌘]")
        if settingsWindow != nil {
            history.buttons[0].isEnabled = true
            history.buttons[0].setAccessibilityHelp("退出设置，返回文件浏览 · Esc")
        }
        tools.buttons[1].setAccessibilityHelp(settingsWindow == nil ? "打开 Folio 设置 · ⌘," : "关闭设置 · Esc")
        modes.selection = Mode.allCases.firstIndex(of: p.options.mode) ?? 1
        let previewable = p.online && p.selected != nil
        actions.buttons[0].isEnabled = previewable
        actions.buttons[0].setAccessibilityHelp(previewable ? "轻按空格切换预览，长按松开即关闭" : "选中文件或文件夹后可预览 · 空格")
        actions.buttons[1].isEnabled = p.online && !p.busy
        actions.buttons[1].setAccessibilityHelp(p.busy ? "正在切换目录" : p.online ? "用 " + preferences.terminal + " 打开当前目录 · ⌃⌥T" : "目录不可用")
        tools.selection = showHidden ? 0 : -1
        tools.buttons[0].setAccessibilityHelp(showHidden ? "关闭隐藏文件显示 · ⇧⌘." : "显示隐藏文件 · ⇧⌘.")
        hiddenItem.state = showHidden ? .on : .off
        syncSearch()
        saveSoon()
    }

    @objc func historyClick() { travel(history.selectedSegment == 0 ? -1 : 1) }
    func travel(_ direction: Int) {
        if settingsWindow != nil { closeSettings(); return }
        if let target = direction < 0 ? current.state.back.last : current.state.forward.last {
            current.navigate(target, direction)
        }
    }
    @objc func viewClick() {
        var o = current.options
        o.mode = Mode.allCases[modes.selectedSegment]
        current.change(o)
        focus(preferences.active)
    }
    @objc func sortClick() {
        let menu = NSMenu()
        let p = current
        for field in Field.allCases {
            menu.addItem(
                ActionItem(field.rawValue, checked: p.options.field == field) {
                    var o = p.options
                    o.field = field
                    p.change(o)
                })
        }
        menu.addItem(.separator())
        for desc in [false, true] {
            menu.addItem(
                ActionItem(desc ? "降序" : "升序", checked: p.options.descending == desc) {
                    var o = p.options
                    o.descending = desc
                    p.change(o)
                })
        }
        menu.addItem(.separator())
        menu.addItem(
            ActionItem("文件夹置顶", checked: p.options.foldersFirst) {
                var o = p.options
                o.foldersFirst.toggle()
                p.change(o)
            })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sort.bounds.height), in: sort)
    }
    @objc func actionClick() {
        if actions.selectedSegment == 0 { quick() } else { terminal() }
    }
    func quick() {
        if preview.visible {
            preview.dismiss()
        } else if let selected = current.selected, current.online {
            preview.show(current, selected)
        }
    }
    @objc func toolClick() {
        if tools.selectedSegment == 0 { toggleHidden() } else if settingsWindow != nil { closeSettings() } else { settings() }
    }
    func toggleHidden() {
        preferences.showHidden = !showHidden
        preview.dismiss()
        for pane in panes where pane.online {
            pane.needsSizePass = true
            if pane.superview != nil { pane.render() }
        }
        global?.objectWillChange.send()
        sync()
    }
    func openFolder() {
        let p = current
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = showHidden
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if p.here.server == nil { panel.directoryURL = p.here.url }
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { p.navigate(Location(path: url.path)) }
        }
    }
    func saveSoon() {
        guard !testMode else { return }
        saveJob?.cancel()
        let job = DispatchWorkItem { [weak self] in self?.save() }
        saveJob = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: job)
    }
    func save() {
        guard !testMode else { return }
        captureTab()
        var snapshot = preferences
        snapshot.library = book
        do { try sessionStore.save(snapshot) } catch { status.stringValue = "配置未能保存 · " + error.localizedDescription }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        save()
        preview.dismiss()
        for p in panes {
            p.cancel()
            p.remote?.stop()
        }
        Terminal.clean()
    }
}
final class Divider: NSSplitView {
    var ratio: CGFloat = 0.5
    var fitting = false
    var available: CGFloat { max(0, (isVertical ? bounds.width : bounds.height) - dividerThickness) }
    var minimum: CGFloat { min(isVertical ? 290 : 140, floor(available / 2)) }
    var preferredLength: CGFloat {
        min(available - minimum, max(minimum, (available * ratio).rounded()))
    }

    // Reused panes can arrive with a full-window frame or a zero width from a
    // previous split. Always derive both frames from the new container.
    func fitPanes() {
        guard subviews.count == 2, !fitting else { return }
        fitting = true
        defer { fitting = false }
        let length = preferredLength
        let rest = available - length
        if isVertical {
            subviews[0].box(0, 0, length, bounds.height)
            subviews[1].box(length + dividerThickness, 0, rest, bounds.height)
        } else {
            subviews[0].box(0, 0, bounds.width, length)
            subviews[1].box(0, length + dividerThickness, bounds.width, rest)
        }
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) { fitPanes() }
    override var dividerThickness: CGFloat { 8 }
    override var dividerColor: NSColor { .clear }
}
