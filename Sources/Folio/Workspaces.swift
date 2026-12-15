import AppKit

/// A workspace entry opens one directory. Legacy pane snapshots are retained
/// for compatibility, but window geometry belongs only to Preferences.
struct BrowserTab: Codable, Identifiable {
    var id = UUID()
    var title: String?
    var pinnedPane: Int?
    var pinnedLocation: Location? {
        guard let pinnedPane, panes.indices.contains(pinnedPane) else { return nil }
        return panes[pinnedPane].location
    }
    var pinned: Bool { pinnedLocation != nil }
    var active: Int
    var panes: [PaneState]
    var location: Location { pinnedLocation ?? panes[active].location }
    var valid: Bool {
        panes.count == 4 && panes.indices.contains(active) && (pinnedPane == nil || pinnedLocation != nil)
            && panes.allSatisfy { $0.directories.values.allSatisfy { (0...2).contains($0.options.scale) } }
    }

    init(_ prefs: Preferences) {
        active = prefs.active
        panes = prefs.panes
    }

    init(at location: Location, defaults: Options) {
        active = 0
        panes = (0..<4).map { i in
            var pane = PaneState(location: i == 0 ? location : Location(path: Preferences.home.path))
            pane.current = DirectoryState(options: defaults)
            return pane
        }
    }
}

struct Workspace: Codable, Identifiable {
    var id = UUID()
    var name: String
    var tabs: [BrowserTab]
    var selected = 0
    mutating func dropTemporaryTabs(defaults: Options) {
        let active = tabs[selected].id
        tabs.removeAll { !$0.pinned }
        if tabs.isEmpty {
            tabs = [BrowserTab(at: Location(path: Preferences.home.path), defaults: defaults)]
        }
        selected = tabs.firstIndex { $0.id == active } ?? 0
    }

    var pinCount: Int { tabs.prefix(while: { $0.pinned }).count }
    func pinIndex(for location: Location) -> Int? {
        tabs.firstIndex { $0.pinnedLocation == location }
    }
}

enum SidebarSection: String, Codable, CaseIterable {
    case workspace, favorites, locations

    var title: String {
        switch self {
        case .workspace: "工作区"
        case .favorites: "个人收藏"
        case .locations: "位置"
        }
    }
}

struct WorkspaceBook: Codable {
    var spaces: [Workspace]
    var index = 0
    var hidden = false
    var favorites = [Location]()
    private var sectionOrder: [String]?
    var sections: [SidebarSection] {
        var result = [SidebarSection]()
        for item in (sectionOrder ?? []).compactMap(SidebarSection.init(rawValue:)) + SidebarSection.allCases
        where !result.contains(item) { result.append(item) }
        return result
    }
    mutating func moveSection(_ source: SidebarSection, to target: SidebarSection) {
        var order = sections
        guard source != target, let from = order.firstIndex(of: source),
              let to = order.firstIndex(of: target) else { return }
        order.remove(at: from)
        order.insert(source, at: to)
        sectionOrder = order.map(\.rawValue)
    }
    var space: Workspace {
        get { spaces[index] }
        set { spaces[index] = newValue }
    }
    var tab: BrowserTab {
        get { space.tabs[space.selected] }
        set { spaces[index].tabs[space.selected] = newValue }
    }
    var valid: Bool {
        spaces.indices.contains(index)
            && spaces.allSatisfy {
                $0.tabs.indices.contains($0.selected) && $0.tabs.allSatisfy(\.valid)
            }
    }

    init(_ prefs: Preferences) {
        spaces = [Workspace(name: "默认工作区", tabs: [BrowserTab(prefs)])]
    }
    mutating func capture(_ state: PaneState, for id: UUID, navigated: Bool = false) {
        guard let i = space.tabs.firstIndex(where: { $0.id == id }) else { return }
        let entry = space.tabs[i]
        guard entry.location == state.location || (navigated && !entry.pinned) else { return }
        spaces[index].tabs[i].panes[entry.pinnedPane ?? entry.active] = state
    }
    mutating func switchSpace(to next: Int, defaults: Options) {
        guard spaces.indices.contains(next), next != index else { return }
        spaces[index].dropTemporaryTabs(defaults: defaults)
        index = next
        // Older sessions can have ordinary tabs in inactive workspaces.
        spaces[index].dropTemporaryTabs(defaults: defaults)
    }

