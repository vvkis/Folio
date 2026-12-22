import Foundation

enum Local {
    static func list(_ directory: Location, includeHidden: Bool = false) throws -> [Entry] {
        var entries = [Entry]()
        let local = Walk.localVolume(directory.path)
        try Metadata.enumerate(directory.path, stopped: { Task.isCancelled }) { m in
            let hidden = m.name.hasPrefix(".") || m.flags & UInt32(UF_HIDDEN) != 0
            guard includeHidden || !hidden else { return }
            let file = directory.child(m.name)
            let package =
                m.directory && m.name.contains(".") && !m.placeholder
                && (try? file.url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
            let identity = "\(m.inode)-\(m.birth.tv_sec)-\(m.birth.tv_nsec)"
            entries.append(
                Entry(
                    location: file, folder: m.directory && !package, link: m.kind == VLNK.rawValue,
                    identity: identity, bytes: m.logical, modified: m.date, allocated: m.allocated,
                    automatic: local && !m.placeholder, placeholder: m.placeholder, hidden: hidden, leaf: m.name))
        }
        return entries
    }
    static func size(_ directory: Location, stopped: () -> Bool) throws -> Int64 {
        let result = try Walk.scan(directory.path, stopped: stopped, seed: { _, _, _ in })
        if let failure = result.failure { throw Problem(failure) }
        if result.partial { throw Problem("不完整") }
        return result.bytes
    }
}
