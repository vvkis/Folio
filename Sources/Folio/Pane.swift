import AppKit

@MainActor final class Node: NSObject {
    var entry: Entry
    var children: [Node]?
    var displayed = [Node]()
    var loading = false
    var failure: String?
    var total: Total?
    var priority = -1
    var measuring = false
    var manual = false
    lazy var message = Message(parent: self)
    init(_ entry: Entry) { self.entry = entry }
    final class Message: NSObject {
        weak var parent: Node?
        init(parent: Node) { self.parent = parent }
    }
}

@MainActor
final class Pane: Flipped {
    unowned let browser: Browser
    let index: Int
    var state: PaneState
    var tabID: UUID?
    var here: Location { state.location }
    var options: Options { state.current.options }
    var server: Server? { browser.preferences.servers.first { $0.id == here.server } }
    var fullPath: String { (server.map { $0.endpoint + " " } ?? "") + here.path }
    var focused: Bool { browser.preferences.active == index }
    var query = ""
    var searching = false
    var online = false
    var started = false
    var remote: SFTP?
    var watch: DirectoryWatch?
    func watchDirectory() {
        guard online, superview != nil, here.server == nil else {
            watch = nil
            return
        }
        let token = version
        watch = DirectoryWatch(here) { [weak self] in
            guard let self, self.version == token, !self.busy, self.online else { return }
            self.navigate(self.here, refresh: true)
        }
    }
    private var candidate: SFTP?
    private var navigation: Task<Void, Never>?
    private(set) var branches = [String: Task<Void, Never>]()
    private var attempt = UUID()
    private(set) var version = UUID()
    var pending: (Location, Int)?
    var busy: Bool { navigation != nil }
    var notice: String?
    var measured = [Location: Node]()
    var batch: DispatchWorkItem?
    var refreshSizes: DispatchWorkItem?
    var prepared: Options?
    var pendingSort: Task<Void, Never>?
    var demandTask: Task<Void, Never>?
    var needsSizePass = true
    var root = [Node]()
    var visible = [Node]()
    var selected: Node? {
        guard let ref = state.current.selected else { return nil }
        return lookup(ref.path, in: visible).flatMap { $0.entry.selection == ref ? $0 : nil }
    }

    lazy var nextButton = Button("rectangle.split.2x1", "在下一窗格打开当前文件夹") { [weak self] in
        if let self { self.browser.openNext(from: self) }
    }
    lazy var upButton = Button("arrow.up", "上一级") { [weak self] in
        if let self { self.navigate(self.here.parent) }
    }
    lazy var locationButton = PathButton("本机", arrow: true) { [weak self] in self?.locations() }
    lazy var zoomButton = Button("arrow.up.left.and.arrow.down.right", "放大窗格") { [weak self] in
        self?.browser.zoom()
    }
    lazy var retryButton = Button(text: "重试") { [weak self] in
        if let (target, direction) = self?.pending { self?.navigate(target, direction) }
    }
    lazy var cancelButton = Button(text: "取消") { [weak self] in
        guard let self else { return }
        if self.online || self.busy { self.cancel() } else { self.navigate(Location(path: Preferences.home.path)) }
    }
    let header = Flipped()
    let badge = PathButton("")
    let crumbs = NSStackView()
    let route = NSScrollView()
    let banner = Flipped()
    let message = label("", 12)
    let content = Flipped()
    let empty = label("空文件夹", 13)
    var filteredLayout: ListLayout?
    let list = NSOutlineView()
    let listScroll = NSScrollView()
    let grid = NSCollectionView()
    let flow = NSCollectionViewFlowLayout()
    let gridScroll = NSScrollView()
    let gallery = NSImageView()
    let caption = label("", 12)
    let columnScroll = NSScrollView()
    let columnBody = Flipped()
    var columns = [Column]()
    var rendering = false
    var lastMode: Mode?
    var thumbnail: Thumbnail?

    init(_ browser: Browser, index: Int) {
        self.browser = browser
        self.index = index
        self.state = browser.preferences.panes[index]
        super.init(frame: NSRect(x: 0, y: 0, width: 540, height: 320))
        configure()
    }
    required init?(coder: NSCoder) { fatalError() }

