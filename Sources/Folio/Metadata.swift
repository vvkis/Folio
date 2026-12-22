import Foundation

struct Metadata {
    var name: String
    var kind: UInt32
    var flags: UInt32
    var inode: UInt64
    var links: UInt32
    var logical: Int64?
    var allocated: Int64?
    var date: Date?
    var birth: timespec
    var directory: Bool { kind == VDIR.rawValue }
    var regular: Bool { kind == VREG.rawValue }
    var placeholder: Bool {
        flags & UInt32(SF_DATALESS) != 0 || (name.hasPrefix(".") && name.hasSuffix(".icloud"))
    }

    // Kernel records are four-byte aligned. Only fields in the returned bitmap
    // are present, in sys/attr.h order, including on non-APFS volumes.
    static func enumerate(_ path: String, stopped: () -> Bool, visit: (Metadata) -> Void) throws {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr =
            ATTR_CMN_RETURNED_ATTRS
            | UInt32(
                ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS
                    | ATTR_CMN_FILEID)
        attrs.fileattr = UInt32(ATTR_FILE_LINKCOUNT | ATTR_FILE_DATALENGTH | ATTR_FILE_DATAALLOCSIZE)
        let capacity = 128 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
        defer { buffer.deallocate() }
        var first = true
        while true {
            if stopped() { throw CancellationError() }
            let count = getattrlistbulk(fd, &attrs, buffer, capacity, 0)
            if count == 0 { break }
            if count < 0 {
                if first && [ENOTSUP, EINVAL, ENOSYS].contains(errno) {
                    return try fallback(fd, stopped: stopped, visit: visit)
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            first = false
            var pos = 0
            for _ in 0..<count {
                func read<T>(_ type: T.Type) -> T {
                    defer { pos += MemoryLayout<T>.size }
                    return buffer.loadUnaligned(fromByteOffset: pos, as: T.self)
                }
                let start = pos
                let end = start + Int(read(UInt32.self))
                let bits = read(attribute_set_t.self)
                func common(_ mask: Int32) -> Bool { bits.commonattr & UInt32(mask) != 0 }
                func file(_ mask: Int32) -> Bool { bits.fileattr & UInt32(mask) != 0 }
                guard end <= capacity, common(ATTR_CMN_NAME), common(ATTR_CMN_OBJTYPE) else {
                    throw POSIXError(.EIO)
                }
                let base = pos
                let ref = read(attrreference_t.self)
                let offset = base + Int(ref.attr_dataoffset)
                guard offset >= start, ref.attr_length > 0, offset + Int(ref.attr_length) <= end else {
                    throw POSIXError(.EIO)
                }
                let name = String(cString: buffer.advanced(by: offset).assumingMemoryBound(to: CChar.self))
                let kind = read(UInt32.self)
                let birth = common(ATTR_CMN_CRTIME) ? read(timespec.self) : timespec()
                let date = common(ATTR_CMN_MODTIME) ? read(timespec.self) : nil
                let flags = common(ATTR_CMN_FLAGS) ? read(UInt32.self) : 0
                let inode = common(ATTR_CMN_FILEID) ? read(UInt64.self) : 0
                let links = file(ATTR_FILE_LINKCOUNT) ? read(UInt32.self) : 1
                let logical = file(ATTR_FILE_DATALENGTH) ? read(Int64.self) : nil
                let allocated = file(ATTR_FILE_DATAALLOCSIZE) ? read(Int64.self) : nil
                pos = end
                visit(
                    Metadata(
                        name: name, kind: kind, flags: flags, inode: inode, links: links, logical: logical,
                        allocated: allocated,
                        date: date.map {
                            Date(timeIntervalSince1970: Double($0.tv_sec) + Double($0.tv_nsec) * 1e-9)
                        }, birth: birth))
            }
        }
    }

    private static func fallback(_ fd: Int32, stopped: () -> Bool, visit: (Metadata) -> Void) throws {
        let copy = dup(fd)
        guard copy >= 0 else { throw POSIXError(.EIO) }
        guard let dir = fdopendir(copy) else {
            close(copy)
            throw POSIXError(.EIO)
        }
        defer { closedir(dir) }
        while true {
            if stopped() { throw CancellationError() }
            errno = 0
            guard let ent = readdir(dir) else {
                if errno != 0 { throw POSIXError(.EIO) }
                break
            }
            let name = withUnsafeBytes(of: ent.pointee.d_name) {
                String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." { continue }
            var s = stat()
            guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else { throw POSIXError(.EIO) }
            let mode = s.st_mode & S_IFMT
            visit(
                Metadata(
                    name: name,
                    kind: mode == S_IFDIR ? VDIR.rawValue : mode == S_IFREG ? VREG.rawValue : VLNK.rawValue,
                    flags: s.st_flags, inode: s.st_ino, links: UInt32(s.st_nlink), logical: s.st_size,
                    allocated: s.st_blocks * 512,
                    date: Date(timeIntervalSince1970: Double(s.st_mtimespec.tv_sec)), birth: s.st_birthtimespec))
        }
    }
}

struct Total {
    var bytes: Int64 = 0
    var disk: Int64? = 0
    var partial = false
    var failure: String?
    var multipleLinks = false
    mutating func merge(_ child: Total) {
        bytes &+= child.bytes
        if let size = child.disk { disk? += size } else { disk = nil }
        partial = partial || child.partial || child.failure != nil
        multipleLinks = multipleLinks || child.multipleLinks
    }
}

enum Walk {
    static func localVolume(_ path: String) -> Bool {
        var fs = statfs()
        return statfs(path, &fs) == 0 && fs.f_flags & UInt32(MNT_LOCAL) != 0
    }
    static func scan(_ path: String, manual: Bool = false, stopped: () -> Bool, seed: (String, Total, String) -> Void)
        throws -> Total
    {
        var seen = Set<UInt64>()
        var rootStat = stat()
        guard lstat(path, &rootStat) == 0 else { return Total(failure: "不可读") }
        if !manual && !localVolume(path) { return Total(failure: "手动计算") }
        func descend(_ dir: String, _ depth: Int) throws -> Total {
            if stopped() { throw CancellationError() }
            var sum = Total()
            var folders = [String]()
            var s = stat()
            guard depth < 512, lstat(dir, &s) == 0, s.st_dev == rootStat.st_dev,
                s.st_flags & UInt32(SF_DATALESS) == 0
            else { return Total(partial: true) }
            do {
                try Metadata.enumerate(dir, stopped: stopped) { item in
                    if item.placeholder {
                        sum.partial = true
                        return
                    }
                    if item.directory {
                        folders.append(item.name)
                        return
                    }
                    guard item.regular else { return }
                    if let n = item.logical { sum.bytes &+= n } else { sum.partial = true }
                    if item.links > 1 {
                        sum.multipleLinks = true
                        if item.inode == 0 {
                            sum.disk = nil
                            return
                        }
                        if !seen.insert(item.inode).inserted { return }
                    }
                    if let n = item.allocated { sum.disk? += n } else { sum.disk = nil }
                }
            } catch is CancellationError { throw CancellationError() } catch {
                if let code = (error as? POSIXError)?.code, code == .EACCES || code == .EPERM {
                    sum.failure = "无权限"
                } else {
                    sum.partial = true
                }
            }
            for name in folders {
                let child = dir + "/" + name
                let value = try descend(child, depth + 1)
                sum.merge(value)
            }
            if (1...2).contains(depth), !sum.multipleLinks {
                seed(dir, sum, "\(s.st_ino)-\(s.st_birthtimespec.tv_sec)-\(s.st_birthtimespec.tv_nsec)")
            }
            return sum
        }
        return try descend(path, 0)
    }
}
