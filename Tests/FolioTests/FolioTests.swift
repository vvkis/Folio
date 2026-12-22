import Foundation
import Testing

@testable import Folio

private func makeFolder() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "Folio tests 中文 ' " + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    return dir.resolvingSymlinksInPath()
}

@Test func sorting() {
    func file(_ name: String, _ size: Int64?, _ folder: Bool = false) -> Entry {
        Entry(
            location: Location(path: "/" + name), folder: folder, link: false, identity: name, bytes: size,
            modified: nil)
    }
    var o = Options()
    o.field = .size
    o.descending = true
    let items = [file("x", nil), file("图 10", 101), file("图 2", 101), file("dir", 1, true), file("2", 3)]
    #expect(items.sorted(by: o.precedes).map(\.name) == ["dir", "图 2", "图 10", "2", "x"])
    o.foldersFirst = false
    o.descending = false
    #expect(items.sorted(by: o.precedes).map(\.name) == ["dir", "2", "图 2", "图 10", "x"])
}

@Test func paneHistoryAndRestore() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    var config = Preferences(paths: ["/a", "/a", "/c", "/d"])
    config.active = 3
    config.layout = 2
    #expect(config.visible(zoom: false) == [0, 1])
    #expect(config.visible(zoom: true) == [3])
    var first = config.panes[0]
    first.current.expanded.insert("/a/sub")
    first.current.scroll["列表"] = 82
    first.current.options.scale = 2
    config.defaults.mode = .gallery
    let remote = Location(server: UUID(), path: "/a")
    first.arrive(remote, direction: 0, defaults: config.defaults)
    #expect(first.current.options.mode == .gallery)
    first.arrive(first.back.last!, direction: -1, defaults: config.defaults)
    #expect(first.forward == [remote])
    #expect(first.current.options.mode == .list)
    #expect(first.current.expanded.contains("/a/sub"))
    #expect(config.panes[1].current.options.mode == .icons)
    config.panes[0] = first
    let url = root.appendingPathComponent("session.json")
    try config.save(to: url)
    let restored = try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: url))
    #expect(restored.panes[0].current.scroll["列表"] == 82)
    #expect(restored.panes[0].current.options.scale == 2)
}

@Test func localIdentityLinksAndSize() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let folder = Location(path: dir.path)
    let name = dir.appendingPathComponent("folder")
    try FileManager.default.createDirectory(at: name, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("cycle"), withDestinationURL: dir)
    let file = name.appendingPathComponent("a.txt")
    try Data(repeating: 1, count: 1037).write(to: file)
    let total = try Local.size(folder, stopped: { false })
    #expect(total == 1037)
    #expect(try Local.list(folder).first { $0.link }?.folder == false)
    #expect(throws: CancellationError.self) { try Local.size(folder, stopped: { true }) }
    let before = try Local.list(folder.child("folder")).first!.identity
    try Data([2]).write(to: file, options: .atomic)
    #expect(try Local.list(folder.child("folder")).first?.identity != before)
}

@Test func sshAddressAndQuoting() throws {
    var s = Server()
    try s.parse("ssh://dev@server.example.com:2222/srv/test%20dir")
    #expect(s.start == "/srv/test dir" && s.port == 2222 && s.user == "dev")
    #expect(throws: Problem.self) { try s.parse("ssh://dev:password@example.com") }
    #expect(throws: Problem.self) { try s.parse("ssh://dev@example.com:99999") }
    #expect(throws: Problem.self) { try s.parse("ssh://-option/") }
    #expect(try s.arguments(interactive: false).contains("StrictHostKeyChecking=ask"))
    #expect(try s.arguments(interactive: true).contains("StrictHostKeyChecking=yes"))
    let path = "/tmp/中文 ' \" $(echo test)\nline"
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "printf '%s' " + Terminal.quote(path)]
    process.standardOutput = output
    try process.run()
    process.waitUntilExit()
    #expect(output.fileHandleForReading.readDataToEndOfFile() == Data(path.utf8))
}

