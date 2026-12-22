import Foundation
import SQLite3

struct SearchHit: Identifiable, Hashable {
    let path: String
    let folder: Bool
    let folderIdentity: String?
    let bytes: Int64?
    let modified: Date?
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var parent: String { (path as NSString).deletingLastPathComponent }
    var ext: String { (path as NSString).pathExtension.lowercased() }
    init(_ entry: Entry) {
        path = entry.location.path
        folder = entry.folder
        folderIdentity = folder ? entry.identity : nil
        bytes = entry.bytes
        modified = entry.modified
    }
    init?(path: String, includeHidden: Bool = false) {
        if !includeHidden && path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { return nil }
        let url = URL(fileURLWithPath: path)
        guard
            let v = try? url.resourceValues(forKeys: [
                .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey,
                .isHiddenKey, .fileSizeKey, .contentModificationDateKey,
            ]),
            includeHidden || v.isHidden != true
        else { return nil }
        self.path = path
        folder = v.isDirectory == true && v.isPackage != true && v.isSymbolicLink != true
        var info = stat()
        if folder && lstat(path, &info) == 0 {
            folderIdentity = "\(info.st_ino)-\(info.st_birthtimespec.tv_sec)-\(info.st_birthtimespec.tv_nsec)"
        } else {
            folderIdentity = nil
        }
        bytes = folder ? nil : v.fileSize.map(Int64.init)
        modified = v.contentModificationDate
    }
}

struct SearchQuery {
    var terms = [String]()
    var extensions = Set<String>()
    var folders: Bool?
    var minSize: Int64?
    var maxSize: Int64?
    var since: Date?
    var exact = false
    static let types = [
        "image": "png jpg jpeg heic webp gif bmp tif tiff raw svg avif",
        "video": "mp4 m4v mkv mov avi webm mpg", "audio": "wav mp3 m4a flac aac aiff ogg",
        "document": "txt pdf md doc docx rtf ppt pptx xls xlsx pages numbers keynote",
        "code": "swift c cpp h go js ts jsx tsx html css json py rs java rb sh kt sql",
        "app": "app", "archive": "zip rar 7z gz tar dmg bz2 xz",
    ]

