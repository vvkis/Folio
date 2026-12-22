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
    SizeStore.shared.observeMoves(for: index)
    try await Task.sleep(nanoseconds: 300_000_000)
    try FileManager.default.moveItem(at: f.root.child("before").url, to: f.root.child("after").url)
    let q = try SearchQuery("marker")
    for _ in 0..<60 {
        if try await index.find(q, fuzzy: false).first?.path == f.root.child("after/inner/marker.txt").path { return }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    Issue.record("No FSEvents rename received for an indexed directory")
}
