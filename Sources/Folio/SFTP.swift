import Foundation

// SFTP v3. Serialize packets on one actor per pane. The only permitted file open
// uses SSH_FXF_READ. Names are length-prefixed bytes, never shell or batch input.
struct Packet {
    var data = Data()
    var cursor = 0
    static let malformed = Problem("无效的 SFTP 数据包，请确认服务器启用了 SFTP 子系统。")
    mutating func put(_ n: UInt32) {
        withUnsafeBytes(of: n.bigEndian) { data.append(contentsOf: $0) }
    }
    mutating func put64(_ n: UInt64) {
        withUnsafeBytes(of: n.bigEndian) { data.append(contentsOf: $0) }
    }
    mutating func put(_ bytes: Data) {
        put(UInt32(bytes.count))
        data.append(bytes)
    }
    mutating func put(_ s: String) { put(Data(s.utf8)) }
    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - cursor else { throw Self.malformed }
        defer { cursor += count }
        return data.subdata(in: cursor..<(cursor + count))
    }
    mutating func uint() throws -> UInt32 {
        try take(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }
    mutating func bytes() throws -> Data { try take(Int(uint())) }
    mutating func string() throws -> String {
        guard let s = String(data: try bytes(), encoding: .utf8), !s.contains("\0") else { throw Self.malformed }
        return s
    }
    mutating func entry(at location: Location) throws -> Entry {
        let flags = try uint()
        var size: Int64?
        var mode: UInt32 = 0
        var modified: Date?
        if flags & 1 != 0 { size = try take(8).reduce(0) { ($0 << 8) | Int64($1) } }
        if flags & 2 != 0 { _ = try take(8) }
        if flags & 4 != 0 { mode = try uint() & 0o170000 }
        if flags & 8 != 0 {
            _ = try uint()
            modified = Date(timeIntervalSince1970: TimeInterval(try uint()))
        }
        if flags & 0x8000_0000 != 0 {
            for _ in 0..<(try uint()) {
                _ = try bytes()
                _ = try bytes()
            }
        }
        let folder = mode == 0o040000
        let id = "\(mode):\(size ?? -1):\(modified?.timeIntervalSince1970 ?? -1)"
        return Entry(
            location: location, folder: folder, link: mode != 0o100000 && !folder, identity: id,
            bytes: folder ? nil : size, modified: modified)
    }
}

private final class Diagnostics {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        data = data.suffix(8192)
    }
    var failure: Problem {
        lock.lock()
        defer { lock.unlock() }
        let message = String(decoding: data, as: UTF8.self)
        if message.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return Problem("主机密钥已变化，已停止连接。请联系管理员重新核验指纹，再更新 Folio 的 known_hosts。")
        }
        if message.contains("Permission denied") { return Problem("SSH 登录失败。请检查认证方式或在设置中清除已保存密码后重试。") }
        if message.contains("subsystem request failed") { return Problem("服务器未启用 SFTP 子系统。") }
        if message.contains("Host key verification failed") { return Problem("主机密钥未通过核验。") }
        return Problem("SSH 已断开。请检查网络、地址和服务器 SFTP 服务。")
    }
}

