import AppKit

enum Terminal {
    static let scripts = FileManager.default.temporaryDirectory.appendingPathComponent(
        "Folio-" + UUID().uuidString)
    static func clean() { try? FileManager.default.removeItem(at: scripts) }
    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    static func script(_ server: Server, _ path: String) throws -> String {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw Problem("远程目录不可用") }
        let remote =
            "cd " + quote(path)
            + " || { echo '无法进入远程目录，请在 Folio 的位置菜单复制远程路径。'; exit 1; }; exec \"${SHELL:-/bin/sh}\" -l"
        let args = try server.arguments(interactive: true) + [remote]
        return """
            #!/bin/sh
            /bin/rm -f "$0"
            /usr/bin/ssh \(args.map(quote).joined(separator:" "))
            if [ $? -ne 0 ]; then
              echo 'SSH 会话失败。服务器可能仅支持 SFTP，或无法进入目录。可在 Folio 位置菜单复制远程路径。'
              printf '按回车退出'
              read -r _
            fi
            """
    }
    @MainActor static func open(_ location: Location, server: Server?, app: String) throws {
        let workspace = NSWorkspace.shared
        guard
            let target = workspace.urlForApplication(
                withBundleIdentifier: app == "iTerm2" ? "com.googlecode.iterm2" : "com.apple.Terminal")
        else { throw Problem("\(app) 不可用，请在设置中选择另一款终端。") }
        let url: URL
        if let id = location.server {
            guard let server, server.id == id else { throw Problem("SSH 连接已删除") }
            try FileManager.default.createDirectory(
                at: scripts, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            url = scripts.appendingPathComponent(UUID().uuidString + ".command")
            try script(server, location.path).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } else {
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: location.path, isDirectory: &dir), dir.boolValue,
                FileManager.default.isReadableFile(atPath: location.path), access(location.path, X_OK) == 0
            else { throw Problem("目录不存在或没有访问权限，请刷新。") }
            url = location.url
        }
        workspace.open([url], withApplicationAt: target, configuration: .init()) { _, error in
            if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
        }
    }
}

extension Browser {
    func terminal() {
        let pane = current
        guard pane.online && !pane.busy else {
            NSSound.beep()
            return
        }
        do { try Terminal.open(pane.here, server: pane.server, app: preferences.terminal) } catch {
            let alert = NSAlert(error: error)
            alert.addButton(withTitle: "好")
            alert.addButton(withTitle: pane.server == nil ? "打开设置" : "复制远程路径")
            if alert.runModal() == .alertSecondButtonReturn {
                if pane.server == nil { settings() } else { pane.copyPath() }
            }
        }
    }

