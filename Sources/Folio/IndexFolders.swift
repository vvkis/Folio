import Foundation
import SQLite3

struct IndexPolicy: Codable, Equatable {
    var excluded = [".git", "node_modules", ".build", "DerivedData"]
    var automaticNetwork = false

    func excludesName(_ name: String) -> Bool {
        excluded.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    func excludes(_ path: String) -> Bool {
        path.split(separator: "/").contains { excludesName(String($0)) }
    }

    func allows(_ folder: Location, automatic: Bool, local: Bool) -> Bool {
        folder.server == nil && !excludes(folder.path) && (local || !automatic || automaticNetwork)
    }
}

// File references follow renames on macOS. Verify the birth time as well as the
// volume and inode before trusting a stored reference across launches.
struct FolderRecord {
    let path: String
    let identity: String
    let reference: String

    static func identity(_ path: String) -> String? {
        var s = stat()
        guard lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { return nil }
        return "\(s.st_dev)-\(s.st_ino)-\(s.st_birthtimespec.tv_sec)-\(s.st_birthtimespec.tv_nsec)"
    }

    var destination: String? {
        guard let ref = CFURLCreateWithString(nil, reference as CFString, nil),
              let url = CFURLCreateFilePathURL(nil, ref, nil)?.takeRetainedValue() as URL?,
              Self.identity(url.path) == identity else { return nil }
        return url.path
    }
}

extension SearchIndex {
    func run(_ sql: String, _ args: [String]) throws {
        let s = try statement(sql)
        defer { sqlite3_finalize(s) }
        for (i, value) in args.enumerated() { bind(value, s, Int32(i + 1)) }
        guard sqlite3_step(s) == SQLITE_DONE else { throw Problem("无法更新目录索引") }
    }

    func record(_ folder: Location) throws {
        guard folder.path != "/", let identity = FolderRecord.identity(folder.path),
              let ref = CFURLCreateFileReferenceURL(nil, folder.url as NSURL, nil)?.takeRetainedValue()
        else { return }
        // A pane can open either the destination or a replacement at the
        // source path before the notification arrives. Preserve both identities.
        var roots = Set(try tracked(identity, by: .identity).map(\.path))
        roots.remove(folder.path)
        if let occupant = try tracked(folder.path, by: .path).first, occupant.identity != identity {
            roots.insert(folder.path)
        }
        try reconcile(roots)
        try run("INSERT OR REPLACE INTO directories(path,parent,identity,reference) VALUES(?,?,?,?)",
                [folder.path, folder.parent.path, identity, CFURLGetString(ref) as String])
    }

    enum DirectoryKey: String { case path, parent, identity }

    func tracked(_ key: String, by field: DirectoryKey) throws -> [FolderRecord] {
        try records("SELECT path,identity,reference FROM directories WHERE \(field.rawValue)=?", [key])
    }

    private func records(_ sql: String, _ arguments: [String]) throws -> [FolderRecord] {
        let s = try statement(sql)
        defer { sqlite3_finalize(s) }
        for (i, value) in arguments.enumerated() { bind(value, s, Int32(i + 1)) }
        var result = [FolderRecord]()
        while true {
            switch sqlite3_step(s) {
            case SQLITE_ROW:
                func value(_ i: Int32) -> String { String(cString: sqlite3_column_text(s, i)) }
                result.append(FolderRecord(path: value(0), identity: value(1), reference: value(2)))
            case SQLITE_DONE: return result
            default: throw Problem("无法读取目录索引")
            }
        }
    }