@Test func readOnlySFTP() async throws {
    signal(SIGPIPE, SIG_IGN)
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let src = dir.appendingPathComponent("测试 ' $ name.txt")
    let payload = Data(repeating: 42, count: 99999)
    try payload.write(to: src)
    let dest = dir.appendingPathComponent("copy")
    try FileManager.default.createDirectory(
        at: dir.appendingPathComponent("子目录"), withIntermediateDirectories: false)
    let session = SFTP(server: nil)
    defer { session.stop() }
    let (canonical, items) = try await session.list(Location(server: UUID(), path: dir.path))
    try Data([1, 2, 3]).write(to: dir.appendingPathComponent("子目录/.hidden"))
    let (_, nested) = try await session.list(canonical.child("子目录"), includeHidden: true)
    #expect(nested.count == 1 && nested.first?.hidden == true)
    let remoteTotal = try await session.measure(canonical)
    #expect(remoteTotal.bytes == 100002 && !remoteTotal.partial && remoteTotal.disk == nil)
    #expect(items.count == 2)
    #expect(items.filter(\.folder).count == 1)
    let file = try #require(items.first { !$0.folder })
    #expect(file.bytes == 99999)
    try await session.download(file, to: dest) { _ in }
    #expect(try Data(contentsOf: dest) == payload)
    let task = Task {
        try await session.download(file, to: dir.appendingPathComponent("partial")) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    let (_, after) = try await session.list(Location(server: UUID(), path: dir.path))
    #expect(after.contains { $0.name == file.name })
    var corrupted = Packet(data: Data([255, 255, 255, 255]))
    #expect(throws: Problem.self) { try corrupted.bytes() }
}

@Test func searchIndexAndFilters() async throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sub = dir.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
    let report = sub.appendingPathComponent("Report 设计.pdf")
    try Data(repeating: 0, count: 2380).write(to: report)
    let index = SearchIndex(file: dir.appendingPathComponent(".index.sqlite"))
    try await index.build(Location(path: dir.path)) { _, _ in }
    let q = try SearchQuery("设计 ext:pdf;docx size:1kb..3kb dm:today")
    let hits = try await index.find(q, fuzzy: false)
    #expect(hits.map(\.path) == [report.path])
    #expect(try await index.find(SearchQuery("rprt"), fuzzy: true).count == 1)
    #expect(try SearchQuery("'rprt").canRelax == false)
    #expect(try await index.find(SearchQuery("folder: nested"), fuzzy: false).count == 1)
    #expect(try await index.find(SearchQuery("size:>100mb"), fuzzy: false).isEmpty)
    try FileManager.default.removeItem(at: report)
    #expect(try await index.find(q, fuzzy: false).isEmpty)
    try await index.clear()
    #expect(try await index.find(SearchQuery("folder:"), fuzzy: false).isEmpty)
}

@Test func storageSemantics() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("sparse")
    try Data([1]).write(to: file)
    let writer = try FileHandle(forWritingTo: file)
    try writer.truncate(atOffset: 16_777_216)
    try writer.close()
    try FileManager.default.linkItem(at: file, to: dir.appendingPathComponent("second"))
    let total = try Walk.scan(dir.path, stopped: { false }, seed: { _, _, _ in })
    let info = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(info[.size] as? Int == 16_777_216)
    #expect(total.bytes == 33_554_432)
    #expect(total.multipleLinks)
    #expect(total.disk == (try Local.list(Location(path: dir.path))).first?.allocated)
    try Data([1]).write(to: dir.appendingPathComponent(".placeholder.icloud"))
    let partial = try Walk.scan(dir.path, stopped: { false }, seed: { _, _, _ in })
    #expect(partial.partial && partial.bytes == total.bytes)
    let denied = dir.appendingPathComponent("denied")
    try FileManager.default.createDirectory(at: denied, withIntermediateDirectories: false)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }
    let result = try Walk.scan(denied.path, stopped: { false }, seed: { _, _, _ in })
    #expect(result.failure == "无权限")
}