    func activate() {
        guard !started else { return }
        started = true
        if here.server != nil { offline("远程位置 · 点击重新连接后才会联网") } else { navigate(here) }
    }

    func offline(_ reason: String) {
        cancel()
        remote?.stop()
        remote = nil
        invalidateContent()
        root = []
        online = false
        notice = reason
        pending = (here, 0)
        render()
    }

    func invalidateContent() {
        version = UUID()
        watch = nil
        branches.values.forEach { $0.cancel() }
        branches.removeAll()
        cancelSizes()
        thumbnail?.cancel()
        browser.preview.invalidate(self)
    }

    func cancel() {
        attempt = UUID()
        navigation?.cancel()
        navigation = nil
        if candidate !== remote { candidate?.stop() }
        candidate = nil
        pending = nil
        notice = nil
        if !online {
            pending = (here, 0)
            notice = here.server == nil ? "目录不可用" : "已断开"
        }
        updateBanner()
    }

    func navigate(_ target: Location, _ direction: Int = 0, reveal: String? = nil,
                  refresh: Bool = false, openingEntry: Bool = false) {
        if !refresh, !openingEntry, target != here, let tabID,
           browser.book.space.tabs.contains(where: { $0.id == tabID && $0.pinned }) {
            browser.captureTab()
            let copy = BrowserTab(at: here, defaults: browser.preferences.defaults)
            browser.book.add(copy)
            self.tabID = copy.id
            browser.sync()
        }
        cancel()
        let id = attempt
        pending = (target, direction)
        let connection: SFTP?
        if let serverID = target.server {
            guard let saved = browser.preferences.servers.first(where: { $0.id == serverID }) else {
                notice = "连接已删除，请选择其他位置"
                updateBanner()
                return
            }
            if target.server == here.server, let remote {
                connection = remote
            } else {
                connection = SFTP(server: saved) { [weak self] in
                    DispatchQueue.main.async { self?.disconnected(id) }
                }
            }
            notice = "正在打开 " + saved.title + " " + target.path
        } else {
            connection = nil
            notice = "正在读取 " + target.path
        }
        if refresh { notice = nil }
        candidate = connection
        navigation = Task {
            do {
                let expected = state.directories[target.key]?.options ?? browser.preferences.defaults
                let (actual, entries) = try await Self.read(target, connection, sort: expected)
                guard id == attempt, !Task.isCancelled else { return }
                captureScroll()
                invalidateContent()
                if connection !== remote {
                    remote?.stop()
                    connectionID = id
                }
                remote = connection
                candidate = nil
                state.arrive(actual, direction: direction, defaults: browser.preferences.defaults)
                if let tabID { browser.book.capture(state, for: tabID, navigated: !openingEntry && !refresh) }
                online = true
                root = entries.map(Node.init)
                prepared = connection == nil ? expected : nil
                browser.indexDirectory(actual, entries)
                if let reveal { state.current.selected = entries.first { $0.location.path == reveal }?.selection }
                if !refresh {
                    query = ""
                    searching = false
                }
                watchDirectory()
                notice = nil
                pending = nil
                navigation = nil
                render(restore: true)
                if let reveal, let node = selected, node.entry.location.path == reveal {
                    if options.mode == .list {
                        list.scrollRowToVisible(list.row(forItem: node))
                    } else if options.mode == .columns, let column = columns.first {
                        column.table.scrollRowToVisible(column.table.selectedRow)
                    } else if let i = visible.firstIndex(of: node) {
                        grid.scrollToItems(
                            at: [IndexPath(item: i, section: 0)], scrollPosition: .nearestVerticalEdge)
                    }
                }
            } catch {
                guard id == attempt else { return }
                navigation = nil
                if candidate !== remote { candidate?.stop() }
                candidate = nil
                notice = error.localizedDescription
                if target == here {
                    online = false
                    watch = nil
                    browser.preview.invalidate(self)
                }
                updateBanner()
            }
        }
        updateBanner()
    }

    private var connectionID: UUID?
    private func disconnected(_ id: UUID) {
        guard id == connectionID, remote != nil else { return }
        connectionID = nil
        offline("已断开 · " + fullPath)
    }

