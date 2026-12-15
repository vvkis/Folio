import Foundation

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Location: Hashable, Codable {
    var server: UUID?
    var path: String
    var key: String { (server?.uuidString ?? "local") + ":" + path }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    var name: String {
        if path == "/" { return server == nil ? "Macintosh HD" : "/" }
        if server == nil { return FileManager.default.displayName(atPath: path) }
        return (path as NSString).lastPathComponent
    }
    var parent: Location {
        Location(server: server, path: (path as NSString).deletingLastPathComponent)
    }
    func child(_ name: String) -> Self {
        Location(server: server, path: path == "/" ? "/" + name : path + "/" + name)
    }
    func contains(_ other: Self) -> Bool {
        server == other.server && other.path.hasPrefix(path == "/" ? "/" : path + "/")
    }
}

enum Mode: String, CaseIterable, Codable {
    case icons = "图标"
    case list = "列表"
    case columns = "分栏"
    case gallery = "画廊"
}
enum Field: String, CaseIterable, Codable {
    case name = "名称"
    case date = "修改日期"
    case size = "大小"
    case kind = "种类"
}
struct Options: Codable, Equatable {
    var mode = Mode.list
    var field = Field.name
    var descending = false
    var foldersFirst = true
    var scale = 1
    var sizes = true
    var calculate = true
    var tree = true
    var retain = true
    var edge: CGFloat { [40, 64, 96][scale] }
    var rowHeight: CGFloat { [26, 31, 38][scale] }

    func precedes(_ a: Entry, _ b: Entry) -> Bool {
        if foldersFirst && a.folder != b.folder { return a.folder }
        func natural() -> ComparisonResult { a.name.localizedStandardCompare(b.name) }
        switch field {
        case .name: return natural() == (descending ? .orderedDescending : .orderedAscending)
        case .date:
            if a.modified != b.modified {
                guard let l = a.modified, let r = b.modified else { return a.modified != nil }
                return descending ? l > r : l < r
            }
        case .kind:
            let result = a.kind.localizedStandardCompare(b.kind)
            if result != .orderedSame { return result == (descending ? .orderedDescending : .orderedAscending) }
        case .size:
            let l = a.bytes
            let r = b.bytes
            if l != r {
                guard let l, let r else { return l != nil }
                return descending ? l > r : l < r
            }
        }
        return natural() == .orderedAscending
    }
}

struct Entry {
    let location: Location
    let folder: Bool
    let link: Bool
    let identity: String
    var bytes: Int64?
    let modified: Date?
    var allocated: Int64?
    var automatic = false
    var placeholder = false
    var hidden = false
    var leaf: String?
    var name: String { leaf ?? (location.path as NSString).lastPathComponent }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var kind: String { link ? "链接" : folder ? "文件夹" : ext.isEmpty ? "文件" : ext.uppercased() }
    var selection: Selection { Selection(path: location.path, identity: identity) }
    var displaySize: String {
        guard let bytes else { return "—" }
        if bytes < 1000 { return "\(bytes) B" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}

struct Selection: Codable, Equatable {
    let path: String
    let identity: String
}

struct ListLayout: Codable, Equatable {
    static let fields: [Field] = [.name, .date, .size]
    var order = fields
    var widths = [String: CGFloat]()

    func width(_ field: Field, fullDates: Bool = false) -> CGFloat {
        if let custom = widths[field.rawValue] { return custom }
        if field == .date { return fullDates ? 146 : 105 }
        return field == .size ? 94 : 90
    }
}

struct DirectoryState: Codable {
    var options: Options
    var selected: Selection?
    var treeSelection: Selection?
    var expanded = Set<String>()
    var scroll: [String: CGFloat] = [:]
}

struct PaneState: Codable {
    var location: Location
    var back = [Location]()
    var forward = [Location]()
    var directories: [String: DirectoryState] = [:]
    var current: DirectoryState {
        get { directories[location.key] ?? DirectoryState(options: Options()) }
        set { directories[location.key] = newValue }
    }
    mutating func arrive(_ target: Location, direction: Int, defaults: Options) {
        if target != location {
            if !current.options.retain { current.expanded.removeAll() }
            if direction < 0 {
                _ = back.popLast()
                forward.append(location)
            } else {
                if direction == 0 { forward.removeAll() } else { _ = forward.popLast() }
                back.append(location)
            }
            location = target
        }
        if directories[target.key] == nil { current = DirectoryState(options: defaults) }
    }
}

struct Preferences: Codable {
    var library: WorkspaceBook?
    var defaultListLayout: ListLayout?
    var folderLayouts: [String: ListLayout]?
    var rememberColumns: Bool?
    var fullDates: Bool?
    var showHidden: Bool?

    func columns(at location: Location) -> ListLayout {
        if rememberColumns != false, let folderLayouts, !folderLayouts.isEmpty {
            var path = location
            while !path.path.isEmpty {
                if let own = folderLayouts[path.key] { return own }
                if path.path == "/" { break }
                path = path.parent
            }
        }
        return defaultListLayout ?? ListLayout()
    }

    mutating func setColumns(_ layout: ListLayout?, at location: Location) {
        if rememberColumns == false {
            defaultListLayout = layout
        } else {
            if folderLayouts == nil && layout != nil { folderLayouts = [:] }
            folderLayouts?[location.key] = layout
        }
    }
    var layout = 3
    var active = 0
    var ratios = ["main": 0.53, "left": 0.5, "right": 0.5]
    var terminal = "iTerm2"
    var defaults = Options()
    var servers = [Server]()
    var panes: [PaneState]

    init(paths: [String]) {
        panes = paths.enumerated().map { index, path in
            var pane = PaneState(location: Location(path: path))
            var options = Options()
            if index == 1 { options.mode = .icons }
            if index == 1 || index == 2 { options.scale = 0 }
            pane.current = DirectoryState(options: options)
            return pane
        }
    }

    func visible(zoom: Bool) -> [Int] {
        if zoom { return [active] }
        var indices = Array(0..<layout)
        if !indices.contains(active) { indices[indices.count - 1] = active }
        return indices
    }

    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let support = home.appendingPathComponent("Library/Application Support/Folio")
    static var file: URL { support.appendingPathComponent("session.json") }

    static func load() -> Preferences {
        if let data = try? Data(contentsOf: file),
            let saved = try? JSONDecoder().decode(Self.self, from: data),
            saved.panes.count == 4, (1...4).contains(saved.layout), (0..<4).contains(saved.active),
            (0...2).contains(saved.defaults.scale),
            saved.panes.allSatisfy({ $0.directories.values.allSatisfy { (0...2).contains($0.options.scale) } })
        {
            return saved
        }
        return Preferences(paths: [
            home.path,
            home.path + "/Downloads", home.path + "/Documents", home.path + "/Desktop",
        ])
    }

    func save(to url: URL = Self.file) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var snapshot = self
        for i in panes.indices {
            for (key, state) in panes[i].directories where !state.options.retain {
                snapshot.panes[i].directories[key]?.expanded.removeAll()
            }
        }
        if var library = snapshot.library {
            library.capture(snapshot)
            for i in library.spaces.indices {
                for j in library.spaces[i].tabs.indices {
                    var states = library.spaces[i].tabs[j].panes
                    for k in states.indices {
                        for (key, state) in states[k].directories where !state.options.retain {
                            states[k].directories[key]?.expanded.removeAll()
                        }
                    }
                    library.spaces[i].tabs[j].panes = states
                }
            }
            snapshot.library = library
        }
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }
}
