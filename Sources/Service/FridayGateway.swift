import AppKit
import CryptoKit
import Foundation
import Security

// No identifiers, credentials or transport binaries are part of the portable build.
// A local profile is sealed by the app signature when installing an existing account.
struct FridayProfile: Decodable {
    let accountDigest: String
    let workerDigest: String
    let hookDigest: String
    let verifierDigest: String
    static func verified() throws -> Self {
        #if PERSONAL_FRIDAY
            guard let resources = Bundle.main.resourceURL else { throw Issue.message("缺少应用资源") }
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess,
                let code,
                SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckNestedCode), nil)
                    == errSecSuccess
            else { throw Issue.message("应用签名检查失败") }
            let profile = try JSONDecoder().decode(
                Self.self, from: Data(contentsOf: resources.appendingPathComponent("FridayProfile.json")))
            let client = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/dot-tunnel")
            guard try digest(client) == profile.workerDigest else { throw Issue.message("Friday 连接程序已变更") }
            return profile
        #else
            throw Issue.message("此安装未启用本机 Friday 连接")
        #endif
    }
    static func digest(_ url: URL) throws -> String {
        guard url.resolvingSymlinksInPath().path == url.path,
            try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else {
            throw Issue.message("文件位置已变更")
        }
        return SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)).map {
            String(format: "%02x", $0)
        }.joined()
    }
    func pairedAssets(_ folder: URL) -> Bool {
        let verifier = URL(fileURLWithPath: "/Applications/Friday 审批校验器.app/Contents/MacOS/Verifier")
        return (try? Self.digest(folder.appendingPathComponent("hook.py"))) == hookDigest
            && (try? Self.digest(verifier)) == verifierDigest
    }
}