actor SFTP {
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let process = Process()
    private let diagnostics = Diagnostics()
    private var sequence: UInt32 = 0
    private var ready = false
    private let server: Server?
    private let disconnected: () -> Void
    private var ask: AskPass?

    // A nil server is used only by integration tests with macOS's local sftp-server.
    init(server: Server?, disconnected: @escaping () -> Void = {}) {
        self.server = server
        self.disconnected = disconnected
    }

    nonisolated func stop() {
        if process.isRunning { process.terminate() }
    }
    deinit { stop() }

    private func connect() throws {
        if ready { return }
        try Task.checkCancellation()
        if let server {
            try FileManager.default.createDirectory(
                at: Preferences.support, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = try server.arguments(interactive: false)
            let helper = try AskPass(server)
            ask = helper
            var env = ProcessInfo.processInfo.environment
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["SSH_ASKPASS"] = helper.helper
            env["LC_ALL"] = "C"
            process.environment = env
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/libexec/sftp-server")
            process.arguments = ["-R"]
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        errors.fileHandleForReading.readabilityHandler = { [diagnostics] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { diagnostics.append(data) }
        }
        process.terminationHandler = { [disconnected] _ in disconnected() }
        try process.run()
        do {
            var initPacket = Packet(data: Data([1]))
            initPacket.put(3)
            var response = try exchange(initPacket, timeout: 180)
            guard try response.take(1).first == 2, try response.uint() == 3 else { throw Packet.malformed }
            ready = true
            if let ask { DispatchQueue.main.async { ask.authenticated() } }
            ask = nil
        } catch {
            stop()
            throw error
        }
    }

    private func read(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try output.fileHandleForReading.read(upToCount: count - data.count), !chunk.isEmpty
            else {
                throw diagnostics.failure
            }
            data.append(chunk)
        }
        return data
    }

    private func exchange(_ packet: Packet, timeout: Double = 35) throws -> Packet {
        let timer = DispatchWorkItem { [weak self] in self?.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        defer { timer.cancel() }
        do {
            var frame = Packet()
            frame.put(packet.data)
            try input.fileHandleForWriting.write(contentsOf: frame.data)
            var header = Packet(data: try read(4))
            let count = Int(try header.uint())
            guard count >= 5, count <= 16 * 1024 * 1024 else { throw Packet.malformed }
            return Packet(data: try read(count))
        } catch {
            stop()
            throw error
        }
    }

    private func request(_ kind: UInt8, expecting expected: UInt8, _ fields: (inout Packet) -> Void) throws
        -> Packet?
    {
        sequence &+= 1
        var packet = Packet(data: Data([kind]))
        packet.put(sequence)
        fields(&packet)
        var reply = try exchange(packet)
        let type = try reply.take(1).first
        guard try reply.uint() == sequence else { throw Packet.malformed }
        if type == 101 {
            let code = try reply.uint()
            if code == 1 && (kind == 12 || kind == 5) { return nil }
            if code == 0 && kind == 4 { return reply }
            throw Problem([2: "远程路径不存在", 3: "没有远程读取权限", 8: "服务器不支持此 SFTP 操作"][code] ?? "SFTP 读取失败（\(code)）")
        }
        guard type == expected else { throw Packet.malformed }
        return reply
    }

    private func close(_ handle: Data) {
        _ = try? request(4, expecting: 101) { $0.put(handle) }
    }

    func list(_ target: Location, includeHidden: Bool = false) throws -> (Location, [Entry]) {
        try connect()
        try Task.checkCancellation()
        var real = try request(16, expecting: 104) { $0.put(target.path.isEmpty ? "." : target.path) }!
        guard try real.uint() == 1 else { throw Packet.malformed }
        let path = try real.string()
        guard path.hasPrefix("/") else { throw Packet.malformed }
        let location = Location(server: target.server, path: path)
        var open = try request(11, expecting: 102) { $0.put(path) }!
        let handle = try open.bytes()
        defer { close(handle) }
        var items = [Entry]()
        while true {
            try Task.checkCancellation()
            guard var names = try request(12, expecting: 104, { $0.put(handle) }) else { break }
            let count = try names.uint()
            if count == 0 { break }
            for _ in 0..<count {
                let name = try names.string()
                _ = try names.bytes()
                guard !name.isEmpty, !name.contains("/") else { throw Packet.malformed }
                var entry = try names.entry(at: location.child(name))
                entry.hidden = name.hasPrefix(".")
                if name != "." && name != ".." && (includeHidden || !name.hasPrefix(".")) { items.append(entry) }
            }
        }
        return (location, items)
    }

    func download(_ entry: Entry, to file: URL, progress: (Int64) -> Void) throws {
        guard ready, !entry.link, !entry.folder else { throw Problem("仅可预览远程普通文件") }
        var open = try request(3, expecting: 102) {
            $0.put(entry.location.path)
            $0.put(1)
            $0.put(0)
        }!
        let handle = try open.bytes()
        defer { close(handle) }
        try Data().write(to: file, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        var offset: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard
                var packet = try request(
                    5, expecting: 103,
                    {
                        $0.put(handle)
                        $0.put64(UInt64(offset))
                        $0.put(32768)
                    })
            else { break }
            let chunk = try packet.bytes()
            guard !chunk.isEmpty && chunk.count <= 32768 else { throw Packet.malformed }
            offset += Int64(chunk.count)
            if let bytes = entry.bytes, offset > bytes { throw Problem("远程文件已更改，请刷新后重试。") }
            try writer.write(contentsOf: chunk)
            progress(offset)
        }
        if let bytes = entry.bytes, offset != bytes { throw Problem("远程文件不完整，请刷新后重试。") }
    }
}

extension SFTP {
    func measure(_ root: Location) async throws -> Total {
        var result = Total(disk: nil)
        var stack = [root]
        var visited = Set<Location>()
        while let dir = stack.popLast() {
            try Task.checkCancellation()
            do {
                let (real, items) = try list(dir, includeHidden: true)
                guard real == dir, visited.insert(real).inserted else {
                    result.partial = true
                    continue
                }
                for item in items where !item.link {
                    if item.folder {
                        stack.append(item.location)
                    } else if let n = item.bytes {
                        result.bytes &+= n
                    } else {
                        result.partial = true
                    }
                }
            } catch is CancellationError { throw CancellationError() } catch {
                if dir == root { return Total(failure: error.localizedDescription.contains("权限") ? "无权限" : "不可读") }
                result.partial = true
            }
            await Task.yield()
        }
        return result
    }
}
