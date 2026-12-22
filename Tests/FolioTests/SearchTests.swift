import Foundation
import Testing
@testable import Folio

private struct Fixture {
    let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
    var root: Location { Location(path: base.appendingPathComponent("Root").path) }
    var index: SearchIndex { SearchIndex(file: base.appendingPathComponent("test.sqlite")) }
    func write(_ path: String) throws {
        let url = root.url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([42]).write(to: url)
    }
    func clean() { try? FileManager.default.removeItem(at: base) }
}

@Test func rankBeforeTruncation() async throws {
    let f = Fixture()
    defer { f.clean() }
    let index = f.index
    for name in ["ExactFile", "exactfile-old"] {
        try f.write(name)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: f.root.child(name).path)
    }
    for i in 0..<605 { try f.write("xexactfile-\(i)") }
    try await index.replace(f.root, Local.list(f.root))
    let hits = try await index.find(SearchQuery("exactfile"), fuzzy: false)
    #expect(hits.count == 600)
    #expect(hits.prefix(2).map(\.name) == ["ExactFile", "exactfile-old"])
}

@Test func fuzzySQLMetacharacters() async throws {
    let f = Fixture()
    defer { f.clean() }
    let index = f.index
    for c in ["_", "%", "!"] { try f.write("P1\(c)x2") }
    try await index.replace(f.root, Local.list(f.root))
    for c in ["_", "%", "!"] {
        let q = try SearchQuery("p\(c)2")
        #expect(try await index.find(q, fuzzy: false).isEmpty)
        let hits = try await index.find(q, fuzzy: true)
        #expect(hits.map(\.name) == ["P1\(c)x2"])
    }
}

@Test func indexedSubtreeFollowsRenamesAndMoves() async throws {
    let f = Fixture()
    defer { f.clean() }
    try f.write("old%_/deep/uniquechild.txt")
    try f.write("old%_suffix/unrelated.txt")
    try f.write("dest/existing")
    let index = f.index
    try await index.build(f.root) { _, _ in }
    let q = try SearchQuery("uniquechild")
    let moved = f.root.child("新文件夹")
    try FileManager.default.moveItem(at: f.root.child("old%_").url, to: moved.url)
    try await index.replace(f.root, Local.list(f.root))
    let first = try await index.find(q, fuzzy: false)
    #expect(first.map(\.path) == [moved.child("deep/uniquechild.txt").path])
    let next = f.root.child("dest/renamed")
    try FileManager.default.moveItem(at: moved.url, to: next.url)
    let reopened = f.index
    try await reopened.replace(f.root, Local.list(f.root))
    let second = try await reopened.find(q, fuzzy: false)
    #expect(second.map(\.path) == [next.child("deep/uniquechild.txt").path])
    #expect(try await reopened.find(SearchQuery("unrelated"), fuzzy: false).count == 1)
    try FileManager.default.removeItem(at: next.url)
    try await reopened.replace(next.parent, Local.list(next.parent))
    try f.write("dest/renamed/deep/uniquechild.txt")
    #expect(try await reopened.find(q, fuzzy: false).isEmpty)
}

@Test func exclusionsAndNetworkPolicy() async throws {
    let f = Fixture()
    defer { f.clean() }
    let index = f.index
    var rules = IndexPolicy()
    #expect(!rules.allows(f.root, automatic: true, local: false))
    #expect(rules.allows(f.root, automatic: false, local: false))
    rules.automaticNetwork = true
    #expect(rules.allows(f.root, automatic: true, local: false))
    #expect(!rules.allows(Location(server: UUID(), path: "/"), automatic: false, local: true))
    try f.write("NODE_MODULES/omit")
    try f.write("src/keep")
    try f.write("src-copy/keep")
    try f.write("other/DerivedData")
    try await index.build(f.root) { _, _ in }
    let q = try SearchQuery("keep")
    #expect(try await index.find(SearchQuery("omit"), fuzzy: false).isEmpty)
    #expect(try await index.find(SearchQuery("deriveddata"), fuzzy: false).count == 1)
    rules.excluded.append("src")
    await index.configure(rules)
    #expect(try await index.find(q, fuzzy: false).count == 1)
    #expect(try await index.find(SearchQuery("folder: src"), fuzzy: false).count == 1)
    var prefs = Preferences.initial
    prefs.indexPolicy = rules
    let restored = try JSONDecoder().decode(Preferences.self, from: prefs.encodedSession())
    #expect(restored.indexPolicy == rules)
    try await index.clear()
    try await index.build(f.root) { _, _ in }
    try await index.replace(f.root.child("src"), Local.list(f.root.child("src")), automatic: true)
    await index.configure(IndexPolicy(excluded: []))
    #expect(try await index.find(q, fuzzy: false).count == 1)
    try await index.build(f.root) { _, _ in }
    #expect(try await index.find(q, fuzzy: false).count == 2)
    #expect(try await index.find(SearchQuery("omit"), fuzzy: false).count == 1)
}