    // Probe the path index in batches, including indexed descendants when
    // the event is for an unindexed ancestor. No filesystem work for misses.
    private func affected(_ paths: Set<String>) throws -> [FolderRecord] {
        var roots = [String]()
        for path in paths.sorted(by: { ($0 + "/").utf8.lexicographicallyPrecedes(($1 + "/").utf8) }) {
            if let last = roots.last, path.hasPrefix(last + "/") { continue }
            roots.append(path)
        }
        var result = [FolderRecord]()
        for start in stride(from: 0, to: roots.count, by: 256) {
            let batch = Array(roots[start...].prefix(256))
            let values = Array(repeating: "(?)", count: batch.count).joined(separator: ",")
            result += try records("""
                WITH events(root) AS (VALUES \(values))
                SELECT path,identity,reference FROM events CROSS JOIN directories
                WHERE path=root
                UNION ALL
                SELECT path,identity,reference FROM events CROSS JOIN directories
                WHERE path>=root || '/' AND path<root || '0'
                """, batch)
        }
        return result
    }

    func reconcile(_ roots: Set<String>) throws {
        guard !roots.isEmpty else { return }
        try reconcileRecords(affected(roots))
    }

    private func reconcileRecords(_ initial: [FolderRecord]) throws {
        var pending = initial
        var seen = Set<String>()
        var identities = [String: String]()
        var changes = [(old: FolderRecord, target: String?)]()
        // Resolve every displaced subtree before modifying the database.
        // A single A event can imply A -> B -> C, or a swap. The trees
        // need not have any child names in common.
        while !pending.isEmpty {
            var destinations = Set<String>()
            for old in pending {
                try Task.checkCancellation()
                guard seen.insert(old.path).inserted else { continue }
                identities[old.path] = old.identity
                var status = stat()
                let exists = lstat(old.path, &status) == 0
                if !exists && errno != ENOENT && errno != ENOTDIR { continue }
                let target = old.destination
                if exists && FolderRecord.identity(old.path) == old.identity {
                    guard let target, target != old.path,
                          target.caseInsensitiveCompare(old.path) == .orderedSame else { continue }
                }
                guard let target, target != old.path, !policy.excludes(target),
                      !(target as NSString).pathComponents.contains(".Trash") else {
                    changes.append((old, nil))
                    continue
                }
                destinations.insert(target)
                changes.append((old, target))
            }
            pending = try affected(destinations.subtracting(seen))
        }
        // If a destination was independently indexed already, keep its
        // newer listing and discard only the obsolete copy.
        for i in changes.indices {
            if let target = changes[i].target, identities[target] == changes[i].old.identity {
                changes[i].target = nil
            }
        }

        // Stage each directory's direct files under a non-path key so that
        // occupied destinations and cycles cannot overwrite pending sources.
        for (old, target) in changes {
            try Task.checkCancellation()
            let source = Location(path: old.path)
            try run("DELETE FROM files WHERE parent=? AND name=? AND folder=1",
                    [source.parent.path, (old.path as NSString).lastPathComponent])
            if target == nil {
                try run("DELETE FROM files WHERE parent=?", [old.path])
            } else {
                try run("UPDATE files SET parent=? WHERE parent=?", ["@" + old.path, old.path])
            }
            try run("DELETE FROM directories WHERE path=?", [old.path])
        }
        for (old, target) in changes {
            guard let target else { continue }
            try Task.checkCancellation()
            let destination = Location(path: target)
            try run("UPDATE OR REPLACE files SET parent=? WHERE parent=?", [target, "@" + old.path])
            try run("INSERT INTO directories(path,parent,identity,reference) VALUES(?,?,?,?)",
                    [target, destination.parent.path, old.identity, old.reference])
            let name = (target as NSString).lastPathComponent
            let date = try? destination.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            try run("INSERT OR REPLACE INTO files VALUES(?,?,?,CAST(? AS REAL),1)",
                    [destination.parent.path, name, name.lowercased(), String(date?.timeIntervalSince1970 ?? 0)])
        }
    }

    func directoryEvents(_ paths: Set<String>) throws {
        guard !paths.isEmpty, FileManager.default.fileExists(atPath: file.path) else { return }
        try open()
        let matches = try affected(paths)
        guard !matches.isEmpty else { return }
        try exec("BEGIN IMMEDIATE")
        do {
            try reconcileRecords(matches)
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}