    mutating func add(_ new: BrowserTab) {
        let position = max(space.pinCount, space.selected + 1)
        spaces[index].tabs.insert(new, at: position)
        spaces[index].selected = position
    }
    mutating func setPin(_ pinned: Bool, at index: Int) {
        var group = space
        guard group.tabs.indices.contains(index), group.tabs[index].pinned != pinned else { return }
        let selected = group.tabs[group.selected].id
        var tab = group.tabs.remove(at: index)
        if let slot = tab.pinnedPane { tab.active = slot }
        tab.pinnedPane = pinned ? tab.active : nil
        group.tabs.insert(tab, at: group.pinCount)
        group.selected = group.tabs.firstIndex { $0.id == selected }!
        space = group
    }

    mutating func setPinnedFolder(_ location: Location, pinned: Bool, defaults: Options) {
        if let i = space.pinIndex(for: location) {
            if !pinned { setPin(false, at: i) }
            return
        }
        guard pinned else { return }
        if !tab.pinned && tab.location == location {
            setPin(true, at: space.selected)
        } else if let i = space.tabs.firstIndex(where: { !$0.pinned && $0.location == location }) {
            setPin(true, at: i)
        } else {
            var new = BrowserTab(at: location, defaults: defaults)
            new.pinnedPane = 0
            let position = space.pinCount
            if space.selected >= position { spaces[index].selected += 1 }
            spaces[index].tabs.insert(new, at: position)
        }
    }

    mutating func moveTab(from source: Int, to destination: Int) {
        var workspace = space
        guard workspace.tabs.indices.contains(source), workspace.tabs.indices.contains(destination),
            source != destination, workspace.tabs[source].pinned == workspace.tabs[destination].pinned else { return }
        let selected = workspace.tabs[workspace.selected].id
        let moved = workspace.tabs.remove(at: source)
        workspace.tabs.insert(moved, at: destination)
        workspace.selected = workspace.tabs.firstIndex { $0.id == selected }!
        space = workspace
    }

    mutating func close(_ i: Int) {
        guard space.tabs.count > 1, space.tabs.indices.contains(i), !space.tabs[i].pinned else { return }
        let selected = space.selected
        spaces[index].tabs.remove(at: i)
        spaces[index].selected = min(selected - (i < selected ? 1 : 0), space.tabs.count - 1)
    }
    mutating func removeServer(_ id: UUID) {
        favorites.removeAll { $0.server == id }
        for i in spaces.indices {
            for j in spaces[i].tabs.indices {
                var states = spaces[i].tabs[j].panes
                for k in states.indices {
                    states[k].back.removeAll { $0.server == id }
                    states[k].forward.removeAll { $0.server == id }
                    states[k].directories = states[k].directories.filter { !$0.key.hasPrefix(id.uuidString + ":") }
                    if states[k].location.server == id {
                        states[k].location = Location(path: Preferences.home.path)
                    }
                }
                spaces[i].tabs[j].panes = states
            }
        }
    }
}

extension Browser {
    func captureTab() {
        panes.forEach { $0.captureScroll() }
        preferences.panes = panes.map(\.state)
        for pane in panes {
            if let id = pane.tabID, !pane.busy { book.capture(pane.state, for: id) }
        }
    }
    func editBook(reveal: String? = nil, _ edit: (inout WorkspaceBook) -> Void) {
        guard window.attachedSheet == nil && settingsWindow?.attachedSheet == nil else { return }
        // A menu command can change tabs without a click in the browser.
        // The settings controls are bound to the pane that opened them.
        if settingsWindow != nil { closeSettings() }
        captureTab()
        let oldID = book.tab.id
        let oldSpace = book.space.id
        edit(&book)
        if oldSpace != book.space.id {
            for pane in panes { pane.tabID = nil }
            for case let split as Divider in splits.values {
                split.ratio = 0.5
                split.fitPanes()
            }
        }
        if oldID != book.tab.id { openEntry(book.tab, reveal: reveal) }
        sync()
    }

    private func openEntry(_ entry: BrowserTab, reveal: String? = nil) {
        let pane = current
        let target = entry.location
        preview.dismiss()
        // A newly focused pane can open the same entry again. Only the last
        // pane bound to it updates the entry's saved directory.
        for other in panes where other.tabID == entry.id { other.tabID = nil }
        pane.tabID = entry.id
        if pane.searching { endSearch() }
        if pane.busy { pane.cancel() }
        guard pane.here != target || !pane.online || reveal != nil else { return }
        if pane.state.directories[target.key] == nil {
            pane.state.directories[target.key] = entry.panes[entry.pinnedPane ?? entry.active].current
        }
        pane.navigate(target, reveal: reveal, openingEntry: true)
    }