@Test @MainActor func sharedSizeRequests() async throws {
    let base = try makeFolder()
    defer { try? FileManager.default.removeItem(at: base) }
    let dir = base.appendingPathComponent("parent/one/two")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let data = dir.appendingPathComponent("item")
    try Data([1, 2, 3]).write(to: data)
    let root = try Local.list(Location(path: base.path)).first!
    let leaf = try Local.list(Location(path: dir.deletingLastPathComponent().path)).first!
    let store = SizeStore()
    let owners = (0..<4).map { _ in NSObject() }
    var totals = [Int64]()
    func request(_ e: Entry, _ i: Int) {
        store.request(e, owner: ObjectIdentifier(owners[i]), priority: 1, remote: nil, manual: false) { result in
            if let result { totals.append(result.bytes) }
        }
    }
    for i in 0..<4 { request(root, i) }
    for _ in 0..<100 where totals.count < 4 { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(store.scans == 1 && store.joins == 3)
    #expect(totals == [3, 3, 3, 3])
    for i in 0..<4 { request(root, i) }
    request(leaf, 0)
    #expect(store.hits == 5 && store.scans == 1)
    store.lifetime = 0
    #expect(store.cached(root)?.stale == true && store.cached(root)?.total.bytes == 3)
    store.lifetime = 600
    store.invalidate([leaf.location])
    #expect(store.cached(root)?.stale == true)
    request(root, 0)
    store.invalidate([leaf.location])
    try Data(repeating: 0, count: 91).write(to: data)
    request(root, 1)
    for _ in 0..<100 where totals.count < 10 { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(totals.count == 10 && totals.last == 91)
    #expect(store.peak <= 2)
}

@Test func workspaceMigrationAndRoundTrip() throws {
    let base = try makeFolder()
    defer { try? FileManager.default.removeItem(at: base) }
    var old = Preferences(paths: ["/a", "/b", "/c", "/d"])
    old.active = 2
    old.panes[2].current.expanded = ["/c/child"]
    old.panes[1].current.options.retain = false
    old.panes[1].current.expanded = ["/b/temp"]
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
    json["ratios"] = ["main": 0.63]
    let legacy = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(legacy.library == nil)
    var book = WorkspaceBook(legacy)
    #expect(book.sections == [.workspace, .favorites, .locations])
    book.moveSection(.locations, to: .workspace)
    #expect(book.sections == [.locations, .workspace, .favorites])
    book.moveSection(.workspace, to: .favorites)
    book.moveSection(.favorites, to: .favorites)
    let remote = Location(server: UUID(), path: "/app")
    book.add(BrowserTab(at: remote, defaults: Options()))
    book.spaces.append(Workspace(name: "第二组", tabs: [BrowserTab(at: Location(path: "/new"), defaults: Options())]))
    book.index = 1
    book.favorites = [remote, Location(path: "/a")]
    book.hidden = true
    old.library = book
    let file = base.appendingPathComponent("session.json")
    try old.save(to: file)
    let saved = try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: file))
    var restored = try #require(saved.library)
    #expect(restored.valid && restored.hidden && restored.tab.location.path == "/new")
    restored.index = 0
    #expect(restored.sections == [.locations, .favorites, .workspace])
    #expect(restored.space.selected == 1 && restored.tab.location == remote)
    restored.removeServer(remote.server!)
    #expect(restored.favorites == [Location(path: "/a")] && restored.tab.location.server == nil)
    restored.close(1)
    restored.close(0)
    #expect(restored.space.tabs.count == 1 && restored.tab.active == 2)
    let encoded = try String(contentsOf: file, encoding: .utf8)
    #expect(!encoded.contains("\"ratios\""))
    #expect(restored.tab.panes[2].current.expanded.contains("/c/child"))
    #expect(restored.tab.panes[1].current.expanded.isEmpty)
}

