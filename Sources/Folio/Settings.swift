import AppKit
import SwiftUI

typealias ViewState<T> = SwiftUI.State<T>

extension Browser {
    func settings(ssh: Bool = false) {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }
        guard window.attachedSheet == nil else { return }
        preview.dismiss()
        let view = SettingsView(
            browser: self, pane: current, section: ssh ? 2 : 0, layout: preferences.layout, terminal: preferences.terminal,
            options: current.options, servers: preferences.servers,
            rememberColumns: preferences.rememberColumns != false, fullDates: showsFullDates)
        let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
        panel.styleMask = [.titled, .closable]
        panel.title = "设置"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.setFrameOrigin(NSPoint(x: window.frame.midX - panel.frame.width / 2,
                                     y: window.frame.midY - panel.frame.height / 2))
        panel.setFrame(panel.constrainFrameRect(panel.frame, to: window.screen), display: false)
        settingsWindow = panel
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        sync()
    }

    func closeSettings() {
        settingsWindow?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = settingsWindow, let closing = notification.object as? NSWindow else { return }
        if closing === window {
            panel.close()
            return
        }
        guard closing === panel else { return }
        window.removeChildWindow(panel)
        settingsWindow = nil
        if NSApp.isActive && window.isVisible { window.makeKey() }
        focus(preferences.active)
    }

    // Let the original click reach the pane. Only the two toolbar shortcuts
    // consume it, so going back can't also navigate or reopen settings.
    func handleSettingsEvent(_ event: NSEvent) -> Bool {
        guard let panel = settingsWindow else { return false }
        if event.window === window && panel.attachedSheet != nil {
            panel.attachedSheet?.makeKeyAndOrderFront(nil)
            return true
        }
        guard panel.attachedSheet == nil else { return false }
        if event.type == .keyDown {
            guard event.window === panel || event.window === window else { return false }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard (flags.isEmpty && event.keyCode == 53) ||
                    (flags == .command && ["[", "w"].contains(event.charactersIgnoringModifiers ?? "")) else { return false }
            closeSettings()
            return true
        }
        guard event.window === window else { return false }
        let shortcut = [history.buttons[0], tools.buttons[1]].contains { button in
            !button.isHiddenOrHasHiddenAncestor && button.bounds.contains(button.convert(event.locationInWindow, from: nil))
        }
        closeSettings()
        return shortcut
    }

    func updateServers(_ servers: [Server]) {
        let old = preferences.servers
        preferences.servers = servers
        for previous in old where !servers.contains(previous) {
            let updated = servers.first { $0.id == previous.id }
            if previous.account != updated?.account || previous.auth != updated?.auth {
                Passwords.forget(previous)
            }
            if updated == nil {
                book.removeServer(previous.id)
                preferences.folderLayouts = preferences.folderLayouts?.filter { !$0.key.hasPrefix(previous.id.uuidString + ":") }
            }
            for pane in panes {
                if pane.pending?.0.server == previous.id { pane.cancel() }
                if updated == nil {
                    pane.state.back.removeAll { $0.server == previous.id }
                    pane.state.forward.removeAll { $0.server == previous.id }
                    pane.state.directories = pane.state.directories.filter {
                        !$0.key.hasPrefix(previous.id.uuidString + ":")
                    }
                }
                if pane.here.server == previous.id {
                    pane.offline("连接信息已更改，请重新连接")
                    if updated == nil {
                        pane.state.location = Location(path: Preferences.home.path)
                        if pane.state.directories[pane.here.key] == nil {
                            pane.state.current = DirectoryState(options: preferences.defaults)
                        }
                        pane.navigate(pane.here)
                    }
                }
            }
        }
        sync()
        save()
    }
}