    func selectTab(_ index: Int) {
        guard book.space.tabs.indices.contains(index), settingsWindow?.attachedSheet == nil else { return }
        if index == book.space.selected {
            captureTab()
            openEntry(book.tab)
            sync()
        } else {
            editBook { $0.space.selected = index }
        }
    }
    func cycleTab(_ step: Int) {
        let count = book.space.tabs.count
        selectTab((book.space.selected + count + step) % count)
    }
    func newTab(at location: Location? = nil, reveal: String? = nil) {
        let tab = BrowserTab(at: location ?? current.here, defaults: preferences.defaults)
        editBook(reveal: reveal) { $0.add(tab) }
    }
    func duplicateTab(_ index: Int) {
        editBook { book in
            var tab = book.space.tabs[index]
            tab.id = UUID()
            tab.active = tab.pinnedPane ?? tab.active
            tab.pinnedPane = nil
            if let title = tab.title { tab.title = title + " 副本" }
            book.add(tab)
        }
    }
    func setWorkspaceFolder(_ location: Location, pinned: Bool) {
        let defaults = preferences.defaults
        editBook { $0.setPinnedFolder(location, pinned: pinned, defaults: defaults) }
    }
    func closeTab(_ index: Int) {
        editBook { $0.close(index) }
    }
    func moveTab(_ index: Int, by step: Int) {
        editBook { $0.moveTab(from: index, to: index + step) }
    }
    func namePrompt(_ title: String, initial: String = "", workspace: Bool = false) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 26))
        field.stringValue = initial
        field.placeholderString = workspace ? "例如 开发、摄影、日常" : "留空跟随当前目录"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        while alert.runModal() == .alertFirstButtonReturn {
            let name = String(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            if !workspace
                || (!name.isEmpty
                    && !book.spaces.contains(where: {
                        $0.name != initial && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
                    }))
            {
                return name
            }
            alert.informativeText = "请输入不重复的工作区名称。"
        }
        return nil
    }
    func renameTab(_ index: Int) {
        if let name = namePrompt("重命名标签页", initial: book.space.tabs[index].title ?? "") {
            editBook { $0.space.tabs[index].title = name.isEmpty ? nil : name }
        }
    }
    func selectSpace(_ index: Int) {
        let defaults = preferences.defaults
        editBook { $0.switchSpace(to: index, defaults: defaults) }
    }

    func createSpace(_ name: String, copy: Bool) {
        editBook { book in
            var new =
                copy
                ? book.space
                : Workspace(
                    name: name,
                    tabs: [BrowserTab(at: Location(path: Preferences.home.path), defaults: preferences.defaults)])
            new.id = UUID()
            new.name = name
            for i in new.tabs.indices { new.tabs[i].id = UUID() }
            book.spaces[book.index].dropTemporaryTabs(defaults: preferences.defaults)
            book.spaces.append(new)
            book.index = book.spaces.count - 1
        }
    }
    func promptSpace(copy: Bool) {
        if let name = namePrompt(copy ? "将当前标签页另存为工作区" : "新建工作区", workspace: true) {
            createSpace(name, copy: copy)
        }
    }
    func renameSpace() {
        if let name = namePrompt("重命名工作区", initial: book.space.name, workspace: true) {
            editBook { $0.space.name = name }
        }
    }
    func deleteSpace() {
        guard book.spaces.count > 1 else { return }
        let alert = NSAlert()
        alert.messageText = "删除“\(book.space.name)”工作区？"
        alert.informativeText = "将移除该工作区的 \(book.space.tabs.count) 个标签页和浏览历史，磁盘文件保持不变。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "删除工作区").hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn {
            editBook { book in
                book.spaces.remove(at: book.index)
                book.index = min(book.index, book.spaces.count - 1)
                book.spaces[book.index].dropTemporaryTabs(defaults: preferences.defaults)
            }
        }
    }
    func showSpaceMenu() {
        let menu = NSMenu()
        for (index, space) in book.spaces.enumerated() {
            menu.addItem(
                ActionItem(space.name + "    ·    固定 \(space.pinCount)", checked: index == book.index) {
                    [weak self] in
                    self?.selectSpace(index)
                })
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("新建工作区…") { [weak self] in self?.promptSpace(copy: false) })
        menu.addItem(ActionItem("将当前标签页另存为…") { [weak self] in self?.promptSpace(copy: true) })
        menu.addItem(ActionItem("重命名工作区…") { [weak self] in self?.renameSpace() })
        if book.spaces.count > 1 {
            menu.addItem(ActionItem("删除工作区…") { [weak self] in self?.deleteSpace() })
        }
        let picker = sideState.pickerFrame
        let point = book.hidden || !sidebar.bounds.intersects(picker)
            ? NSPoint(x: 88, y: 50)
            : sidebar.convert(NSPoint(x: picker.minX, y: picker.maxY + 3), to: canvas)
        menu.popUp(positioning: nil, at: point, in: canvas)
    }
    func toggleSidebar() {
        book.hidden.toggle()
        resize()
        saveSoon()
    }
}