    func handle(_ e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == [.command, .shift], e.keyCode == 47 || e.charactersIgnoringModifiers == ">" {
            toggleHidden()
            return true
        }
        if flags == [.control, .option], e.charactersIgnoringModifiers?.lowercased() == "t" {
            terminal()
            return true
        }
        if e.keyCode == 53 {
            if (current.list.headerView as? FileHeaderView)?.cancelTrackingColumns() == true { return true }
            if current.searching {
                endSearch()
            } else if zoomed {
                zoom()
            } else if current.busy {
                current.cancel()
            } else if window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
            }
            return true
        }
        if e.keyCode == 48 && (flags == .control || flags == [.control, .shift]) {
            cycleTab(flags.contains(.shift) ? -1 : 1)
            return true
        }
        if window.firstResponder is NSTextView { return false }
        if e.keyCode == 48 && (flags.isEmpty || flags == .shift) {
            let i = shown.firstIndex(of: preferences.active) ?? 0
            focus(shown[(i + (flags == .shift ? shown.count - 1 : 1)) % shown.count])
            return true
        }
        let p = current
        if flags == [.command, .option] && e.keyCode == 124 {
            openNext(from: p)
            return true
        }
        if flags == .command {
            if let digit = Int(e.charactersIgnoringModifiers ?? ""), (1...9).contains(digit) {
                selectTab(digit == 9 ? book.space.tabs.count - 1 : digit - 1)
                return true
            }
            switch e.keyCode {
            case 125: if let selected = p.selected { p.enter(selected) }
            case 126: if p.here.path != "/" { p.navigate(p.here.parent) }
            default: return false
            }
            return true
        }
        guard flags.isEmpty else { return false }
        if e.keyCode == 49 {
            if !e.isARepeat, p.online, let selected = p.selected {
                preview.startSpacePreview(p, selected, at: e.timestamp)
            }
            return true
        }
        if e.keyCode == 36, let selected = p.selected {
            p.enter(selected)
            return true
        }
        if p.options.mode == .list && [123, 124].contains(e.keyCode), let node = p.selected {
            if e.keyCode == 124 && node.entry.folder && p.options.tree {
                p.list.expandItem(node)
            } else if e.keyCode == 123 {
                if p.list.isItemExpanded(node) {
                    p.list.collapseItem(node)
                } else if let parent = p.list.parent(forItem: node) {
                    p.list.selectRowIndexes([p.list.row(forItem: parent)], byExtendingSelection: false)
                }
            }
            return true
        }
        return false
    }

    func installMenu() {
        let bar = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let m = NSMenu(title: name)
            bar.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = m
            return m
        }
        let app = menu("Folio")
        app.addItem(ActionItem("设置…", key: ",") { [weak self] in self?.settings() })
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 Folio", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "隐藏 Folio", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: "隐藏其他应用", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "退出 Folio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = menu("文件")
        file.addItem(withTitle: "推出", action: #selector(ejectFocusedVolume), keyEquivalent: "e").target = self
        file.addItem(ActionItem("打开文件夹…", key: "o") { [weak self] in self?.openFolder() })
        file.addItem(ActionItem("刷新", key: "r") { [weak self] in if let p = self?.current { p.forceRefresh() } })
        let terminal = ActionItem("在当前目录打开终端", key: "t") { [weak self] in self?.terminal() }
        terminal.keyEquivalentModifierMask = [.control, .option]
        file.addItem(terminal)
        file.addItem(
            ActionItem("在下一窗格打开当前文件夹") { [weak self] in
                if let self { self.openNext(from: self.current) }
            })
        file.addItem(ActionItem("新建标签页", key: "t") { [weak self] in self?.newTab() })
        file.addItem(
            ActionItem("关闭标签页或窗口", key: "w") { [weak self] in
                guard let self else { return }
                if let panel = NSApp.keyWindow, panel !== self.window {
                    panel.performClose(nil)
                    return
                }
                if self.book.space.tabs.count > 1 {
                    self.closeTab(self.book.space.selected)
                } else {
                    self.window.performClose(nil)
                }
            })
        let tabs = menu("工作区")
        tabs.addItem(ActionItem("切换与管理工作区…") { [weak self] in self?.showSpaceMenu() })
        tabs.addItem(ActionItem("新建工作区…") { [weak self] in self?.promptSpace(copy: false) })
        tabs.addItem(ActionItem("将当前标签页另存为…") { [weak self] in self?.promptSpace(copy: true) })
        let toggle = ActionItem("显示或隐藏侧边栏", key: "s") { [weak self] in self?.toggleSidebar() }
        toggle.keyEquivalentModifierMask = [.command, .control]
        tabs.addItem(toggle)
        for direction in [-1, 1] {
            let item = ActionItem(direction < 0 ? "上一个标签页" : "下一个标签页", key: direction < 0 ? "[" : "]") {
                [weak self] in self?.cycleTab(direction)
            }
            item.keyEquivalentModifierMask = [.command, .shift]
            tabs.addItem(item)
        }
        let edit = menu("编辑")
        for (title, selector, key) in [
            ("撤销", "undo:", "z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"),
            ("全选", "selectAll:", "a"),
        ] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        edit.addItem(ActionItem("筛选当前目录", key: "f") { [weak self] in self?.beginSearch(all: false) })
        let global = ActionItem("搜索所有文件夹", key: "f") { [weak self] in self?.globalSearch() }
        global.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(global)
        let view = menu("显示")
        hiddenItem.keyEquivalentModifierMask = [.command, .shift]
        view.addItem(hiddenItem)
        let full = view.addItem(withTitle: "进入全屏幕", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        let go = menu("前往")
        go.addItem(ActionItem("后退", key: "[") { [weak self] in self?.travel(-1) })
        go.addItem(ActionItem("前进", key: "]") { [weak self] in self?.travel(1) })
        let windows = menu("窗口")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windows.addItem(.separator())
        windows.addItem(withTitle: "前置全部窗口", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar
    }
}
