import AppKit

extension Pane {
    func configure() {
        paint(.textBackgroundColor, 13)
        layer?.borderWidth = 1.5
        badge.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        badge.title = "\(index+1)"
        crumbs.orientation = .horizontal
        crumbs.spacing = 1
        crumbs.alignment = .centerY
        route.documentView = crumbs
        route.drawsBackground = false
        banner.paint(.controlBackgroundColor)
        banner.addSubview(message)
        for child in [header, banner, content] { addSubview(child) }
        configureViews()
        setupContextMenu()
        updateHeader()
        syncFocus()
    }

    override func layout() {
        super.layout()
        let w = bounds.width - 4
        let h: CGFloat = banner.isHidden ? 0 : 34
        header.box(2, 2, w, 42)
        badge.box(11, 10, 22, 22)
        let width = min(135, max(52, min(w * 0.33, CGFloat(locationButton.intrinsicContentSize.width + 6))))
        upButton.box(37, 7, 26, 28)
        locationButton.box(65, 7, width, 28)
        let reserve: CGFloat = zoomButton.isHidden ? 36 : 64
        route.box(65 + width, 7, w - 65 - width - reserve, 28)
        crumbs.frame.size = NSSize(width: crumbs.fittingSize.width, height: 28)
        route.contentView.scroll(to: NSPoint(x: max(0, crumbs.frame.width - route.bounds.width), y: 0))
        nextButton.box(w - reserve + 5, 7, 26, 28)
        zoomButton.box(w - 31, 7, 26, 28)
        banner.box(2, 44, w, h)
        message.box(10, 8, w - 169, 18)
        retryButton.box(w - 154, 3, 90, 26)
        cancelButton.box(w - 63, 3, 58, 26)
        content.box(2, 44 + h, w, bounds.height - 46 - h)
        let height = content.bounds.height
        listScroll.frame = content.bounds
        if options.mode == .list { layoutFileColumns() }
        if options.mode == .gallery {
            gallery.box(12, 8, w - 24, height - 98)
            caption.box(4, height - 85, w - 8, 19)
            gridScroll.box(0, height - 62, w, 62)
        } else {
            gridScroll.frame = content.bounds
        }
        columnScroll.frame = content.bounds
        if options.mode == .columns { layoutColumns() }
        empty.box(0, height / 2 - 10, w, 20)
    }

    func updateHeader() {
        header.subviews = [badge, upButton, locationButton, route, nextButton, zoomButton]
        upButton.isEnabled = here.path != "/" && !busy && online
        locationButton.title = server.map { "远程 · " + $0.title } ?? "本机"
        locationButton.toolTip = fullPath
        locationButton.cell?.lineBreakMode = .byTruncatingTail
        nextButton.toolTip = index == 3 ? "在下一窗格打开当前文件夹（已是最后一栏）" : "在窗格 \(index+2) 打开当前文件夹 · ⌘⌥→"
        zoomButton.isHidden = browser.preferences.layout == 1
        zoomButton.image = symbol(
            browser.zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            browser.zoomed ? "恢复" : "放大", 13)
        zoomButton.toolTip = browser.zoomed ? "恢复布局 (Esc)" : "放大窗格"
        crumbs.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var path = Location(server: here.server, path: "/")
        let home = Preferences.home.path
        var steps = [Location]()
        for segment in here.path.split(separator: "/") {
            path = path.child(String(segment))
            if here.server == nil && path.path == home { steps.removeAll() }
            steps.append(path)
        }
        if steps.isEmpty { steps.append(here) }
        for step in steps {
            let separator = NSImageView(image: symbol("chevron.right", "", 10))
            separator.contentTintColor = .tertiaryLabelColor
            crumbs.addArrangedSubview(separator)
            let b = PathButton(step.server == nil && step.path == home ? "个人" : step.name) { [weak self] in
                self?.navigate(step)
            }
            b.font = .systemFont(ofSize: 13, weight: step == here ? .semibold : .regular)
            b.tint = step == here ? .labelColor : .secondaryLabelColor
            b.toolTip = step.path
            crumbs.addArrangedSubview(b)
        }
        needsLayout = true
    }

    func updateBanner() {
        banner.isHidden = notice == nil
        nextButton.isEnabled = index == 3 || (online && !busy)
        message.stringValue = notice ?? ""
        message.toolTip = notice
        banner.subviews = [message, retryButton, cancelButton]
        retryButton.title = online ? "重试" : here.server == nil ? "重新读取" : "重新连接"
        retryButton.isHidden = busy || pending == nil
        cancelButton.title = online || busy ? "取消" : "本机"
        upButton.isEnabled = here.path != "/" && !busy && online
        needsLayout = true
        browser.sync()
    }

    func syncFocus() {
        layer?.borderColor = (focused ? NSColor.systemBlue : .clear).cgColor
        header.paint(focused ? NSColor.systemBlue.withAlphaComponent(0.065) : .textBackgroundColor)
        badge.paint(focused ? .systemBlue : .quaternaryLabelColor, 7)
        badge.tint = focused ? .white : .secondaryLabelColor
        for case let tile as Tile in grid.visibleItems() { tile.highlight() }
    }

    func locations() {
        let menu = NSMenu()
        for (name, path) in [
            ("个人目录", ""), ("桌面", "/Desktop"), ("下载", "/Downloads"), ("文稿", "/Documents"),
            ("应用程序", "/Applications"), ("磁盘根目录", "/"),
        ] {
            let target = path == "/" || path == "/Applications" ? path : Preferences.home.path + path
            menu.addItem(ActionItem(name) { [weak self] in self?.navigate(Location(path: target)) })
        }
        menu.addItem(ActionItem("前往文件夹…") { [weak self] in self?.browser.openFolder() })
        menu.addItem(.separator())
        menu.addItem(withTitle: "已保存的 SSH", action: nil, keyEquivalent: "")
        for server in browser.preferences.servers {
            menu.addItem(
                ActionItem(server.title + " · " + server.endpoint) { [weak self] in self?.navigate(server.location)
                })
        }
        if !browser.preferences.servers.isEmpty && browser.shown.count > 1 {
            let targets = NSMenu()
            for i in browser.shown where i != index {
                let hosts = NSMenu()
                for server in browser.preferences.servers {
                    hosts.addItem(
                        ActionItem(server.title) { [weak self] in self?.browser.panes[i].navigate(server.location)
                        })
                }
                targets.addItem(withTitle: "窗格 \(i+1)", action: nil, keyEquivalent: "").submenu = hosts
            }
            menu.addItem(withTitle: "打开到其他窗格", action: nil, keyEquivalent: "").submenu = targets
        }
        if server != nil { menu.addItem(ActionItem("复制远程路径") { [weak self] in self?.copyPath() }) }
        menu.addItem(ActionItem("管理 SSH 连接…") { [weak self] in self?.browser.settings(ssh: true) })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: locationButton.bounds.maxY + 3), in: locationButton)
    }

    func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(here.path, forType: .string)
    }
}