    nonisolated static func read(_ location: Location, _ session: SFTP?, sort: Options? = nil) async throws -> (
        Location, [Entry]
    ) {
        if let session { return try await session.list(location, includeHidden: true) }
        guard location.server == nil else { throw Problem("已断开") }
        var items = try Local.list(location, includeHidden: true)
        if let sort {
            try items.sort { a, b in
                try Task.checkCancellation()
                return sort.precedes(a, b)
            }
        }
        return (location, items)
    }

    func load(_ node: Node) {
        guard online, !node.loading, node.children == nil, node.entry.folder else { return }
        node.loading = true
        node.failure = nil
        let target = node.entry.location
        let token = version
        branches[target.path] = Task {
            do {
                let (_, items) = try await Self.read(target, remote)
                guard token == version else { return }
                node.children = items.map(Node.init)
                needsSizePass = true
                browser.indexDirectory(target, items)
            } catch {
                guard token == version else { return }
                node.failure = error.localizedDescription
            }
            node.loading = false
            branches[target.path] = nil
            render(restore: true)
        }
    }

    func lookup(_ path: String, in nodes: [Node]) -> Node? {
        for node in nodes {
            let location = node.entry.location
            if location.path == path { return node }
            if node.entry.folder && location.contains(Location(server: here.server, path: path)) {
                return lookup(path, in: node.displayed)
            }
        }
        return nil
    }

    func ordered(_ nodes: [Node], rootLevel: Bool) -> [Node] {
        let o = options
        var items =
            rootLevel && !query.isEmpty
            ? nodes.filter { $0.entry.name.localizedCaseInsensitiveContains(query) } : nodes
        if !rootLevel || prepared != o { items.sort { o.precedes($0.entry, $1.entry) } }
        if rootLevel && query.isEmpty {
            root = items
            prepared = o
        }
        if !browser.showHidden { items.removeAll { $0.entry.hidden } }
        let expanded = state.current.expanded
        let path = state.current.selected?.path ?? ""
        for node in items where node.entry.folder {
            let loc = node.entry.location
            let show = o.mode == .list && o.tree && expanded.contains(loc.path)

            let drill =
                o.mode == .columns && (loc.path == path || loc.contains(Location(server: here.server, path: path)))
            if show || drill {
                if let children = node.children {
                    node.displayed = ordered(children, rootLevel: false)
                } else if node.failure == nil {
                    load(node)
                }
            } else {
                node.displayed = []
            }
        }
        return items
    }

    func change(_ next: Options) {
        captureScroll()
        let old = options
        if old.mode == .list && next.mode != .list { state.current.treeSelection = state.current.selected }
        if next.mode == .list && old.mode != .list, let saved = state.current.treeSelection {
            state.current.selected = saved
        }
        if !next.tree { state.current.expanded.removeAll() }
        if old.mode != next.mode { browser.preview.invalidate(self) }
        if old.calculate && !next.calculate || old.field == .size && next.field != .size { cancelSizes() }
        pendingSort?.cancel()
        pendingSort = nil
        if next.mode != .gallery {
            thumbnail?.cancel()
            thumbnail = nil
            gallery.image = nil
        }
        needsSizePass = true
        state.current.options = next
        if root.count > 2000 && next.mode == old.mode
            && (next.field != old.field || next.descending != old.descending
                || next.foldersFirst != old.foldersFirst)
        {
            scheduleSizes()
            sortSizes()
            browser.sync()
            return
        }
        render(restore: next.mode != old.mode)
    }

    func pick(_ node: Node?) {
        guard !rendering else { return }
        state.current.selected = node?.entry.selection
        state.current.treeSelection = nil
        if options.mode == .columns { render() }
        if let node { measure(node, priority: 2) }
        browser.preview.selectionChanged(self, node)
        if options.mode == .gallery { updateGallery() }
        browser.sync()
    }

    func enter(_ node: Node) {
        guard online else { return }
        if node.entry.folder {
            navigate(node.entry.location)
        } else if here.server != nil {
            browser.preview.show(self, node)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: node.entry.location.path))
        }
    }

}