@Test func inheritedFileColumns() throws {
    let base = Location(path: "/work")
    let project = base.child("Folio")
    let child = project.child("Sources").child("Folio")
    let first = ListLayout(order: [.size, .date, .name], widths: [Field.date.rawValue: 180])
    let second = ListLayout(order: [.date, .name, .size], widths: [Field.size.rawValue: 100])
    var prefs = Preferences(paths: Array(repeating: child.path, count: 4))
    #expect(prefs.columns(at: child) == ListLayout() && prefs.folderLayouts == nil)
    prefs.setColumns(first, at: base)
    for pane in prefs.panes { #expect(prefs.columns(at: pane.location) == first) }
    #expect(prefs.folderLayouts?.count == 1)
    #expect(prefs.columns(at: Location(path: "/work2")) == ListLayout())
    #expect(prefs.columns(at: Location(server: UUID(), path: child.path)) == ListLayout())
    prefs.setColumns(second, at: project)
    #expect(prefs.columns(at: child) == second)
    prefs.setColumns(first, at: child)
    #expect(prefs.columns(at: child) == first)
    prefs.setColumns(nil, at: child)
    prefs.rememberColumns = false
    prefs.setColumns(first, at: project)
    #expect(prefs.columns(at: Location(path: "/elsewhere")) == first)
    #expect(prefs.columns(at: child) == first)
    var saved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
    #expect(saved.rememberColumns == false)
    saved.rememberColumns = true
    #expect(saved.columns(at: child) == second)
    #expect(saved.folderLayouts?.count == 2)
    #expect(saved.columns(at: Location(path: "/other")) == first)
}

@Test func tabInsertionPreservesIdentity() throws {
    var book = WorkspaceBook(Preferences(paths: ["/a", "/b", "/c", "/d"]))
    for path in ["/two", "/three", "/four"] { book.add(BrowserTab(at: Location(path: path), defaults: Options())) }
    let ids = book.space.tabs.map(\.id)
    book.moveTab(from: 0, to: 3)
    #expect(book.space.tabs.map(\.id) == [ids[1], ids[2], ids[3], ids[0]])
    #expect(book.tab.id == ids[3] && book.space.selected == 2)
    book.moveTab(from: 2, to: 0)
    book.moveTab(from: 2, to: 4)
    let restored = try JSONDecoder().decode(WorkspaceBook.self, from: JSONEncoder().encode(book))
    #expect(restored.space.tabs.map(\.id) == [ids[3], ids[1], ids[2], ids[0]])
    #expect(restored.tab.id == ids[3] && restored.space.selected == 0)
}

@Test @MainActor func compactDatesAndMidnight() throws {
    let iso = ISO8601DateFormatter()
    func at(_ time: String) -> Date { iso.date(from: time)! }
    let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
    let now = at("2026-01-01T00:01:00+08:00")
    let dates = FileDates(now: now, zone: shanghai)
    #expect(dates.labels(now).compact == "今天 00:01")
    let previous = dates.labels(at("2025-12-31T23:59:04+08:00"))
    #expect(previous.compact == "昨天 23:59")
    #expect(previous.full == "2025/12/31 23:59")
    #expect(previous.precise == "2025/12/31 23:59:04")
    #expect(dates.labels(at("2025-01-02T02:00:00+08:00")).compact == "2025/1/2")
    #expect(dates.labels(at("2026-01-02T05:00:00+08:00")).compact == "1月2日")
    #expect(dates.labels(nil).compact == "—")
    let next = FileDates(now: at("2026-01-03T00:00:00+08:00"), zone: shanghai)
    #expect(next.labels(now).compact == "1月1日")
    let utc = FileDates(now: now, zone: TimeZone.gmt)
    #expect(utc.labels(now).compact == "今天 16:01")
}

@Test @MainActor func calendarDaysAcrossDST() throws {
    let iso = ISO8601DateFormatter()
    let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let after = FileDates(now: iso.date(from: "2026-11-02T00:01:00-08:00")!, zone: zone)
    #expect(after.labels(iso.date(from: "2026-11-01T00:03:00-07:00")).compact == "昨天 00:03")
    let spring = FileDates(now: iso.date(from: "2026-03-09T00:01:00-07:00")!, zone: zone)
    #expect(spring.labels(iso.date(from: "2026-03-07T23:59:00-08:00")).compact == "3月7日")
}

@Test func workspacePinsAreIndependent() throws {
    let prefs = Preferences(paths: ["/code", "/b", "/c", "/d"])
    var book = WorkspaceBook(prefs)
    let code = book.tab.location
    book.favorites = [code]
    book.add(BrowserTab(at: code, defaults: Options()))
    let current = book.tab.id
    book.setPinnedFolder(code, pinned: true, defaults: Options())
    #expect(book.space.pinCount == 1 && book.tab.id == current && book.space.selected == 0)
    book.capture(prefs.panes[0], for: book.tab.id)
    book.add(BrowserTab(at: code, defaults: Options()))
    #expect(book.space.selected == 1 && !book.tab.pinned)
    book.moveTab(from: 0, to: 2)
    book.close(0)
    #expect(book.space.tabs.first?.id == current && book.space.tabs.count == 3)
    let other = code.child("Sources")
    let original = book.tab.id
    book.setPinnedFolder(other, pinned: true, defaults: Options())
    book.setPinnedFolder(other, pinned: true, defaults: Options())
    #expect(book.space.pinCount == 2 && book.tab.id == original)
    book.spaces.append(Workspace(name: "Other", tabs: [BrowserTab(prefs)]))
    book.index = 1
    #expect(book.space.pinCount == 0 && book.favorites == [code])
    var restored = try JSONDecoder().decode(WorkspaceBook.self, from: JSONEncoder().encode(book))
    restored.index = 0
    restored.setPinnedFolder(code, pinned: false, defaults: Options())
    #expect(restored.space.pinCount == 1 && restored.space.tabs.first?.location == other)
    #expect(restored.favorites == [code] && restored.tab.id == original)
}

@Test func temporaryTabsOnSwitch() throws {
    var book = WorkspaceBook(Preferences(paths: ["/code", "/b", "/c", "/d"]))
    let original = book.tab.id
    book.setPin(true, at: 0)
    book.add(BrowserTab(at: Location(path: "/temporary"), defaults: Options()))
    book.spaces.append(Workspace(name: "其他", tabs: [book.tab]))
    book.switchSpace(to: 0, defaults: Options())
    #expect(book.space.tabs.count == 2)
    book.switchSpace(to: 1, defaults: Options())
    #expect(book.tab.location.path == Preferences.home.path)
    book.switchSpace(to: 0, defaults: Options())
    let restored = try JSONDecoder().decode(WorkspaceBook.self, from: JSONEncoder().encode(book))
    #expect(restored.valid && restored.space.tabs.count == 1 && restored.tab.id == original)
}

@Test func hiddenFilesAndIndex() async throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let folder = Location(path: dir.path)
    for name in ["visible", ".secret", "flagged"] {
        try Data().write(to: dir.appendingPathComponent(name))
    }
    #expect(chflags(dir.appendingPathComponent("flagged").path, UInt32(UF_HIDDEN)) == 0)
    #expect(try Local.list(folder).map(\.name) == ["visible"])
    let all = try Local.list(folder, includeHidden: true)
    #expect(all.filter(\.hidden).map(\.name).sorted() == [".secret", "flagged"])
    let index = SearchIndex(file: dir.appendingPathComponent(".index.sqlite"))
    try await index.replace(folder, all)
    let nested = dir.appendingPathComponent(".nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
    try Data().write(to: nested.appendingPathComponent("inside"))
    let inside = try SearchQuery("inside")
    try await index.build(folder) { _, _ in }
    #expect(try await index.find(inside, fuzzy: false, includeHidden: true).isEmpty)
    try await index.build(folder, includeHidden: true) { _, _ in }
    #expect(try await index.find(inside, fuzzy: false, includeHidden: true).count == 1)
    #expect(try await index.find(inside, fuzzy: false).isEmpty)
    for name in ["secret", "flagged"] {
        let query = try SearchQuery(name)
        #expect(try await index.find(query, fuzzy: false).isEmpty)
        #expect(try await index.find(query, fuzzy: false, includeHidden: true).count == 1)
    }
}

@Test func sessionUpgradeAndReinstall() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("session.json")
    let backup = dir.appendingPathComponent("session.previous.json")
    let first = SessionStore(file: file)
    var prefs = first.load()
    #expect(first.warning == nil)
    prefs.layout = 2
    prefs.active = 1
    prefs.showHidden = true
    prefs.fullDates = true
    prefs.terminal = "系统终端"
    prefs.servers = [Server(host: "example.invalid")]
    prefs.folderLayouts = ["local:/a": ListLayout(widths: ["名称": 260])]
    var book = WorkspaceBook(prefs)
    book.setPin(true, at: 0)
    book.favorites = [Location(path: "/a")]
    book.spaces.append(Workspace(name: "另一个工作区", tabs: [BrowserTab(prefs)]))
    prefs.library = book
    try first.save(prefs)
    let original = try Data(contentsOf: file)
    let install = SessionStore(file: file)
    let loaded = install.load()
    #expect(install.warning == nil && loaded.library?.spaces.count == 2)
    #expect(loaded.library?.tab.pinned == true && loaded.library?.favorites == book.favorites)
    #expect(loaded.showHidden == true && loaded.fullDates == true && loaded.servers == prefs.servers)
    #expect(loaded.terminal == prefs.terminal && loaded.folderLayouts == prefs.folderLayouts)
    try install.save(loaded)
    #expect(try Data(contentsOf: backup) == original)
    let broken = Data("bad JSON".utf8)
    try broken.write(to: file)
    let recovery = SessionStore(file: file)
    let restored = recovery.load()
    #expect(recovery.warning != nil && restored.library?.tab.id == book.tab.id)
    try recovery.save(restored)
    let preserved = try #require(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .first { $0.lastPathComponent.hasPrefix("session.unreadable-") })
    #expect(try Data(contentsOf: preserved) == broken)
    #expect(SessionStore(file: file).load().library?.favorites == book.favorites)
}