@MainActor struct SettingsView: View {
    let browser: Browser
    let pane: Pane
    @ViewState var section: Int
    @ViewState var layout: Int
    @ViewState var terminal: String
    @ViewState var options: Options
    @ViewState var servers: [Server]
    @ViewState var rememberColumns: Bool
    @ViewState var fullDates: Bool
    @ViewState private var draft: Server?
    @ViewState private var feedback = ""

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                SwiftUI.Button { browser.closeSettings() } label: {
                    Label("返回", systemImage: "chevron.left")
                }.help("返回文件浏览 · Esc")
                Spacer()
                SwiftUI.Button("完成") { browser.closeSettings() }.keyboardShortcut(.defaultAction)
            }
            Picker("", selection: $section) {
                Text("窗口与显示").tag(0)
                Text("搜索与索引").tag(1)
                Text("SSH 连接").tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            if section == 2 { connections }
            else if section == 1 { IndexSettings(browser: browser, rules: browser.preferences.indexPolicy ?? IndexPolicy()) }
            else { appearance }
        }
        .padding(20).frame(width: 500, height: 610)
        .onExitCommand { browser.closeSettings() }
        .sheet(item: $draft) { value in
            ServerEditor(draft: value) { saved, open in
                draft = nil
                if let saved {
                    if let i = servers.firstIndex(where: { $0.id == saved.id }) {
                        servers[i] = saved
                    } else {
                        servers.append(saved)
                    }
                    browser.updateServers(servers)
                    if open {
                        DispatchQueue.main.async {
                            browser.closeSettings()
                            pane.navigate(saved.location)
                        }
                    }
                }
            }
        }
    }

    var connections: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("已保存的 SSH").font(.headline)
                Spacer()
                SwiftUI.Button("添加…") { draft = Server() }
            }
            List {
                if servers.isEmpty { Text("添加服务器后，可从任一窗格的位置菜单打开。").foregroundStyle(.secondary) }
                ForEach(servers) { s in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(s.title).bold()
                            Text(s.endpoint + "  " + s.start).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        SwiftUI.Button("打开") {
                            browser.closeSettings()
                            pane.navigate(s.location)
                        }
                        Menu {
                            SwiftUI.Button("编辑…") { draft = s }
                            if s.auth == .password {
                                SwiftUI.Button("清除钥匙串密码") { Passwords.forget(s) }
                            }
                            SwiftUI.Button("删除本机记录", role: .destructive) {
                                servers.removeAll { $0.id == s.id }
                                browser.updateServers(servers)
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }.menuStyle(.borderlessButton).fixedSize()
                    }.padding(.vertical, 5)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 10))
            Text("仅通过 SFTP 读取。保存地址不会联网，打开时请核对指纹。远程文件仅在快速查看时下载到临时目录。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    var appearance: some View {
        Form {
            Section("窗口与应用") {
                Picker("窗格布局", selection: $layout) {
                    ForEach(1...4, id: \.self) { i in Text(["单栏", "左右双栏", "左大右二", "四宫格"][i - 1]).tag(i) }
                }
                Toggle("显示完整日期和时间", isOn: $fullDates)
                    .help("关闭时简化显示今天、昨天和今年的日期。悬停可查看精确到秒的时间。")
                    .onChange(of: fullDates) { _, enabled in
                        browser.preferences.fullDates = enabled
                        browser.refreshFileDates()
                        browser.saveSoon()
                    }
                Toggle("按文件夹记忆列宽和列顺序", isOn: $rememberColumns)
                    .help("未单独设置的文件夹继承上级布局。关闭后共用全局布局。")
                    .onChange(of: rememberColumns) { _, enabled in
                        browser.preferences.rememberColumns = enabled
                        browser.refreshColumns()
                    }
                Picker("终端应用", selection: $terminal) { ForEach(["iTerm2", "系统终端"], id: \.self) { Text($0) } }
            }
            Section("窗格 \(pane.index+1) · \(pane.here.name)") {
                Picker("视图", selection: $options.mode) { ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) } }
                Picker("排序方式", selection: $options.field) {
                    ForEach(Field.allCases, id: \.self) { Text($0.rawValue) }
                }
                Picker("方向", selection: $options.descending) {
                    Text("升序").tag(false)
                    Text("降序").tag(true)
                }
                Toggle("文件夹置顶", isOn: $options.foldersFirst)
                Picker("缩略图与行高", selection: $options.scale) {
                    Text("小 · 40 pt").tag(0)
                    Text("中 · 64 pt").tag(1)
                    Text("大 · 96 pt").tag(2)
                }
                Toggle("显示文件大小", isOn: $options.sizes)
                Toggle("自动计算本地文件夹大小", isOn: $options.calculate).disabled(pane.here.server != nil)
                Toggle("列表允许就地展开", isOn: $options.tree)
                Toggle("记住展开位置", isOn: $options.retain)
            }
            HStack {
                SwiftUI.Button("设为新目录默认") {
                    browser.preferences.defaults = options
                    feedback = "已保存"
                }
                SwiftUI.Button("恢复默认") {
                    options = browser.preferences.defaults
                    feedback = "已恢复"
                }
                Text(feedback).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
            .onChange(of: layout) { _, value in
                browser.preferences.layout = value
                browser.zoomed = false
                browser.arrange()
            }
            .onChange(of: terminal) { _, value in
                browser.preferences.terminal = value
                browser.sync()
            }
            .onChange(of: options) { _, value in pane.change(value) }
    }
}

