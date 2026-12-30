import Foundation

extension Smoke {
    @MainActor static func inputs(_ root: URL) async throws {
        try handoff(root)
        let path = root.appendingPathComponent("drop")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let old = path.appendingPathComponent("原有文件.txt")
        try Data().write(to: old)
        let a = try FolderScan.scan(path)
        let new = path.appendingPathComponent("新增.txt")
        try Data([1]).write(to: new)
        try Data().write(to: path.appendingPathComponent(".private"))
        try Data().write(to: path.appendingPathComponent("pending.crdownload"))
        try FileManager.default.createSymbolicLink(
            at: path.appendingPathComponent("link"), withDestinationURL: old)
        let b = try FolderScan.scan(path)
        try check(b.added(after: a).map(\.name) == ["新增.txt"], "only names of new ordinary files")
        let c = try FolderScan.scan(path)
        try check(c.added(after: b).count == 0, "folder idle dedup")
        let watcher = FolderWatcher()
        let state = DispatchSemaphore(value: 0)
        let receive = DispatchSemaphore(value: 0)
        watcher.status = { note in if note.contains("已监听") { state.signal() } }
        watcher.emit = { s in
            if s.kind == .file && s.title == "真实变动.pdf" && !s.detail.contains("fixture") { receive.signal() }
        }
        watcher.start(path)
        try await waitFor(state, "file watcher ready")
        try Data("fixture".utf8).write(to: path.appendingPathComponent("真实变动.pdf"))
        try await waitFor(receive, "live file notification without body")
        watcher.stop()
        let app = AppID.boss
        let firstSample = Signal(
            kind: .boss, key: String(repeating: "a", count: 64), title: "敏感预览", detail: "会话正文")
        let comparisonFolder = root.appendingPathComponent("comparison")
        try FileManager.default.createDirectory(at: comparisonFolder, withIntermediateDirectories: true)
        var comparison = BossComparison(directory: comparisonFolder)
        try comparison.observe(firstSample)
        try check(comparison.snapshot.samples.isEmpty, "no comparison before independent baseline")
        try comparison.check(ready: true, trusted: true)
        try comparison.observe(firstSample)
        try comparison.observe(firstSample)
        let json = try String(
            contentsOf: comparisonFolder.appendingPathComponent("observations.json"), encoding: .utf8)
        try check(
            comparison.snapshot.samples.count == 1 && json.contains(firstSample.digest)
                && !json.contains(firstSample.key)
                && !json.contains(firstSample.title) && !json.contains(firstSample.detail),
            "BOSS comparison only saves one opaque digest")
        var reopened = BossComparison(directory: comparisonFolder)
        try check(
            !reopened.snapshot.ready && reopened.snapshot.samples == comparison.snapshot.samples,
            "comparison restart requires a fresh list")
        try reopened.check(ready: true, trusted: false, now: Date().addingTimeInterval(172810))
        try check(
            !reopened.snapshot.ready && reopened.snapshot.samples.isEmpty,
            "untrusted and stale comparison evidence discarded")
        var alarm: [String: Any] = [
            "processImagePath": "/test/BossZP.app/BossZP", "processID": 72,
            "subsystem": "com.apple.UserNotifications", "category": "Connections",
            "formatString": "[%{public}@] Setting badge number to %{public}@",
            "eventMessage": NoticeParser.bossBadge + "4",
        ]
        let badge = try JSONSerialization.data(withJSONObject: alarm)
        try check(
            NoticeParser.bossProbe(badge) == 72 && NoticeParser.read(badge, allow: [app]) == nil,
            "BOSS badge triggers list verification only")
        alarm["eventMessage"] = NoticeParser.bossBadge + "42 more"
        try check(
            try NoticeParser.bossProbe(JSONSerialization.data(withJSONObject: alarm)) == nil,
            "invalid BOSS probe ignored")
        alarm["subsystem"] = "com.apple.containermanager"
        alarm["category"] = "unspecified"
        alarm["formatString"] = "%{public}s: success"
        alarm["eventMessage"] = NoticeParser.bossActivity
        try check(
            try NoticeParser.bossProbe(JSONSerialization.data(withJSONObject: alarm)) == 72,
            "BOSS activity only for signed list pid")
        try check(
            NoticeParser.predicate([app], probeBoss: true)?.contains("BossZP.app/BossZP") == true
                && NoticeParser.predicate([app])?.contains("BossZP.app/BossZP") == false,
            "BOSS probes require opt in")
        let notice = try JSONSerialization.data(withJSONObject: [
            "processImagePath": "/usr/sbin/usernoted", "category": "application",
            "formatString": "Delivering %@",
            "eventMessage": "Delivering <NotificationRecord app:\"com.apple.mail\" content ...",
        ])
        try check(
            NoticeParser.read(notice, allow: ["com.apple.mail"]) == "com.apple.mail", "mail notification id")
        try check(NoticeParser.read(notice, allow: ["com.example.other"]) == nil, "ignore other app")
        try check(NoticeParser.predicate(["foo\"bad"]) == nil, "only validated bundle identifiers")
        let server = WebReceiver()
        let token = try Vault.random()
        let j = try Journal(at: root)
        let s = Settings()
        var inserts = 0
        server.onEvent = { input in input.respond(journal: j, settings: s) { _ in inserts += 1 } }
        try server.start(port: 0, token: token)
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.boundPort)"
        func send(_ path: String, body: String? = nil, bad: Bool = false) async throws -> (
            Int, [String: String]
        ) {
            var request = URLRequest(url: URL(string: base + path)!)
            request.timeoutInterval = 4
            request.setValue("Bearer " + (bad ? "bad" : token), forHTTPHeaderField: "Authorization")
            if let body {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = Data(body.utf8)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            let reply = try JSONDecoder().decode([String: String].self, from: data)
            return ((response as! HTTPURLResponse).statusCode, reply)
        }
        let health = try await send("/v1/health")
        try check(health.0 == 200, "loopback server authenticated")
        let bad = try await send("/v1/health", bad: true)
        try check(bad.0 == 401, "reject unauthorized")
        let payload = #"{"id":"test-1","title":"报价","detail":"测试数据"}"#
        let first = try await send("/v1/events", body: payload)
        let second = try await send("/v1/events", body: payload)
        try check(
            first.0 == 202 && second.0 == 200 && first.1["id"] == second.1["id"] && inserts == 1,
            "HTTP retry dedup")
        let altered = try await send("/v1/events", body: #"{"id":"test-1","title":"other"}"#)
        try check(altered.0 == 409, "id mismatch conflict")
        let attack = try await send("/v1/events", body: #"{"id":"test-2","title":"bad","target":"codex"}"#)
        try check(attack.0 == 422, "no target injection")
        let decision = try await send("/v1/approve", body: payload)
        try check(decision.0 == 404, "no approval endpoint")
        let id = first.1["id"]!
        let receipt = try await send("/v1/events/" + id)
        try check(receipt.0 == 200 && Set(receipt.1.keys) == ["status", "id"], "no body in receipts")
        let sdkHealth = try await sdk(port: server.boundPort, token: token, args: ["health"])
        try check(sdkHealth["service"] == "MacEventHub", "Python SDK health")
        let args = ["send", "sdk-1", "示例构建", "本机验证"]
        let enqueued = try await sdk(port: server.boundPort, token: token, args: args)
        let again = try await sdk(port: server.boundPort, token: token, args: args)
        let progress = try await sdk(
            port: server.boundPort, token: token, args: ["status", enqueued["id"] ?? ""])
        try check(
            inserts == 2 && enqueued == again && progress == enqueued && progress["status"] == "received",
            "Python SDK submit, replay, status")
        let replay =
            "POST /v1/events HTTP/1.1\r\nHost: 127.0.0.1:1\r\nAuthorization: Bearer \(token)\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n"
        if case .reply(let r) = WebInput.parse(Data(replay.utf8), port: 1, token: token) {
            try check(r.code == 400, "ambiguous content length")
        } else {
            throw Issue.message("bad duplicate headers")
        }
    }
    static func waitFor(_ signal: DispatchSemaphore, _ name: String) async throws {
        let ok = await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: signal.wait(timeout: .now() + 3) == .success) }
        }
        try check(ok, name)
    }
}
