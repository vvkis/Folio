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
        // The destination can be opened before FSEvents reports the old path.
        for old in try tracked(identity, by: .identity) where old.path != folder.path {
            try reconcile(old)
        }
        try run("INSERT OR REPLACE INTO directories(path,parent,identity,reference) VALUES(?,?,?,?)",
                [folder.path, folder.parent.path, identity, CFURLGetString(ref) as String])
    }

    enum DirectoryKey: String { case path, parent, identity }

    func tracked(_ key: String, by field: DirectoryKey) throws -> [FolderRecord] {
        let s = try statement("SELECT path,identity,reference FROM directories WHERE \(field.rawValue)=?")
        defer { sqlite3_finalize(s) }
        bind(key, s, 1)
        var result = [FolderRecord]()
        while sqlite3_step(s) == SQLITE_ROW {
            func value(_ i: Int32) -> String { String(cString: sqlite3_column_text(s, i)) }
            result.append(FolderRecord(path: value(0), identity: value(1), reference: value(2)))
        }
        return result
    }

    // The slash boundary keeps siblings like 'work-old' out of a move of 'work'.
    // Use binary ranges, never LIKE: directory names can contain % and _.
    private func removeTree(_ path: String) throws {
        let bounds = [path, path + "/", path + "0"]
        try run("DELETE FROM files WHERE parent=? OR (parent>=? AND parent<?)", bounds)
        try run("DELETE FROM directories WHERE path=? OR (path>=? AND path<?)", bounds)
    }

    func reconcile(_ old: FolderRecord) throws {
        let path = old.path
        var status = stat()
        let exists = lstat(path, &status) == 0
        if !exists && errno != ENOENT && errno != ENOTDIR {
            return // A temporarily inaccessible folder isn't a deletion.
        }
        let resolved = old.destination
        if exists && FolderRecord.identity(path) == old.identity {
            // Case-only renames on the default APFS volume still resolve at the old spelling.
            guard let resolved, resolved != path, resolved.caseInsensitiveCompare(path) == .orderedSame else { return }
        }
        let source = Location(path: path)
        try run("DELETE FROM files WHERE parent=? AND name=? AND folder=1",
                [source.parent.path, (path as NSString).lastPathComponent])
        guard let target = resolved, target != path, !policy.excludes(target),
              !(target as NSString).pathComponents.contains(".Trash") else {
            try removeTree(path)
            return
        }
        let destination = Location(path: target)
        if try tracked(target, by: .path).first?.identity == old.identity {
            try removeTree(path)
            return
        }
        try removeTree(target)
        let bounds = [path, path + "/", path + "0"]
        try run("""
            UPDATE files SET parent=? || substr(parent,length(?)+1)
            WHERE parent=? OR (parent>=? AND parent<?)
            """, [target, path] + bounds)
        try run("""
            UPDATE directories SET path=? || substr(path,length(?)+1),
              parent=CASE WHEN path=? THEN ? ELSE ? || substr(parent,length(?)+1) END
            WHERE path=? OR (path>=? AND path<?)
            """, [target, path, path, destination.parent.path, target, path] + bounds)
        let name = (target as NSString).lastPathComponent
        try run("""
            INSERT OR REPLACE INTO files(parent,name,folded,changed,folder)
            VALUES(?,?,?,CAST(? AS REAL),1)
            """, [destination.parent.path, name, name.lowercased(),
                  String((try? destination.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0)])
    }

    func directoryEvents(_ paths: Set<String>) throws {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try open()
        for path in paths {
            guard let record = try tracked(path, by: .path).first else { continue }
            try exec("BEGIN IMMEDIATE")
            do {
                try reconcile(record)
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }
}