@Test func sessionRefusesDestructiveFallback() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("session.json")
    let store = SessionStore(file: file)
    let initial = store.load()
    let broken = Data("{}".utf8)
    try broken.write(to: file)
    #expect(throws: Problem.self) { try store.save(initial) }
    let fallback = store.load()
    #expect(store.warning != nil)
    #expect(throws: Problem.self) { try store.save(fallback) }
    #expect(try Data(contentsOf: file) == broken)
}

@Test func sessionFixtureRoundTrip() throws {
    guard let path = ProcessInfo.processInfo.environment["FOLIO_SESSION_FIXTURE"] else { return }
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("session.json")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: file)
    let store = SessionStore(file: file)
    let value = store.load()
    try #require(store.warning == nil && value.library?.valid == true)
    try store.save(value)
    let reloaded = SessionStore(file: file).load()
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let unchanged = try encoder.encode(value) == encoder.encode(reloaded)
    #expect(unchanged)
}

@Test func legacyWorkspaceDirectories() throws {
    var prefs = Preferences(paths: ["/a", "/b", "/c", "/d"])
    prefs.active = 3
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(BrowserTab(prefs))) as? [String: Any])
    json["layout"] = 4
    json["pinnedPane"] = 1
    let old = try JSONDecoder().decode(BrowserTab.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(old.location.path == "/b")
    var book = WorkspaceBook(prefs)
    book.tab = old
    book.capture(prefs.panes[3], for: old.id, navigated: true)
    #expect(book.tab.location.path == "/b")
    book.setPin(false, at: 0)
    #expect(book.tab.location.path == "/b")
    let saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(book.tab)) as? [String: Any])
    #expect(saved["layout"] == nil)
}
