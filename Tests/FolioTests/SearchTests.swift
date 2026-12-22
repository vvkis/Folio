import Foundation
import Testing
@testable import Folio

private struct Fixture {
    let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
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