@MainActor struct ServerEditor: View {
    @ViewState var draft: Server
    let finish: (Server?, Bool) -> Void
    @ViewState private var address = ""
    @ViewState private var errorText = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("SSH 连接").font(.title2.bold())
            TextField("ssh://dev@server.example.com:2222/srv/app", text: $address)
                .onChange(of: address) { _, input in
                    if input.isEmpty { return }
                    do {
                        var copy = draft
                        copy.auth = .agent
                        try copy.parse(input)
                        copy.auth = draft.auth
                        draft = copy
                        errorText = ""
                    } catch { errorText = error.localizedDescription }
                }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Text("名称")
                    TextField("例如 开发机", text: $draft.alias)
                }
                GridRow {
                    Text("主机")
                    TextField("server.example.com", text: $draft.host)
                }
                GridRow {
                    Text("端口")
                    TextField("22", value: $draft.port, format: .number.grouping(.never))
                }
                GridRow {
                    Text("用户名")
                    TextField("dev", text: $draft.user)
                }
                GridRow {
                    Text("起始目录")
                    TextField("留空使用服务器初始目录", text: $draft.start)
                }
                GridRow {
                    Text("认证方式")
                    Picker("", selection: $draft.auth) {
                        ForEach(Auth.allCases, id: \.self) { Text($0.rawValue) }
                    }.labelsHidden()
                }
                if draft.auth == .key {
                    GridRow {
                        Text("密钥文件")
                        HStack {
                            TextField("私钥的绝对路径", text: $draft.key)
                            SwiftUI.Button("选择…") {
                                let panel = NSOpenPanel()
                                panel.showsHiddenFiles = true
                                panel.directoryURL = Preferences.home.appendingPathComponent(".ssh")
                                if panel.runModal() == .OK, let url = panel.url { draft.key = url.path }
                            }
                        }
                    }
                }
            }
            Text(errorText).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            HStack {
                SwiftUI.Button("取消") { finish(nil, false) }.keyboardShortcut(.cancelAction)
                Spacer()
                SwiftUI.Button("保存") { submit(false) }.keyboardShortcut(.defaultAction)
                SwiftUI.Button("保存并打开") { submit(true) }
            }
        }.padding(22).frame(width: 462)
    }
    func submit(_ open: Bool) {
        do {
            if !address.isEmpty {
                var check = draft
                try check.parse(address)
            }
            try draft.validate()
            finish(draft, open)
        } catch { errorText = error.localizedDescription }
    }
}

@MainActor private struct IndexSettings: View {
    let browser: Browser
    @ViewState var rules: IndexPolicy
    @ViewState private var name = ""

    private var candidate: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        !["", ".", ".."].contains(candidate) && !candidate.contains("/")
            && !rules.excluded.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("排除的文件夹名称").font(.headline)
            Text("所有文件夹搜索会略过这些同名目录及其内容，不区分大小写。当前文件夹筛选不受影响。")
                .font(.callout).foregroundStyle(.secondary)
            List(rules.excluded, id: \.self) { value in
                HStack {
                    Text(value).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    SwiftUI.Button { rules.excluded.removeAll { $0 == value } } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.borderless).help("移除 \(value)")
                }.padding(.vertical, 3)
            }.clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                TextField("文件夹名称，例如 build", text: $name)
                    .onSubmit { add() }
                SwiftUI.Button("添加") { add() }.disabled(!valid)
                SwiftUI.Button("恢复默认列表") { rules.excluded = IndexPolicy().excluded }
            }
            Toggle("浏览时自动索引网络挂载目录", isOn: $rules.automaticNetwork)
            Text("关闭后仍可手动添加网络目录。已有索引会保留，可在全局搜索的「索引」菜单中清除。SSH 目录始终不建索引。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 6)
        .onChange(of: rules) { _, value in
            browser.preferences.indexPolicy = value
            browser.saveSoon()
            Task {
                await browser.searchIndex.configure(value)
                browser.global?.revision += 1
            }
        }
    }

    private func add() {
        guard valid else { return }
        rules.excluded.append(candidate)
        name = ""
    }
}
