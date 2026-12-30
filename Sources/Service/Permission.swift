import CryptoKit
import Darwin
import Foundation
import Security

// This component is a PermissionRequest client, never a shell executor. It declines
// everything outside this deliberately small, completely displayable set.
struct Permission: Codable {
    let session: UUID
    let turn: UUID
    let command: String
    let directory: String
    let nonce: UUID
    var allowed: Bool {
        let items: Set<String> = [
            "/bin/date", "/bin/date -u", "/bin/pwd", "/bin/ls", "/bin/ls -la", "/bin/ls -l", "/usr/bin/whoami",
            "/usr/bin/id", "/usr/bin/uptime", "/usr/bin/true", "/usr/bin/sw_vers", "/usr/bin/uname -a",
        ]
        return items.contains(command) && directory.hasPrefix("/") && directory.utf8.count <= 360
            && !directory.hasHiddenControl && !directory.contains("\n") && !directory.contains("/../")
            && !directory.lowercased().contains("secret") && !directory.lowercased().contains("password")
            && !directory.lowercased().contains("token") && !directory.contains(".ssh")
    }
    var signal: Signal {
        Signal(
            kind: .codex, key: nonce.uuidString, title: "Codex 请求执行 \(command)",
            detail: "命令　\(command)\n目录　\(directory)\n会话　\(session.uuidString)\n轮次　\(turn.uuidString)")
    }
    static func parse(_ data: Data) -> Permission? {
        guard data.count <= 65536, let v = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            v["hook_event_name"] as? String == "PermissionRequest", v["tool_name"] as? String == "Bash",
            let fields = v["tool_input"] as? [String: Any],
            Set(fields.keys).isSubset(of: ["command", "description"]),
            let cmd = fields["command"] as? String, let dir = v["cwd"] as? String,
            let sid = UUID(uuidString: v["session_id"] as? String ?? ""),
            let turn = UUID(uuidString: v["turn_id"] as? String ?? "")
        else { return nil }
        let p = Permission(session: sid, turn: turn, command: cmd, directory: dir, nonce: UUID())
        return p.allowed ? p : nil
    }
    static func answer(_ result: String) -> String {
        guard ["allow", "deny"].contains(result) else { return "{}" }
        let val =
            ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": result]]]
            as [String: Any]
        guard let data = try? JSONSerialization.data(withJSONObject: val) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

struct HookInstaller {
    enum State: String {
        case absent = "未登记"
        case existing = "已登记，信任状态请在 Codex 核对"
        case conflict = "已有其他审批钩子"
        case unsafe = "配置不可写入"
        case stale = "版本已更新，请重新登记"
    }
    var home = FileManager.default.homeDirectoryForCurrentUser
    var executable = Bundle.main.executableURL!
    var file: URL { home.appendingPathComponent(".codex/hooks.json") }
    private var token: String { "MacEventHub.Permission.v1" }
    private func command() throws -> String {
        let path = executable.path
        guard !path.hasHiddenControl, !path.contains("'"), !path.contains("\n") else {
            throw Issue.message("请从不含引号的固定目录启动。")
        }
        let hash = try Data(contentsOf: executable, options: .mappedIfSafe).sha256
        return
            "if [ \"$(/usr/bin/shasum -a 256 '\(path)' | /usr/bin/cut -c 1-64)\" = '\(hash)' ]; then exec '\(path)' --codex-hook; else echo '{}'; fi # \(token)"
    }
    private func read() throws -> Data? {
        for node in [file.deletingLastPathComponent(), file] {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: node.path)) != nil {
                throw Issue.message("不会改动符号链接。")
            }
        }
        if !FileManager.default.fileExists(atPath: file.path) { return nil }
        let raw = try Data(contentsOf: file)
        guard raw.count < 500000 else { throw Issue.message("配置过大，请手工检查。") }
        return raw
    }
    private typealias Object = [String: Any]
    private func parse(_ d: Data?) throws -> (Object, Object, [Object]) {
        guard let d else { return ([:], [:], []) }
        guard let doc = try JSONSerialization.jsonObject(with: d) as? Object,
            let hooks = (doc["hooks"] ?? Object()) as? Object,
            let groups = (hooks["PermissionRequest"] ?? [Object]()) as? [Object]
        else { throw Issue.message("无法识别现有配置，未改动。") }
        return (doc, hooks, groups)
    }
    private func ours(_ g: Object) -> String? {
        guard g.count == 2, g["matcher"] as? String == "Bash", let hs = g["hooks"] as? [Object], hs.count == 1,
            hs[0]["type"] as? String == "command",
            hs[0]["statusMessage"] as? String == "等待 Mac 事件中心确认", hs[0]["timeout"] as? Int == 135,
            hs[0].count == 4,
            let cmd = hs[0]["command"] as? String, cmd.hasSuffix("# " + token), cmd.contains(" --codex-hook;")
        else { return nil }
        return cmd
    }
    func state() -> State {
        do {
            let (_, _, list) = try parse(read())
            if list.isEmpty { return .absent }
            if list.count == 1, let entry = ours(list[0]) {
                return entry == (try command()) ? .existing : .stale
            }
            return .conflict
        } catch { return .unsafe }
    }
    func set(_ enable: Bool) throws {
        let fm = FileManager.default
        let raw = try read()
        var (doc, hooks, list) = try parse(raw)
        if enable {
            guard list.isEmpty else { throw Issue.message("已有权限钩子，保留原配置，未重复登记。") }
            let cmd = try command()
            let handler: Object = [
                "type": "command", "command": cmd, "timeout": 135, "statusMessage": "等待 Mac 事件中心确认",
            ]
            list.append(["matcher": "Bash", "hooks": [handler]])
        } else {
            let own = list.indices.filter { ours(list[$0]) != nil }
            guard own.count == 1 else { throw Issue.message("无法唯一匹配本应用的钩子。") }
            list.remove(at: own[0])
        }
        if list.isEmpty {
            hooks.removeValue(forKey: "PermissionRequest")
        } else {
            hooks["PermissionRequest"] = list
        }
        doc["hooks"] = hooks
        let next = try JSONSerialization.data(
            withJSONObject: doc, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try fm.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard try read() == raw else { throw Issue.message("文件已变更，取消写入。") }
        if let raw {
            let backup = file.deletingLastPathComponent().appendingPathComponent(
                "mac-event-hub-\(UUID().short).bak")
            try raw.write(to: backup, options: .withoutOverwriting)
            _ = chmod(backup.path, 0o600)
        }
        try next.write(to: file, options: .atomic)
        _ = chmod(file.path, 0o600)
    }
}

extension Data {
    var sha256: String { CryptoKit.SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}

// Private Unix socket, no TCP approval route. Both sides must be the same signed
// executable. The client waits only for its in-memory nonce on this connection.
enum LocalIPC {
    // Foundation may return /var/... in a child and /private/var/... in the
    // parent. Derive both the endpoint and peer comparison from POSIX realpath.
    static func canonical(_ path: String) -> String? {
        guard let buf = realpath(path, nil) else { return nil }
        defer { free(buf) }
        return String(cString: buf)
    }
    static let executable = Bundle.main.executableURL.flatMap { canonical($0.path) }
    static var folder: String {
        "/private/tmp/maceventhub-\(getuid())-\(String((executable ?? "").sha256.prefix(10)))"
    }
    static var path: String { folder + "/request.sock" }
    static func prepare() -> Bool {
        guard executable != nil else { return false }
        if mkdir(folder, 0o700) != 0 && errno != EEXIST { return false }
        var s = stat()
        return lstat(folder, &s) == 0 && (s.st_mode & S_IFMT) == S_IFDIR && s.st_uid == getuid()
            && s.st_mode & 0o077 == 0
    }
    static func socketFD() -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if fd >= 0 { protect(fd) }
        return fd
    }
    static func protect(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }
    static func address(_ cb: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var a = sockaddr_un()
        let n = MemoryLayout<sockaddr_un>.size
        a.sun_family = sa_family_t(AF_UNIX)
        a.sun_len = UInt8(n)
        let p = Array(path.utf8) + [UInt8(0)]
        guard p.count <= MemoryLayout.size(ofValue: a.sun_path) else { return -1 }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: p) }
        return withUnsafePointer(to: &a) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { cb($0, socklen_t(n)) }
        }
    }
    static func trusted(_ fd: Int32) -> Bool {
        var uid = uid_t()
        var gid = gid_t()
        var pid = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 1
        else { return false }
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, 4096) > 0,
            let path = executable, canonical(String(cString: buf)) == path
        else { return false }
        var other: SecCode?
        var own: SecCode?
        guard
            SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &other)
                == errSecSuccess,
            SecCodeCopySelf([], &own) == errSecSuccess, let other, let own
        else { return false }
        func hash(_ code: SecCode) -> Data? {
            var ref: SecStaticCode?
            var info: CFDictionary?
            guard SecCodeCheckValidity(code, [], nil) == errSecSuccess,
                SecCodeCopyStaticCode(code, [], &ref) == errSecSuccess, let ref,
                SecCodeCopySigningInformation(ref, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                    == errSecSuccess
            else { return nil }
            return (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        }
        guard let fingerprint = hash(own), !fingerprint.isEmpty else { return false }
        return hash(other) == fingerprint
    }
    static func sendPacket(_ data: Data, fd: Int32) -> Bool {
        guard data.count < 4096 else { return false }
        let d = data + Data([10])
        return d.withUnsafeBytes { ptr in Darwin.send(fd, ptr.baseAddress, d.count, 0) == d.count }
    }
    static func readPacket(_ fd: Int32, seconds: Double) -> Data? {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        var out = Data()
        while out.count < 4096 {
            let remain = deadline - ProcessInfo.processInfo.systemUptime
            if remain <= 0 { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(remain * 1000)) > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: 1024)
            let n = recv(fd, &bytes, 1024, 0)
            guard n > 0 else { return nil }
            out.append(contentsOf: bytes.prefix(n))
            if let i = out.firstIndex(of: 10) { return out.prefix(upTo: i) }
        }
        return nil
    }
    static func request(_ p: Permission, timeout: Double = 121) -> String {
        guard p.allowed, prepare() else { return "{}" }
        let fd = socketFD()
        guard fd >= 0 else { return "{}" }
        defer { close(fd) }
        let start = Date()
        guard address({ Darwin.connect(fd, $0, $1) }) == 0, trusted(fd),
            let data = try? JSONEncoder().encode(p),
            sendPacket(data, fd: fd), let answer = readPacket(fd, seconds: timeout),
            Date().timeIntervalSince(start) < timeout
        else { return "{}" }
        let fields = String(decoding: answer, as: UTF8.self).split(separator: " ")
        guard fields.count == 2, fields[0] == p.nonce.uuidString else { return "{}" }
        return Permission.answer(String(fields[1]))
    }
    static func main() {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        print(Permission.parse(input).map { request($0) } ?? "{}")
    }
}

