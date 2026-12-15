import Foundation

/// Keep one validated startup snapshot separate from the live session.
/// The app bundle can move or be replaced without changing either URL.
final class SessionStore {
    private let file: URL
    private var backup: URL { file.deletingLastPathComponent().appendingPathComponent("session.previous.json") }
    private var lastRead: Data?
    private var needsBackup = false
    private var writable = false
    private(set) var warning: String?

    init(file: URL = Preferences.file) { self.file = file }

    private func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func decode(_ data: Data) -> Preferences? {
        guard let value = try? JSONDecoder().decode(Preferences.self, from: data), value.valid else { return nil }
        return value
    }

    func load() -> Preferences {
        writable = false
        needsBackup = false
        warning = nil
        do {
            lastRead = try read(file)
            if let lastRead, let value = decode(lastRead) {
                writable = true
                needsBackup = true
                return value
            }
            if let previous = try read(backup) {
                guard let restored = decode(previous) else { throw Problem("备份无法读取") }
                if let lastRead {
                    let original = file.deletingLastPathComponent()
                        .appendingPathComponent("session.unreadable-\(UUID().uuidString).json")
                    try lastRead.write(to: original, options: .withoutOverwriting)
                }
                warning = "已从上次启动的备份恢复设置。原有文件已保留在配置目录中。"
                writable = true
                return restored
            }
            if lastRead == nil { writable = true; return .initial }
        } catch { /* Do not let an unreadable session become an empty one on quit. */ }
        warning = "无法读取原设置，已暂停自动保存，避免覆盖旧配置。请检查 \(file.path)"
        return .initial
    }

    func save(_ value: Preferences) throws {
        guard writable else { throw Problem("已暂停保存以保护原配置") }
        let data = try value.encodedSession()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try read(file) == lastRead else { throw Problem("其他实例已修改配置，请重新打开 Folio") }
        if needsBackup, let lastRead {
            try lastRead.write(to: backup, options: .atomic)
            needsBackup = false
        }
        try data.write(to: file, options: .atomic)
        lastRead = data
    }
}
