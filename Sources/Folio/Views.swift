import AppKit

extension Pane: NSOutlineViewDelegate, NSOutlineViewDataSource, NSCollectionViewDataSource,
    NSCollectionViewDelegate
{
    func configureViews() {
        for field in ListLayout.fields {
            let column = NSTableColumn(identifier: .init(field.rawValue))
            column.headerCell = FileHeader(textCell: field.rawValue)
            column.headerCell.alignment = field == .name ? .left : .right
            column.title = field.rawValue
            column.minWidth = field == .name ? 90 : field == .date ? 84 : 65
            column.width = field == .name ? 270 : field == .size ? 94 : 146
            column.resizingMask = [.userResizingMask]
            list.addTableColumn(column)
        }
        list.outlineTableColumn = list.tableColumns[0]
        list.style = .fullWidth
        list.usesAlternatingRowBackgroundColors = false
        list.headerView = FileHeaderView(self)
        list.allowsColumnReordering = true
        list.allowsColumnResizing = true
        list.columnAutoresizingStyle = .noColumnAutoresizing
        list.indentationPerLevel = 15
        list.intercellSpacing = NSSize(width: 5, height: 0)
        list.delegate = self
        list.dataSource = self
        list.target = self
        list.doubleAction = #selector(doubleClick)
        listScroll.documentView = list
        listScroll.hasVerticalScroller = true
        listScroll.hasHorizontalScroller = true
        listScroll.autohidesScrollers = true
        grid.isSelectable = true
        grid.allowsMultipleSelection = false
        grid.backgroundColors = [.textBackgroundColor]
        grid.collectionViewLayout = flow
        grid.delegate = self
        grid.dataSource = self
        grid.register(Tile.self, forItemWithIdentifier: .init("tile"))
        gridScroll.documentView = grid
        gridScroll.autohidesScrollers = true
        flow.minimumInteritemSpacing = 3
        flow.minimumLineSpacing = 4
        flow.sectionInset = NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6)
        for view in [grid as NSView, gallery] {
            let gesture = NSClickGestureRecognizer(target: self, action: #selector(gridDouble(_:)))
            gesture.numberOfClicksRequired = 2
            view.addGestureRecognizer(gesture)
        }
        columnScroll.documentView = columnBody
        columnScroll.hasHorizontalScroller = true
        columnScroll.autohidesScrollers = true
        caption.alignment = .center
        empty.alignment = .center
        empty.textColor = .secondaryLabelColor
        for view in [listScroll, gridScroll, columnScroll, gallery, caption, empty] as [NSView] {
            content.addSubview(view)
        }
    }

    func render(restore: Bool = false) {
        if rendering { return }
        rendering = true
        defer { rendering = false }
        if !restore && branches.isEmpty { captureScroll() }
        visible = ordered(root, rootLevel: true)
        scheduleSizes()
        if online && query.isEmpty && selected == nil && branches.isEmpty { state.current.selected = nil }
        let mode = options.mode
        listScroll.isHidden = mode != .list
        columnScroll.isHidden = mode != .columns
        gridScroll.isHidden = mode == .list || mode == .columns
        gallery.isHidden = mode != .gallery
        caption.isHidden = gallery.isHidden
        empty.isHidden = !visible.isEmpty || busy || !online
        empty.stringValue = query.isEmpty ? "空文件夹" : "没有匹配项"
        updateHeader()
        updateBanner()
        layoutSubtreeIfNeeded()
        switch mode {
        case .list:
            list.rowHeight = options.rowHeight
            for column in list.tableColumns {
                let field = column.identifier.rawValue
                column.title = field + (options.field.rawValue == field ? (options.descending ? " ↓" : " ↑") : "")
            }
            list.reloadData()
            if options.tree { restoreExpansion(visible) }
            let row = selected.map { list.row(forItem: $0) } ?? -1
            list.selectRowIndexes(row >= 0 ? IndexSet(integer: row) : [], byExtendingSelection: false)
        case .icons, .gallery:
            let strip = mode == .gallery
            if strip && selected == nil { state.current.selected = visible.first?.entry.selection }
            flow.scrollDirection = strip ? .horizontal : .vertical
            flow.itemSize =
                strip
                ? NSSize(width: 52, height: 50)
                : NSSize(width: options.edge + 36, height: options.edge + (options.sizes ? 40 : 25))
            gridScroll.hasVerticalScroller = !strip
            gridScroll.hasHorizontalScroller = strip
            grid.reloadData()
            if let selected, let i = visible.firstIndex(of: selected) {
                grid.selectionIndexPaths = [IndexPath(item: i, section: 0)]
            } else {
                grid.selectionIndexPaths = []
            }
            if strip { updateGallery() }
        case .columns: updateColumns()
        }
        lastMode = mode
        restoreScroll()
        syncFocus()
        browser.sync()
    }

    func restoreExpansion(_ nodes: [Node]) {
        for node in nodes where node.entry.folder && state.current.expanded.contains(node.entry.location.path) {
            list.expandItem(node)
            restoreExpansion(node.displayed)
        }
    }

    func captureScroll() {
        guard let mode = lastMode, online && mode == options.mode else { return }
        let scroll = mode == .list ? listScroll : mode == .columns ? columnScroll : gridScroll
        let pos = scroll.contentView.bounds.origin
        state.current.scroll[mode.rawValue] = mode == .gallery || mode == .columns ? pos.x : pos.y
        if mode == .list { state.current.scroll["listX"] = pos.x }
        if mode == .columns {
            for (i, column) in columns.enumerated() {
                state.current.scroll["column\(i)"] = column.scroll.contentView.bounds.minY
            }
        }
    }

    func restoreScroll() {
        let mode = options.mode
        let scroll = mode == .list ? listScroll : mode == .columns ? columnScroll : gridScroll
        let offset =
            state.current.scroll[mode.rawValue] ?? (mode == .list ? -(list.headerView?.frame.height ?? 25) : 0)
        scroll.layoutSubtreeIfNeeded()
        let x = mode == .list ? state.current.scroll["listX"] ?? 0 : 0
        scroll.contentView.scroll(
            to: mode == .gallery || mode == .columns ? NSPoint(x: offset, y: 0) : NSPoint(x: x, y: offset))
        scroll.reflectScrolledClipView(scroll.contentView)
        if mode == .columns {
            for (i, column) in columns.enumerated() {
                column.scroll.contentView.scroll(to: NSPoint(x: 0, y: state.current.scroll["column\(i)"] ?? 0))
            }
        }
    }

    func updateGallery() {
        thumbnail?.cancel()
        gallery.image = nil
        caption.stringValue = ""
        guard let node = selected else { return }
        thumbnail = Thumbnail(node.entry, 800, in: gallery)
        caption.showName(node.entry.name, query: query, suffix: options.sizes ? "  ·  " + sizeText(node) : "")
    }

    func updateColumns() {
        var items = visible
        var directory = here
        var depth = 0
        let path = state.current.selected?.path ?? ""
        while true {
            if depth == columns.count {
                let col = Column(self)
                columns.append(col)
                columnBody.addSubview(col.scroll)
            }
            let col = columns[depth]
            col.directory = directory
            col.items = items
            col.table.rowHeight = options.rowHeight
            col.table.reloadData()
            depth += 1
            guard
                let i = items.firstIndex(where: {
                    $0.entry.location.path == path
                        || $0.entry.location.contains(Location(server: here.server, path: path))
                })
            else {
                col.table.deselectAll(nil)
                break
            }
            col.table.selectRowIndexes([i], byExtendingSelection: false)
            let node = items[i]
            guard node.entry.folder else { break }
            if let failure = node.failure {
                notice = failure + " · 请刷新后重试"
                updateBanner()
                break
            }
            directory = node.entry.location
            items = node.displayed
        }
        while columns.count > depth { columns.removeLast().scroll.removeFromSuperview() }
        layoutColumns()
        if depth > 2 {
            state.current.scroll[Mode.columns.rawValue] = max(
                0, columnBody.frame.width - columnScroll.bounds.width)
        }
    }

    func layoutColumns() {
        let width = max(175, floor(columnScroll.contentSize.width / 2))
        let height = columnScroll.contentSize.height
        columnBody.box(0, 0, max(columnScroll.contentSize.width, width * CGFloat(columns.count)), height)
        for (i, col) in columns.enumerated() {
            col.scroll.box(CGFloat(i) * width, 0, width, height)
            col.table.tableColumns.first?.width = max(100, col.scroll.contentSize.width - 6)
        }
    }

    @objc func doubleClick() {
        if let node = list.item(atRow: list.clickedRow) as? Node {
            enter(node)
        } else if let msg = list.item(atRow: list.clickedRow) as? Node.Message, let node = msg.parent {
            load(node)
            render()
        }
    }
    @objc func gridDouble(_ click: NSClickGestureRecognizer) {
        if click.view === gallery, let selected {
            enter(selected)
        } else if let i = grid.indexPathForItem(at: click.location(in: grid))?.item, visible.indices.contains(i) {
            enter(visible[i])
        }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? Node else { return item == nil ? visible.count : 0 }
        return node.children == nil ? 1 : node.displayed.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? Node else { return visible[index] }
        if node.children == nil { return node.message }
        return node.displayed[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        options.tree && (item as? Node)?.entry.folder == true
    }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { item is Node }
    func outlineViewItemWillExpand(_ notification: Notification) {
        guard !rendering, let node = notification.userInfo?["NSObject"] as? Node else { return }
        captureScroll()
        needsSizePass = true
        state.current.expanded.insert(node.entry.location.path)
        if let children = node.children {
            node.displayed = ordered(children, rootLevel: false)
        } else {
            load(node)
        }
        scheduleSizes()
        browser.sync()
    }
    func outlineViewItemWillCollapse(_ notification: Notification) {
        guard !rendering, let node = notification.userInfo?["NSObject"] as? Node else { return }
        if let selected, node.entry.location.contains(selected.entry.location) {
            list.selectRowIndexes([list.row(forItem: node)], byExtendingSelection: false)
        }
        state.current.expanded.remove(node.entry.location.path)
        browser.sync()
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        pick(list.item(atRow: list.selectedRow) as? Node)
    }
    func outlineView(_ outlineView: NSOutlineView, didClick tableColumn: NSTableColumn) {
        guard let field = Field(rawValue: tableColumn.identifier.rawValue) else { return }
        var o = options
        o.descending = o.field == field && !o.descending
        o.field = field
        change(o)
    }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let id = tableColumn?.identifier else { return nil }
        if let msg = item as? Node.Message {
            guard id.rawValue == Field.name.rawValue else { return nil }
            return label(msg.parent?.failure.map { $0 + " · 双击重试" } ?? "正在读取…", 12)
        }
        guard let node = item as? Node else { return nil }
        if id.rawValue == Field.name.rawValue {
            let view = list.makeView(withIdentifier: id, owner: self) as? FileCell ?? FileCell(frame: .zero)
            view.identifier = id
            view.show(node, query: query)
            return view
        }
        let view = list.makeView(withIdentifier: id, owner: self) as? DetailCell ?? DetailCell(frame: .zero)
        view.identifier = id
        if id.rawValue == Field.size.rawValue {
            view.detail.stringValue = sizeText(node)
            view.toolTip = diskText(node)
        } else {
            let dates = browser.fileDates.labels(node.entry.modified)
            view.detail.stringValue = dates.display(full: browser.showsFullDates)
            view.toolTip = dates.precise
        }
        return view
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        visible.count
    }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath)
        -> NSCollectionViewItem
    {
        let tile = grid.makeItem(withIdentifier: .init("tile"), for: indexPath) as! Tile
        tile.show(visible[indexPath.item], self)
        return tile
    }
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if let i = indexPaths.first?.item, visible.indices.contains(i) { pick(visible[i]) }
    }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        if grid.selectionIndexPaths.isEmpty && options.mode == .icons { pick(nil) }
    }
}