final class InboundTicket {
    let permission: Permission
    private var fd: Int32
    private let limit: Double
    let deadline: Date
    init(_ fd: Int32, _ p: Permission) {
        self.fd = fd
        permission = p
        limit = ProcessInfo.processInfo.systemUptime + 115
        deadline = Date().addingTimeInterval(115)
    }
    var alive: Bool {
        guard fd >= 0, Date() < deadline, ProcessInfo.processInfo.systemUptime < limit else { return false }
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&pollFD, 1, 0) == 0
    }
    @discardableResult func finish(_ decision: String) -> Bool {
        guard fd >= 0 else { return false }
        defer {
            close(fd)
            fd = -1
        }
        let outcome = alive && ["allow", "deny"].contains(decision) ? decision : "default"
        let sent = LocalIPC.sendPacket(Data((permission.nonce.uuidString + " " + outcome).utf8), fd: fd)
        return sent && outcome == decision
    }
    deinit { if fd >= 0 { close(fd) } }
}

final class HookServer {
    private var source: DispatchSourceRead?
    private var generation = UUID()
    var acceptTicket: ((InboundTicket) -> Void)?
    var running: Bool { source != nil }
    func start() throws {
        guard !running else { return }
        guard LocalIPC.prepare() else { throw Issue.message("无法建立本机审批目录。") }
        let fd = LocalIPC.socketFD()
        guard fd >= 0 else { throw Issue.message("无法打开审批通道。") }
        if FileManager.default.fileExists(atPath: LocalIPC.path) {
            let probe = LocalIPC.socketFD()
            guard probe >= 0 else {
                close(fd)
                throw Issue.message("审批通道不可用。")
            }
            let rc = LocalIPC.address { Darwin.connect(probe, $0, $1) }
            let err = errno
            close(probe)
            guard rc != 0, err == ECONNREFUSED else {
                close(fd)
                throw Issue.message("其他进程正在处理审批。")
            }
            unlink(LocalIPC.path)
        }
        guard LocalIPC.address({ bind(fd, $0, $1) }) == 0, listen(fd, 4) == 0,
            fcntl(fd, F_SETFL, O_NONBLOCK) == 0
        else {
            close(fd)
            throw Issue.message("本机审批监听失败。")
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        let token = UUID()
        generation = token
        let slots = DispatchSemaphore(value: 4)
        src.setEventHandler { [weak self] in
            let peer = Darwin.accept(fd, nil, nil)
            guard peer >= 0 else { return }
            guard slots.wait(timeout: .now()) == .success else {
                close(peer)
                return
            }
            LocalIPC.protect(peer)
            _ = fcntl(peer, F_SETFL, 0)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { slots.signal() }
                guard LocalIPC.trusted(peer), let data = LocalIPC.readPacket(peer, seconds: 3),
                    let req = try? JSONDecoder().decode(Permission.self, from: data), req.allowed
                else {
                    close(peer)
                    return
                }
                let ticket = InboundTicket(peer, req)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, self.running, let acceptTicket = self.acceptTicket
                    else {
                        ticket.finish("default")
                        return
                    }
                    acceptTicket(ticket)
                }
            }
        }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
    }
    func stop() {
        guard let src = source else { return }
        generation = UUID()
        source = nil
        unlink(LocalIPC.path)
        src.cancel()
        _ = rmdir(LocalIPC.folder)
    }
    deinit { stop() }
}
