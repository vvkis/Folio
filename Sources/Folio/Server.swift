import AppKit
import Security

enum Auth: String, CaseIterable, Codable {
    case agent = "SSH Agent"
    case key = "密钥文件"
    case password = "密码"
}

struct Server: Codable, Identifiable, Equatable {
    var id = UUID()
    var alias = ""
    var host = ""
    var user = NSUserName()
    var port = 22
    var start = ""
    var auth = Auth.agent
    var key = ""
    var title: String { alias.isEmpty ? host : alias }
    var endpoint: String { "\(user)@\(host.contains(":") ? "[\(host)]" : host):\(port)" }
    var account: String { id.uuidString + "-" + endpoint }
    var location: Location { Location(server: id, path: start) }

    mutating func parse(_ input: String) throws {
        guard let c = URLComponents(string: input), c.scheme?.lowercased() == "ssh",
            c.password == nil, c.query == nil, c.fragment == nil, let name = c.host
        else {
            throw Problem("请输入 ssh://用户@主机:端口/目录，地址中不能包含密码、查询或片段。")
        }
        var draft = self
        draft.host = name.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        draft.port = c.port ?? 22
        draft.user = c.user ?? NSUserName()
        draft.start = c.path
        try draft.validate()
        self = draft
    }

    func validate() throws {
        func matches(_ value: String, _ pattern: String) -> Bool {
            value.range(of: pattern, options: .regularExpression) != nil && !value.contains("\n")
        }
        guard matches(host, #"^[A-Za-z0-9:][A-Za-z0-9.:-]*$"#),
            matches(user, #"^[\p{L}0-9_][\p{L}0-9_.-]*$"#), (1...65535).contains(port),
            start.isEmpty || start.hasPrefix("/"),
            !start.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw Problem("请检查主机、用户名、端口 (1–65535) 和起始目录（绝对路径或留空）。") }
        if auth == .key && (!key.hasPrefix("/") || key.contains("%") || key.contains("${") || key.contains("\n")) {
            throw Problem("请选择本机 SSH 私钥文件。")
        }
    }

    func arguments(interactive: Bool) throws -> [String] {
        try validate()
        var args = [
            "-F", "/dev/null", "-o", "ConnectTimeout=12", "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=2", "-o", "UpdateHostKeys=no", "-o", "NumberOfPasswordPrompts=1",
            "-o", "StrictHostKeyChecking=" + (interactive ? "yes" : "ask"),
            "-o", "UserKnownHostsFile=\"\(Preferences.support.path)/known_hosts\"",
            "-o", "GlobalKnownHostsFile=none", "-o", "ForwardAgent=no", "-p", String(port), "-l", user,
        ]
        switch auth {
        case .agent: args += ["-o", "PreferredAuthentications=publickey", "-o", "IdentityFile=none"]
        case .key: args += ["-o", "PreferredAuthentications=publickey", "-o", "IdentitiesOnly=yes", "-i", key]
        case .password: args += ["-o", "PreferredAuthentications=password", "-o", "PubkeyAuthentication=no"]
        }
        args += interactive ? ["-tt", host] : ["-T", "-s", host, "sftp"]
        return args
    }
}

enum Passwords {
    static func query(_ server: Server) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.folio.sftp",
            kSecAttrAccount as String: server.account,
        ]
    }
    static func read(_ server: Server) -> String? {
        var q = query(server)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
    static func forget(_ server: Server) { SecItemDelete(query(server) as CFDictionary) }
    static func save(_ value: String, for server: Server) throws {
        var q = query(server)
        let update = [kSecValueData as String: Data(value.utf8)]
        var result = SecItemUpdate(q as CFDictionary, update as CFDictionary)
        if result == errSecItemNotFound {
            q.merge(update) { _, new in new }
            result = SecItemAdd(q as CFDictionary, nil)
        }
        if result != errSecSuccess { throw Problem("钥匙串保存失败，错误码 \(result)") }
    }
}

// One private request/response pipe pair per SSH process. Secrets stay out of argv,
// the environment, the session file and the helper script.
final class AskPass: @unchecked Sendable {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let request: FileHandle
    private let answer: FileHandle
    private let server: Server
    private var pending: String?
    private var buffer = Data()
    var helper: String { folder.appendingPathComponent("ask").path }

    init(_ server: Server) throws {
        self.server = server
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func pipe(_ url: URL) throws -> FileHandle {
            guard mkfifo(url.path, 0o600) == 0 else { throw Problem("无法初始化登录提示") }
            let fd = open(url.path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { throw Problem("无法打开登录管道") }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        request = try pipe(folder.appendingPathComponent("request"))
        answer = try pipe(folder.appendingPathComponent("answer"))
        let script = #"""
            #!/bin/sh
            cd "${0%/*}" || exit 1
            printf '%s\000' "$1" > request
            IFS= read -r reply < answer || exit 1
            [ -n "$reply" ] || exit 1
            printf '%s\n' "$reply"
            """#
        try script.write(toFile: helper, atomically: true, encoding: .utf8)
        guard chmod(helper, 0o700) == 0 else { throw Problem("登录辅助程序无法执行") }
        request.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            DispatchQueue.main.async { [weak self] in self?.receive(chunk) }
        }
    }
    deinit {
        request.readabilityHandler = nil
        try? FileManager.default.removeItem(at: folder)
    }

    @MainActor private func receive(_ data: Data) {
        buffer.append(data)
        guard buffer.last == 0 else { return }
        let prompt = String(decoding: buffer.dropLast(), as: UTF8.self)
        buffer.removeAll()
        var reply = ""
        defer { try? answer.write(contentsOf: Data((reply + "\n").utf8)) }
        let alert = NSAlert()
        alert.informativeText = server.endpoint + "\n\n" + prompt
        if prompt.contains("Are you sure you want to continue connecting") && prompt.contains("SHA256:") {
            alert.messageText = "请先核对服务器指纹"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "信任并连接")
            if alert.runModal() == .alertSecondButtonReturn { reply = "yes" }
            return
        }
        guard server.auth != .agent else { return }
        if server.auth == .password, let saved = Passwords.read(server) {
            reply = saved
            return
        }
        alert.messageText = server.auth == .key ? "输入密钥口令" : "输入登录密码"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.showsSuppressionButton = server.auth == .password
        alert.suppressionButton?.title = "在钥匙串中记住密码"
        alert.addButton(withTitle: "连接")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn && field.stringValue.utf8.count < 1024 {
            reply = field.stringValue
            if alert.suppressionButton?.state == .on { pending = reply }
        }
    }

    @MainActor func authenticated() {
        if let pending {
            do { try Passwords.save(pending, for: server) } catch { NSAlert(error: error).runModal() }
            self.pending = nil
        }
    }
}