@Test @MainActor func liveFolderMoveWithoutParentRefresh() async throws {
    let f = Fixture()
    defer { f.clean() }
    let index = f.index
    try f.write("before/inner/marker.txt")
    try await index.build(f.root) { _, _ in }
    // Index a second subtree without indexing its ancestor. Use the same
    // observer so parallel tests never replace each other's event sink.
    let nested = Fixture()
    defer { nested.clean() }
    try nested.write("before/inner/nested-live.txt")
    try await index.build(nested.root.child("before/inner")) { _, _ in }
    SizeStore.shared.observeMoves(for: index)
    try await Task.sleep(nanoseconds: 300_000_000)
    try FileManager.default.moveItem(at: f.root.child("before").url, to: f.root.child("after").url)
    try FileManager.default.moveItem(at: nested.root.child("before").url, to: nested.root.child("after").url)
    let q = try SearchQuery("marker")
    let q2 = try SearchQuery("nested-live")
    for _ in 0..<60 {
        if try await index.find(q, fuzzy: false).first?.path == f.root.child("after/inner/marker.txt").path,
           try await index.find(q2, fuzzy: false).first?.path == nested.root.child("after/inner/nested-live.txt").path { return }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    Issue.record("No FSEvents rename received for an indexed directory")
}

@Test func highlightingRespectsNameAndFuzzyTerms() throws {
    let name = "📂Report_设计_report.pdf"
    let query = try SearchQuery("report 设计 ext:pdf")
    let spans = SearchHighlight.ranges(name, terms: query.terms, fuzzy: false)
    #expect(spans.map { (name as NSString).substring(with: $0) } == ["Report", "report", "设计"])
    let fuzzy = SearchHighlight.ranges(name, terms: ["rpt"], fuzzy: true)
    #expect(fuzzy.map { (name as NSString).substring(with: $0) } == ["R", "p", "t"])
    #expect(SearchHighlight.ranges(name, terms: ["rpt"], fuzzy: false).isEmpty)
    #expect(SearchHighlight.ranges(name, terms: ["rpz"], fuzzy: true).isEmpty)
    #expect(String(SearchHighlight.title(name, terms: query.terms, fuzzy: false).characters) == name)
}

@Test @MainActor func searchReadsOnlyValidCachedSizes() async throws {
    let f = Fixture()
    defer { f.clean() }
    try f.write("folder/data")
    let entry = try #require(Local.list(f.root).first)
    let hit = try #require(SearchHit(path: entry.location.path))
    let store = SizeStore()
    #expect(store.knownSize(hit) == nil && store.scans == 0)
    let owner = NSObject()
    await withCheckedContinuation { continuation in
        store.request(entry, owner: ObjectIdentifier(owner), priority: 1, remote: nil, manual: false) { _ in
            continuation.resume()
        }
    }
    #expect(store.knownSize(hit)?.bytes == 1)
    store.lifetime = 0
    #expect(store.knownSize(hit) == nil)
    store.lifetime = 600
    store.invalidate([entry.location])
    #expect(store.knownSize(hit) == nil && store.scans == 1)
}

@Test func destinationOpenedBeforeMoveNotification() async throws {
    let f = Fixture()
    defer { f.clean() }
    let index = f.index
    try f.write("Old/inner/child.txt")
    try await index.build(f.root) { _, _ in }
    let old = f.root.child("Old")
    let renamed = f.root.child("renamed")
    try FileManager.default.moveItem(at: old.url, to: renamed.url)
    // A new pane may list the destination before the coalesced event arrives.
    try await index.replace(renamed, Local.list(renamed))
    try await index.directoryEvents([old.path])
    let q = try SearchQuery("child.txt")
    let hits = try await index.find(q, fuzzy: false)
    #expect(hits.map(\.path) == [renamed.child("inner/child.txt").path])
    let lower = f.root.child("RENAMED")
    try FileManager.default.moveItem(at: renamed.url, to: lower.url)
    try await index.replace(f.root, Local.list(f.root))
    let updated = try await index.find(q, fuzzy: false)
    #expect(updated.map(\.path) == [lower.child("inner/child.txt").path])
}

@Test func chainedDirectoryMovesAndSwap() async throws {
    let f = Fixture()
    defer { f.clean() }
    let index = f.index
    try f.write("A/deep/first.txt")
    try f.write("B/deep/second.txt")
    try f.write("B/extra/third.txt")
    try await index.build(f.root) { _, _ in }
    let a = f.root.child("A"), b = f.root.child("B"), c = f.root.child("C")
    try FileManager.default.moveItem(at: b.url, to: c.url)
    try FileManager.default.moveItem(at: a.url, to: b.url)
    try await index.directoryEvents([a.path])
    let third = try SearchQuery("third.txt")
    #expect(try await index.find(third, fuzzy: false).map(\.path) == [c.child("extra/third.txt").path])
    try await index.directoryEvents([b.path, c.path])
    let first = try SearchQuery("first.txt"), second = try SearchQuery("second.txt")
    #expect(try await index.find(first, fuzzy: false).map(\.path) == [b.child("deep/first.txt").path])
    #expect(try await index.find(second, fuzzy: false).map(\.path) == [c.child("deep/second.txt").path])
    try FileManager.default.moveItem(at: c.url, to: a.url)
    try FileManager.default.moveItem(at: b.url, to: c.url)
    try FileManager.default.moveItem(at: a.url, to: b.url)
    try await index.directoryEvents([b.path, c.path])
    #expect(try await index.find(first, fuzzy: false).map(\.path) == [c.child("deep/first.txt").path])
    #expect(try await index.find(second, fuzzy: false).map(\.path) == [b.child("deep/second.txt").path])
}

@Test func reusedDirectoryBeforeEvents() async throws {
    let f = Fixture()
    defer { f.clean() }
    let index = f.index
    try f.write("A/deep/original.txt")
    try await index.build(f.root) { _, _ in }
    let a = f.root.child("A"), b = f.root.child("B")
    try FileManager.default.moveItem(at: a.url, to: b.url)
    try f.write("A/deep/new.txt")
    try await index.replace(a, Local.list(a))
    try await index.directoryEvents([a.path, b.path])
    let hits = try await index.find(SearchQuery("original.txt"), fuzzy: false)
    #expect(hits.map(\.path) == [b.child("deep/original.txt").path])
}

@Test func untrackedAncestorAndUnrelatedEvents() async throws {
    let f = Fixture()
    defer { f.clean() }
    let index = f.index
    try f.write("A/deep/original.txt")
    let a = f.root.child("A"), b = f.root.child("B")
    try await index.build(a.child("deep")) { _, _ in }
    try FileManager.default.moveItem(at: a.url, to: b.url)
    var paths = Set((0..<2000).map { f.root.child("other-\($0)").path })
    paths.insert(a.path)
    try await index.directoryEvents(paths)
    let hits = try await index.find(SearchQuery("original.txt"), fuzzy: false)
    #expect(hits.map(\.path) == [b.child("deep/original.txt").path])
}

@Test @MainActor func seededSizesRejectReplacement() async throws {
    let f = Fixture()
    defer { f.clean() }
    try f.write("parent/child/data")
    let entry = try #require(Local.list(f.root).first)
    let child = entry.location.child("child")
    let store = SizeStore()
    let owner = NSObject()
    await withCheckedContinuation { continuation in
        store.request(entry, owner: ObjectIdentifier(owner), priority: 1, remote: nil, manual: false) { _ in
            continuation.resume()
        }
    }
    let hit = try #require(SearchHit(path: child.path))
    #expect(store.knownSize(hit)?.bytes == 1)
    try FileManager.default.moveItem(at: child.url, to: f.root.child("old").url)
    try f.write("parent/child/replacement")
    let next = try #require(SearchHit(path: child.path))
    #expect(store.knownSize(next) == nil)
    let replacement = try #require(Local.list(entry.location).first)
    #expect(store.cached(replacement) == nil)
}
