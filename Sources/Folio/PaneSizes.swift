import AppKit

extension Pane {
    func forceRefresh() {
        SizeStore.shared.invalidate([here], subtree: true)
        navigate(here, refresh: true)
    }
    func sizeText(_ node: Node) -> String {
        if !node.entry.folder { return node.entry.displaySize }
        measure(node, priority: 1)
        if node.entry.placeholder { return "云端" }
        if let total = node.total {
            if let failure = total.failure { return failure }
            return (total.partial ? "≥ " : "") + node.entry.displaySize
        }
        return node.measuring ? "计算中…" : "—"
    }
    func diskText(_ node: Node) -> String {
        let disk =
            node.entry.allocated.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .decimal) } ?? "未知"
        return "逻辑大小  " + node.entry.displaySize + "\n磁盘分配  " + (node.total?.partial == true ? "≥ " : "") + disk
            + "\n硬链接在同一统计范围内仅计一次分配。APFS 克隆可能共享空间。"
    }
    func apply(_ total: Total, _ node: Node) {
        node.total = total
        node.entry.bytes = total.failure == nil ? total.bytes : nil
        node.entry.allocated = total.disk
    }
    func measure(_ node: Node, priority: Int, manual: Bool = false) {
        let e = node.entry
        guard online, superview != nil, e.folder, !e.placeholder else { return }
        if manual {
            node.manual = true
            if node.total?.failure != nil {
                node.total = nil
                SizeStore.shared.invalidate([e.location])
            }
        }
        guard node.manual || (options.calculate && e.automatic) else { return }
        if node.total != nil && !node.measuring { return }
        if node.measuring && priority <= node.priority { return }
        node.priority = priority
        let store = SizeStore.shared
        store.panes.add(self)
        measured[e.location] = node
        if let old = store.cached(e) {
            apply(old.total, node)
            if !old.stale {
                store.recordHit()
                if options.field == .size { queueSizes() }
                return
            }
        }
        node.measuring = true
        let token = version
        store.request(e, owner: ObjectIdentifier(self), priority: priority, remote: remote, manual: node.manual) {
            [weak self, weak node] result in
            guard let self, let node, token == self.version, self.measured[e.location] === node else { return }
            node.measuring = false
            if let result {
                self.apply(result, node)
                self.queueSizes()
            }
        }
    }
    func scheduleSizes() {
        guard online, superview != nil else { return }
        if let selected { measure(selected, priority: 2) }
        guard options.field == .size, options.calculate, needsSizePass, demandTask == nil else { return }
        needsSizePass = false
        if visible.count > 1000 {
            let snapshot = visible
            demandTask = Task {
                for (i, node) in snapshot.enumerated() {
                    if i % 128 == 0 {
                        await Task.yield()
                        if Task.isCancelled { return }
                    }
                    if node.entry.folder {
                        measure(node, priority: 0)
                        requestLevel(node.displayed)
                    }
                }
                demandTask = nil
                if needsSizePass { scheduleSizes() }
            }
            return
        }
        func requestLevel(_ nodes: [Node]) {
            for n in nodes where n.entry.folder {
                measure(n, priority: 0)
                if !n.displayed.isEmpty { requestLevel(n.displayed) }
            }
        }
        requestLevel(visible)
    }
    func expire(_ paths: Set<Location>) {
        var relevant = false
        for path in paths {
            guard let node = measured[path] else { continue }
            relevant = true
            node.measuring = false
            node.total = nil
        }
        if !relevant || refreshSizes != nil { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refreshSizes = nil
            self.needsSizePass = true
            self.updateVisibleSizes()
            self.scheduleSizes()
        }
        refreshSizes = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    func queueSizes() {
        if batch != nil { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.batch = nil
            if self.options.field == .size { self.sortSizes() } else { self.updateVisibleSizes() }
        }
        batch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }
    func sortSizes() {
        guard pendingSort == nil else {
            queueSizes()
            return
        }
        let o = options
        let snapshot = root
        let entries = snapshot.map(\.entry)
        let token = version
        pendingSort = Task {
            let indices = await Self.sortedIndices(entries, o)
            guard !Task.isCancelled, version == token else { return }
            pendingSort = nil
            guard options == o, root.count == indices.count else { return }
            root = indices.map { snapshot[$0] }
            prepared = o
            render()
        }
    }
    nonisolated static func sortedIndices(_ entries: [Entry], _ o: Options) async -> [Int] {
        entries.indices.sorted { o.precedes(entries[$0], entries[$1]) }
    }
    func updateVisibleSizes() {
        guard superview != nil, online else { return }
        switch options.mode {
        case .list:
            let sizeIndex = list.column(withIdentifier: .init(Field.size.rawValue))
            guard sizeIndex >= 0, !list.tableColumns[sizeIndex].isHidden else { return }
            let range = list.rows(in: list.visibleRect)
            if range.length > 0 {
                for i in range.location..<NSMaxRange(range) {
                    guard let n = list.item(atRow: i) as? Node, n.entry.folder,
                        let cell = list.view(atColumn: sizeIndex, row: i, makeIfNecessary: false) as? DetailCell
                    else { continue }
                    cell.detail.stringValue = sizeText(n)
                    cell.toolTip = diskText(n)
                }
            }
        case .icons:
            for case let tile as Tile in grid.visibleItems() {
                if let i = grid.indexPath(for: tile)?.item, visible.indices.contains(i), visible[i].entry.folder {
                    tile.sizeLabel.stringValue = sizeText(visible[i])
                }
            }
        case .gallery: if selected?.entry.folder == true { updateGallery() }
        case .columns: break
        }
        if focused { browser.sync() }
    }
    func cancelSizes() {
        demandTask?.cancel()
        demandTask = nil
        needsSizePass = true
        batch?.cancel()
        batch = nil
        refreshSizes?.cancel()
        refreshSizes = nil
        pendingSort?.cancel()
        pendingSort = nil
        for (key, n) in measured {
            if n.measuring { SizeStore.shared.detach(key, owner: ObjectIdentifier(self)) }
            n.measuring = false
            n.manual = false
            n.total = nil
            n.entry.bytes = nil
        }
        measured.removeAll()
    }
}