    init(_ input: String) throws {
        var raw = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if raw.hasPrefix("'") {
            exact = true
            raw.removeFirst()
        }
        for token in raw.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
            let arg = String(token.drop(while: { $0 != ":" }).dropFirst())
            let values = arg.split(separator: ";").map(String.init)
            switch token {
            case "folder:", "type:folder": folders = true
            case "file:": folders = false
            case _ where token.hasPrefix("ext:"): extensions.formUnion(values)
            case _ where token.hasPrefix("*."): extensions.insert(String(token.dropFirst(2)))
            case _ where token.hasPrefix("type:"):
                for value in values {
                    guard let names = Self.types[value] else {
                        throw Problem("未知类型，可选 image、video、audio、document、code、app、archive、folder")
                    }
                    extensions.formUnion(names.split(separator: " ").map(String.init))
                }
            case _ where token.hasPrefix("size:"):
                let ranges = arg.components(separatedBy: "..")
                if ranges.count == 2 {
                    minSize = try Self.bytes(ranges[0])
                    maxSize = try Self.bytes(ranges[1])
                } else if arg.hasPrefix(">") {
                    minSize = try Self.bytes(String(arg.dropFirst())) + 1
                } else if arg.hasPrefix("<") {
                    maxSize = try Self.bytes(String(arg.dropFirst())) - 1
                } else {
                    minSize = try Self.bytes(arg)
                    maxSize = minSize
                }
            case _ where token.hasPrefix("dm:"):
                if ["today", "今天"].contains(arg) {
                    since = Calendar.current.startOfDay(for: Date())
                } else if arg.hasSuffix("d"), let days = Int(arg.dropLast()), (1...36500).contains(days) {
                    since = Calendar.current.date(byAdding: .day, value: -days, to: Date())
                } else {
                    throw Problem("日期可写成 dm:today 或 dm:7d")
                }
            default: terms.append(token)
            }
        }
        if terms.isEmpty && extensions.isEmpty && since == nil && minSize == nil && maxSize == nil
            && folders == nil
        {
            throw Problem("输入文件名或搜索条件")
        }
    }

    static func bytes(_ raw: String) throws -> Int64 {
        let digits = raw.prefix { $0.isNumber || $0 == "." }
        let units = ["": 1.0, "b": 1, "kb": 1e3, "mb": 1e6, "gb": 1e9, "tb": 1e12]
        guard let value = Double(digits), let unit = units[String(raw.dropFirst(digits.count))],
            value >= 0, value * unit < Double(Int64.max)
        else { throw Problem("大小可写成 size:>10mb 或 size:1mb..10mb") }
        return Int64(value * unit)
    }
    var canRelax: Bool { !exact && terms.contains { $0.count >= 3 && $0.count <= 48 } }
    func sqlPattern(_ term: String, fuzzy: Bool) -> String {
        let separator = fuzzy && (3...48).contains(term.count) ? "%" : ""
        return term.map { "!%_".contains($0) ? "!" + String($0) : String($0) }.joined(separator: separator)
    }
    func matches(_ hit: SearchHit, fuzzy: Bool = false) -> Bool {
        if let folders, folders != hit.folder { return false }
        if !extensions.isEmpty && (hit.folder || !extensions.contains(hit.ext)) { return false }
        if let minSize, (hit.bytes ?? -1) < minSize { return false }
        if let maxSize, (hit.bytes ?? Int64.max) > maxSize { return false }
        if let since, (hit.modified ?? .distantPast) < since { return false }
        let name = hit.name.lowercased()
        return terms.allSatisfy { term in
            if name.contains(term) { return true }
            guard fuzzy, term.count >= 3, term.count <= 48 else { return false }
            var remaining = term[...]
            for c in name where remaining.first == c { remaining.removeFirst() }
            return remaining.isEmpty
        }
    }
    enum NameScope { case any, prefix, whole }
    func spotlight(fuzzy: Bool, scope: NameScope = .any) -> String {
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "*", with: "\\*")
        }
        var parts = terms.map { word in
            let body =
                fuzzy && word.count >= 3 && word.count <= 48
                ? word.map { escape(String($0)) }.joined(separator: "*") : escape(word)
            return "kMDItemFSName == \"*\(body)*\"cd"
        }
        if scope != .any && !terms.isEmpty {
            let text = escape(terms.joined(separator: " ")) + (scope == .prefix ? "*" : "")
            parts = ["kMDItemFSName == \"\(text)\"cd"]
        }
        if !extensions.isEmpty {
            parts.append(
                "("
                    + extensions.sorted().map { "kMDItemFSName == \"*.\(escape($0))\"cd" }.joined(
                        separator: " || ") + ")")
        }
        if let folders { parts.append("kMDItemContentType \(folders ? "==" : "!=") \"public.folder\"") }
        if let minSize { parts.append("kMDItemFSSize >= \(minSize)") }
        if let maxSize { parts.append("kMDItemFSSize <= \(maxSize)") }
        if let since { parts.append("kMDItemFSContentChangeDate >= \(Int(since.timeIntervalSinceReferenceDate))") }
        return parts.joined(separator: " && ")
    }
    func sorted(_ hits: [SearchHit]) -> [SearchHit] {
        let text = terms.joined(separator: " ")
        func rank(_ item: SearchHit) -> Int {
            let name = item.name.lowercased()
            return name == text ? 0 : name.hasPrefix(text) ? 1 : 2
        }
        return hits.sorted { a, b in
            if !terms.isEmpty {
                let x = rank(a)
                let y = rank(b)
                if x != y { return x < y }
            }
            if a.modified != b.modified { return (a.modified ?? .distantPast) > (b.modified ?? .distantPast) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

// The system index covers the Mac. This supplemental database also covers folders
// outside Spotlight. Each directory is replaced atomically, including empty ones.
actor SearchIndex {
    let file: URL
    private var db: OpaquePointer?
    private(set) var policy: IndexPolicy
    init(file: URL = Preferences.support.appendingPathComponent("names.sqlite"), policy: IndexPolicy = IndexPolicy()) {
        self.file = file
        self.policy = policy
    }
    func configure(_ value: IndexPolicy) { policy = value }
    deinit { sqlite3_close(db) }
    func open() throws {
        if db != nil { return }
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard sqlite3_open(file.path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw Problem("无法打开文件名索引")
        }
        try exec(
            """
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS files(parent TEXT, name TEXT, folded TEXT, changed REAL, folder INTEGER,
              PRIMARY KEY(parent,name)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS directories(path TEXT PRIMARY KEY, parent TEXT, identity TEXT, reference TEXT);
            CREATE INDEX IF NOT EXISTS directory_identity ON directories(identity);
            CREATE INDEX IF NOT EXISTS by_parent ON directories(parent);
            CREATE INDEX IF NOT EXISTS by_name ON files(folded);
            """)
    }
    func exec(_ sql: String) throws {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            throw Problem("无法更新索引 · " + String(cString: sqlite3_errmsg(db)))
        }
    }
    func statement(_ sql: String) throws -> OpaquePointer {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw Problem("索引查询失败") }
        return s
    }
    func bind(_ text: String, _ s: OpaquePointer, _ i: Int32) {
        sqlite3_bind_text(s, i, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    func replace(_ folder: Location, _ entries: [Entry], automatic: Bool = false) throws {
        guard folder.server == nil else { return }
        let local = Walk.localVolume(folder.path)
        guard policy.allows(folder, automatic: automatic, local: local) else { return }
        try open()
        let remove = try statement("DELETE FROM files WHERE parent=?")
        defer { sqlite3_finalize(remove) }
        let insert = try statement("INSERT OR REPLACE INTO files VALUES(?,?,?,?,?)")
        defer { sqlite3_finalize(insert) }
        try exec("BEGIN IMMEDIATE")
        do {
            if local {
                let children = try tracked(folder.path, by: .parent)
                if !children.isEmpty {
                    let present = Set(entries.lazy.filter(\.folder).map { $0.location.path })
                    for child in children where !present.contains(child.path) {
                        try reconcile(child)
                    }
                }
                try record(folder)
            }
            bind(folder.path, remove, 1)
            guard sqlite3_step(remove) == SQLITE_DONE else { throw Problem("无法替换旧索引") }
            for entry in entries where entry.location.server == nil {
                try Task.checkCancellation()
                if entry.folder && policy.excludesName(entry.name) { continue }
                sqlite3_reset(insert)
                bind(folder.path, insert, 1)
                bind(entry.name, insert, 2)
                bind(entry.name.lowercased(), insert, 3)
                sqlite3_bind_double(insert, 4, entry.modified?.timeIntervalSince1970 ?? 0)
                sqlite3_bind_int(insert, 5, entry.folder ? 1 : 0)
                guard sqlite3_step(insert) == SQLITE_DONE else { throw Problem("无法写入索引") }
            }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    func find(_ query: SearchQuery, fuzzy: Bool, includeHidden: Bool = false) throws -> [SearchHit] {
        try open()
        var bindings = [String]()
        var parts = [String]()
        for term in query.terms {
            let body = query.sqlPattern(term, fuzzy: fuzzy)
            parts.append("folded LIKE ? ESCAPE '!'")
            bindings.append("%" + body + "%")
        }
        if !query.extensions.isEmpty {
            parts.append("(" + query.extensions.map { _ in "folded LIKE ? ESCAPE '!'" }.joined(separator: " OR ") + ")")
            bindings += query.extensions.map { "%." + query.sqlPattern($0, fuzzy: false) }
        }
        if let folders = query.folders { parts.append(folders ? "folder=1" : "folder=0") }
        let filter = parts.isEmpty ? "" : " WHERE " + parts.joined(separator: " AND ")
        var order = "changed DESC, parent, name"
        if !query.terms.isEmpty {
            let text = query.terms.joined(separator: " ")
            order = "CASE WHEN folded=? THEN 0 WHEN folded LIKE ? ESCAPE '!' THEN 1 ELSE 2 END, " + order
            bindings += [text, query.sqlPattern(text, fuzzy: false) + "%"]
        }
        let s = try statement("SELECT parent,name,folder FROM files" + filter + " ORDER BY " + order)
        defer { sqlite3_finalize(s) }
        for (i, text) in bindings.enumerated() { bind(text, s, Int32(i + 1)) }
        var hits = [SearchHit]()
        while hits.count < 600 && sqlite3_step(s) == SQLITE_ROW {
            try Task.checkCancellation()
            let parent = String(cString: sqlite3_column_text(s, 0))
            let name = String(cString: sqlite3_column_text(s, 1))
            let path = (parent as NSString).appendingPathComponent(name)
            if policy.excludes(sqlite3_column_int(s, 2) == 1 ? path : parent) { continue }
            if let hit = SearchHit(path: path, includeHidden: includeHidden), query.matches(hit, fuzzy: fuzzy) { hits.append(hit) }
        }
        return hits
    }

    func clear() throws {
        try open()
        try exec("DELETE FROM files; DELETE FROM directories; VACUUM")
    }

    nonisolated func build(_ root: Location, includeHidden: Bool = false, progress: @Sendable (Int, Int) -> Void) async throws {
        var stack = [root]
        var count = 0
        var skipped = 0
        while let folder = stack.popLast() {
            try Task.checkCancellation()
            let rules = await policy
            guard folder.server == nil, !rules.excludes(folder.path) else { skipped += 1; continue }
            let items: [Entry]
            do { items = try Local.list(folder, includeHidden: includeHidden).filter { !$0.folder || !rules.excludesName($0.name) } } catch is CancellationError { throw CancellationError() } catch {
                skipped += 1
                continue
            }
            try await replace(folder, items)
            stack += items.filter(\.folder).map(\.location)
            let next = count + items.count
            if next / 200 != count / 200 { progress(next, skipped) }
            count = next
        }
        progress(count, skipped)
    }
}
