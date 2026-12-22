import AppKit
import SwiftUI

struct SearchResults {
    var items: [SearchHit]
    var similar: Bool
    var limited: Bool
    var warning: String?
}

extension SearchIndex {
    nonisolated static func systemHits(_ query: SearchQuery, fuzzy: Bool, includeHidden: Bool = false, scope: SearchQuery.NameScope = .any, policy: IndexPolicy = IndexPolicy()) async throws -> ([SearchHit], Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["-0", query.spotlight(fuzzy: fuzzy, scope: scope)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        return try await withTaskCancellationHandler {
            defer {
                if process.isRunning { process.terminate() }
                try? pipe.fileHandleForReading.close()
            }
            var items = [SearchHit]()
            var buffer = Data()
            var checked = 0
            while true {
                try Task.checkCancellation()
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                buffer.append(data)
                while let end = buffer.firstIndex(of: 0) {
                    let path = String(decoding: buffer[..<end], as: UTF8.self)
                    buffer.removeSubrange(...end)
                    checked += 1
                    if !policy.excludes((path as NSString).deletingLastPathComponent),
                       let item = SearchHit(path: path, includeHidden: includeHidden),
                       !item.folder || !policy.excludes(path), query.matches(item, fuzzy: fuzzy) { items.append(item) }
                    if items.count >= 600 || checked >= 12000 { return (items, true) }
                }
            }
            process.waitUntilExit()
            if process.terminationStatus != 0 { throw Problem("Spotlight 查询失败") }
            return (items, false)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
    nonisolated func search(_ input: String, includeHidden: Bool = false) async throws -> SearchResults {
        let q = try SearchQuery(input)
        let rules = await policy
        var warning: String?
        for fuzzy in [false, true] {
            try Task.checkCancellation()
            async let system = Self.systemHits(q, fuzzy: fuzzy, includeHidden: includeHidden, policy: rules)
            var items = [SearchHit]()
            var limited = false
            do { items = try await find(q, fuzzy: fuzzy, includeHidden: includeHidden) } catch { warning = error.localizedDescription }
            do {
                let (more, clipped) = try await system
                limited = clipped || items.count == 600
                var seen = Set(items.map(\.path))
                items += more.filter { seen.insert($0.path).inserted }
                // mdfind streams in arbitrary order. Recover stronger matches only when truncated.
                if clipped && !fuzzy && !q.terms.isEmpty {
                    for scope in [SearchQuery.NameScope.prefix, .whole] {
                        try Task.checkCancellation()
                        let (preferred, truncated) = try await Self.systemHits(
                            q, fuzzy: false, includeHidden: includeHidden, scope: scope, policy: rules)
                        items += preferred.filter { seen.insert($0.path).inserted }
                        if !truncated { break }
                    }
                }
            } catch { warning = error.localizedDescription }
            try Task.checkCancellation()
            if !items.isEmpty || !q.canRelax || fuzzy {
                return SearchResults(
                    items: Array(q.sorted(items).prefix(500)), similar: fuzzy,
                    limited: limited || items.count > 500, warning: warning)
            }
        }
        return SearchResults(items: [], similar: false, limited: false, warning: warning)
    }
}

extension Browser {
    func indexDirectory(_ location: Location, _ entries: [Entry]) {
        guard !testMode && location.server == nil else { return }
        Task(priority: .utility) { [searchIndex] in try? await searchIndex.replace(location, entries, automatic: true) }
    }
}

@MainActor struct SearchPanel: View {
    unowned let browser: Browser
    let pane: Pane
    @ObservedObject var session: SearchSession
    var choice: SearchHit? { session.choice }
    private let filters = [
        ("文件夹", "folder:"), ("图片", "type:image"), ("PDF", "ext:pdf"),
        ("大于 10 MB", "size:>10mb"), ("最近 7 天", "dm:7d"),
    ]
    @ViewState private var terms = [String]()
    @ViewState private var similar = false
    @ViewState private var summary = ""
    @ViewState private var indexing = ""
    @ViewState private var job: Task<Void, Never>?
    @ViewState private var refresh = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("这台 Mac", systemImage: "desktopcomputer").font(.headline)
                Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if job != nil { SwiftUI.Button("停止建索引") { job?.cancel() } }
                Menu("索引") {
                    SwiftUI.Button("添加文件夹到索引…") { addFolder() }.disabled(job != nil)
                    SwiftUI.Button("清除补充索引") {
                        Task {
                            do {
                                try await browser.searchIndex.clear()
                                indexing = "已清除补充索引"
                                refresh += 1
                            } catch { indexing = error.localizedDescription }
                        }
                    }.disabled(job != nil)
                }.fixedSize()
            }
            HStack(spacing: 6) {
                ForEach(filters, id: \.1) { name, filter in
                    SwiftUI.Button(name) {
                        let field = browser.search
                        let text = field.stringValue
                        field.stringValue = text + (text.isEmpty || text.hasSuffix(" ") ? "" : " ") + filter + " "
                        browser.applySearch()
                        browser.window.makeFirstResponder(field)
                        field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
                    }
                }
            }.controlSize(.regular)
            ScrollViewReader { proxy in
                List(session.results, selection: $session.selected) { item in
                    HStack {
                        Image(systemName: item.folder ? "folder.fill" : "doc").foregroundStyle(
                            item.folder ? Color.blue : .secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(SearchHighlight.title(item.name, terms: terms, fuzzy: similar)).fontWeight(.medium)
                            Text(item.parent).font(.caption).foregroundStyle(.secondary)
                        }.lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let total = SizeStore.shared.knownSize(item) {
                            Text((total.partial ? "≥ " : "") + ByteCountFormatter.string(fromByteCount: total.bytes, countStyle: .decimal))
                                .font(.caption).help(total.partial ? "缓存的部分统计" : "缓存的文件夹大小")
                        } else if let bytes = item.bytes {
                            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).font(.caption)
                        }
                        if let modified = item.modified {
                            let dates = browser.fileDates.labels(modified)
                            Text(dates.display(full: browser.showsFullDates))
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                .lineLimit(1).fixedSize().help(dates.precise)
                        }
                    }.padding(.vertical, 3).contentShape(Rectangle()).tag(item.path)
                        .simultaneousGesture(TapGesture(count: 2).onEnded { browser.revealResult(item) })
                }
                .onChange(of: session.selected) { _, value in if let value { proxy.scrollTo(value) } }
                .overlay {
                    if session.results.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "magnifyingglass").font(.largeTitle)
                            Text(session.text.isEmpty ? "搜索 Spotlight 和 Folio 文件名索引" : summary)
                            Text("空格组合关键词，前置单引号可关闭相似匹配。").font(.callout)
                        }.foregroundStyle(.secondary)
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 10))
            }
            HStack {
                Text(indexing.isEmpty ? "可添加 Spotlight 未收录的文件夹。" : indexing)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                SwiftUI.Button("打开") {
                    if let choice {
                        if choice.folder {
                            browser.revealResult(choice)
                        } else {
                            browser.endSearch()
                            NSWorkspace.shared.open(URL(fileURLWithPath: choice.path))
                        }
                    }
                }.disabled(choice == nil)
                SwiftUI.Button("在窗格 \(pane.index+1) 定位") { if let choice { browser.revealResult(choice) } }
                    .disabled(choice == nil)
            }
        }
        .padding(16)
        .onChange(of: session.results.count) { _, _ in browser.layoutResults() }
        .onDisappear { job?.cancel() }
        .task(id: "\(session.revision)-\(refresh)-\(browser.showHidden)-\(session.text)") {
            session.results = []
            session.selected = nil
            summary = ""
            let raw = session.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { return }
            summary = "正在搜索…"
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
                let found = try await browser.searchIndex.search(raw, includeHidden: browser.showHidden)
                try Task.checkCancellation()
                terms = try SearchQuery(raw).terms
                similar = found.similar
                session.results = found.items
                session.selected = found.items.first?.path
                summary =
                    found.warning
                    ?? (found.items.isEmpty
                        ? "没有匹配项"
                        : (found.similar ? "相似结果 " : "") + (found.limited ? "显示前 " : "") + "\(found.items.count) 项")
            } catch { if !Task.isCancelled { summary = error.localizedDescription } }
        }
    }

    func addFolder() {
        let choose = NSOpenPanel()
        choose.showsHiddenFiles = browser.showHidden
        choose.canChooseFiles = false
        choose.canChooseDirectories = true
        guard choose.runModal() == .OK, let url = choose.url else { return }
        indexing = "正在建立索引…"
        job = Task {
            do {
                try await browser.searchIndex.build(Location(path: url.path), includeHidden: browser.showHidden) { count, skipped in
                    DispatchQueue.main.async { indexing = "已索引 \(count) 项 · 跳过 \(skipped) 个目录" }
                }
            } catch { indexing = Task.isCancelled ? "已停止，保留已完成的索引" : error.localizedDescription }
            job = nil
            refresh += 1
        }
    }
}
