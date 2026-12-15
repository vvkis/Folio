import AppKit

extension Browser {
    func openNext(from pane: Pane, folder: Location? = nil) {
        let target = pane.index + 1
        guard panes.indices.contains(target) else {
            let alert = NSAlert()
            alert.messageText = "无法在下一窗格打开"
            alert.informativeText = "4 号窗格已是最后一栏。请从 1、2 或 3 号窗格打开。"
            alert.addButton(withTitle: "知道了")
            alert.beginSheetModal(for: window)
            return
        }
        guard !pane.busy && pane.online else {
            NSSound.beep()
            return
        }
        let destination = folder ?? pane.here
        if !shown.contains(target) {
            zoomed = false
            preferences.layout = max(target + 1, preferences.layout)
            preferences.active = target
            // A hidden pane must not start loading its old location on the way to this one.
            panes[target].started = true
            arrange()
        } else {
            focus(target)
        }
        panes[target].navigate(destination)
    }
}

extension Pane: NSMenuDelegate {
    func setupContextMenu() {
        let menu = NSMenu()
        menu.delegate = self
        list.menu = menu
        grid.menu = menu
        content.menu = menu
        header.menu = menu
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        let point = window?.mouseLocationOutsideOfEventStream ?? .zero
        var clicked: Node?
        var directory = here
        if options.mode == .list {
            let row = list.row(at: list.convert(point, from: nil))
            if row >= 0, list.visibleRect.contains(list.convert(point, from: nil)) { clicked = list.item(atRow: row) as? Node }
        } else if options.mode == .columns {
            for column in columns {
                let pt = column.table.convert(point, from: nil)
                let row = column.table.row(at: pt)
                if column.scroll.bounds.contains(column.scroll.convert(point, from: nil)) {
                    directory = column.directory ?? here
                    if column.items.indices.contains(row) { clicked = column.items[row] }
                    break
                }
            }
        } else if let i = grid.indexPathForItem(at: grid.convert(point, from: nil))?.item,
            visible.indices.contains(i)
        {
            clicked = visible[i]
        }
        populateMenu(menu, clicked: clicked, directory: directory)
    }

    func populateMenu(_ menu: NSMenu, clicked: Node?, directory: Location) {
        menu.removeAllItems()
        let target = index == 3 ? "下一窗格" : "窗格 \(index+2)"
        if let clicked, clicked.entry.folder {
            menu.addItem(ActionItem("在新标签页打开") { [weak self] in self?.browser.newTab(at: clicked.entry.location) })
            menu.addItem(
                ActionItem("在\(target)打开") { [weak self] in
                    guard let self else { return }
                    self.browser.openNext(from: self, folder: clicked.entry.location)
                })
            menu.addItem(
                ActionItem("计算文件夹大小") { [weak self] in
                    self?.measure(clicked, priority: 2, manual: true)
                    self?.queueSizes()
                })
        }
        if clicked == nil || clicked?.entry.folder == true {
            let location = clicked?.entry.location ?? directory
            let pinned = browser.book.space.pinIndex(for: location) != nil
            let pinTitle = pinned ? "取消工作区固定" : "固定到当前工作区"
            let pin = ActionItem(pinTitle) { [weak self] in
                self?.browser.setWorkspaceFolder(location, pinned: !pinned)
            }
            pin.image = symbol(pinned ? "pin.slash" : "pin", pinTitle, 13)
            menu.addItem(pin)
            let saved = browser.book.favorites.contains(location)
            if saved || browser.canFavorite(location) {
                let title = saved ? "从个人收藏移除" : "加入个人收藏"
                let item = ActionItem(title) { [weak self] in
                    self?.browser.setFavorite(!saved, location)
                }
                item.image = symbol(saved ? "star.slash" : "star", title, 13)
                menu.addItem(item)
            }
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(ActionItem("复制当前路径") { [weak self] in self?.copyPath() })
        menu.addItem(ActionItem("刷新") { [weak self] in if let self { self.forceRefresh() } })
    }
}