struct FridayPaths {
    let support: URL
    var original: URL { support.appendingPathComponent("BossDot", isDirectory: true) }
    var approvals: URL { support.appendingPathComponent("FridayApproval", isDirectory: true) }
    var root: URL { support.appendingPathComponent("MacEventHub/Friday", isDirectory: true) }
    func checkpoint(_ relay: Bool) -> URL {
        original.appendingPathComponent(relay ? "approval.sealed" : "subscription.sealed")
    }
    func validate() throws {
        for dir in [root, approvals, original] {
            guard dir.resolvingSymlinksInPath().path == dir.path,
                let attr = try? FileManager.default.attributesOfItem(atPath: dir.path),
                attr[.type] as? FileAttributeType == .typeDirectory,
                (attr[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                let p = attr[.posixPermissions] as? NSNumber, p.intValue & 0o077 == 0
            else { throw Issue.message("请检查本机 Friday 数据目录") }
        }
        for value in [
            checkpoint(true), checkpoint(false), original.appendingPathComponent("dual.sqlite"),
            original.appendingPathComponent("session.lock"), original.appendingPathComponent("app.lock"),
        ] {
            guard value.path == value.resolvingSymlinksInPath().path,
                (try? value.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true
            else { throw Issue.message("请检查本机 Friday 文件") }
        }
    }
}

struct FridayLeases {
    let paths: FridayPaths
    let account: FridayCredentials
    func read(_ relay: Bool) throws -> [String: Any]? {
        let url = paths.checkpoint(relay)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard url.resolvingSymlinksInPath().path == url.path,
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            size > 0, size <= 131072
        else { throw Issue.message("订阅文件异常") }
        let clear = try account.open(Data(contentsOf: url))
        guard let obj = try JSONSerialization.jsonObject(with: clear) as? [String: Any],
            let saved = relay ? obj["codexApproval"] as? [String: Any] : obj,
            (saved["subscription"] as? [String])?.count == 3
        else { throw Issue.message("订阅格式不匹配") }
        return saved
    }
    func save(_ state: Any, relay: Bool) throws {
        let url = paths.checkpoint(relay)
        guard url.resolvingSymlinksInPath().path == url.path else { throw Issue.message("订阅文件位置异常") }
        if state is NSNull {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        guard let values = state as? [String: Any], (values["subscription"] as? [String])?.count == 3
        else { throw Issue.message("无法保存 Friday 订阅") }
        let object = relay ? ["codexApproval": values] : values
        let raw = try JSONSerialization.data(withJSONObject: object)
        try account.seal(raw).write(to: url, options: .atomic)
    }
    func startData(probe: Bool) throws -> Data {
        var data = [String: Any]()
        if !probe {
            data["key"] = account.key
            data["organization_id"] = account.organization_id
            data["tunnel_id"] = account.tunnel_id
        }
        data["state"] = try read(false)
        data["relay"] = try read(true)
        let packet = try JSONSerialization.data(withJSONObject: data) + Data([10])
        guard packet.count < 65536 else { throw Issue.message("订阅内容过大") }
        return packet
    }
}

@MainActor final class FridayChild {
    private var process: Process?
    private var input: FileHandle?
    private var serial = 0
    var running: Bool { process?.isRunning == true }
    var receive: (([String: Any]) -> Void)?
    var ended: ((Int32) -> Void)?
    enum TaskType { case check, gateway, receiver }

    func start(_ job: TaskType, initial: Data? = nil) throws {
        guard process == nil, let dir = Bundle.main.resourceURL?.appendingPathComponent("Friday") else {
            throw Issue.message("Friday 组件不可用")
        }
        let child = Process()
        let to = Pipe()
        let from = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        var arguments = [
            "-IBSu", "-c",
            "import sys,os,runpy;sys.path.insert(0,os.getcwd());runpy.run_module(sys.argv.pop(1),run_name='__main__')",
        ]
        switch job {
        case .check: arguments += ["preflight"]
        case .gateway: arguments += ["service"]
        case .receiver: arguments += ["broker", "watch"]
        }
        child.arguments = arguments
        child.currentDirectoryURL = dir
        child.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(),
        ]
        child.standardInput = to
        child.standardOutput = from
        child.standardError = FileHandle.nullDevice
        try child.run()
        serial += 1
        let generation = serial
        process = child
        input = to.fileHandleForWriting
        let pipe = from.fileHandleForReading
        Task.detached(priority: .utility) { [weak self] in
            var pending = Data()
            while true {
                let chunk = pipe.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                if pending.count > 131072 {
                    child.terminate()
                    break
                }
                while let end = pending.firstIndex(of: 10) {
                    let packet = Data(pending[..<end])
                    pending.removeSubrange(...end)
                    await self?.decode(packet, generation: generation)
                }
            }
            try? pipe.close()
            child.waitUntilExit()
            await self?.finished(child.terminationStatus, generation: generation)
        }
        if let initial {
            do { try input?.write(contentsOf: initial) } catch {
                stop()
                throw error
            }
        }
    }
    private func decode(_ data: Data, generation: Int) {
        guard serial == generation,
            let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        receive?(message)
    }
    private func finished(_ result: Int32, generation: Int) {
        guard serial == generation else { return }
        try? input?.close()
        input = nil
        process = nil
        ended?(result)
    }
    func write(_ line: String) throws {
        guard running, let input else { throw Issue.message("Friday 连接未就绪") }
        try input.write(contentsOf: Data((line + "\n").utf8))
    }
    func stop() {
        serial += 1
        try? input?.close()
        input = nil
        if let child = process {
            if child.isRunning { child.terminate() }
            let limit = ProcessInfo.processInfo.systemUptime + 2
            while child.isRunning && ProcessInfo.processInfo.systemUptime < limit {
                usleep(20_000)
            }
        }
        process = nil
    }
}
extension FridayLeases {
    static func load(_ paths: FridayPaths, interactive: Bool) throws -> Self {
        try paths.validate()
        let profile = try FridayProfile.verified()
        guard profile.pairedAssets(paths.approvals) else { throw Issue.message("已配对的审批组件有变动") }
        guard let account = try FridayVault.read(interactive: interactive),
            (account.organization_id + "|" + account.tunnel_id).sha256 == profile.accountDigest,
            account.storageKey.count == 32, !account.key.isEmpty
        else { throw Issue.message("Friday 身份不匹配") }
        return Self(paths: paths, account: account)
    }
}

#if PERSONAL_FRIDAY
    // A private build may validate the two existing subscriptions without
    // acquiring the publisher lock or asking the service to renew either lease.
    @MainActor final class FridayPreflight: NSObject, NSApplicationDelegate {
        var child = FridayChild()
        let paths = FridayPaths(
            support: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true))
        private var finished = false
        private var boss = false
        private var phone = false
        private var filename: String { "preflight.json" }

        private func record(_ state: String) {
            let summary: [String: Any] = [
                "result": state, "at": Date().timeIntervalSince1970,
                "boss": boss, "phone": phone, "trusted": AXIsProcessTrusted(),
            ]
            if let data = try? JSONSerialization.data(withJSONObject: summary) {
                try? data.write(to: paths.root.appendingPathComponent(filename), options: .atomic)
            }
        }
        private func end(_ state: String) {
            if finished { return }
            finished = true
            record(state)
            NSApp.terminate(nil)
        }
        func applicationDidFinishLaunching(_ notification: Notification) {
            guard FridayMode.read(in: paths.root).comparing else {
                NSApp.terminate(nil)
                return
            }
            record("checking")
            let interactive = CommandLine.arguments.contains("--request-friday-access")
            let root = paths
            Task { [self] in
                do {
                    let packet = try await Task.detached(priority: .utility) {
                        try FridayLeases.load(root, interactive: interactive).startData(probe: true)
                    }.value
                    child.receive = { [weak self] d in
                        guard d["stage"] as? String == "checked" else { return }
                        self?.boss = d["boss"] as? Bool == true
                        self?.phone = d["approvals"] as? Bool == true
                    }
                    child.ended = { [weak self] rc in
                        guard let self else { return }
                        self.end(rc == 0 && self.boss && self.phone ? "ready" : "check-\(rc)")
                    }
                    try child.start(.check, initial: packet)
                } catch let err as FridayVault.Failure {
                    end("keychain-\(err.code)")
                } catch let err as Issue {
                    end(err.localizedDescription)
                } catch { end("unavailable") }
            }
        }
        func applicationWillTerminate(_ notification: Notification) { child.stop() }
    }
#endif
