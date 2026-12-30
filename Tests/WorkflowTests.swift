import Foundation

extension Smoke {
    static func sdk(port: UInt16, token: String, args: [String]) async throws -> [String: String] {
        try await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.environment = [
                "HUB_TOKEN": token, "PYTHONDONTWRITEBYTECODE": "1", "PATH": "/usr/bin:/bin",
                "LANG": "en_US.UTF-8",
            ]
            p.arguments = ["-B", "Examples/eventhub.py", "--port", String(port)] + args
            p.standardInput = FileHandle.nullDevice
            let output = Pipe()
            p.standardOutput = output
            try p.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if args.first == "confirm" {
                let result = try JSONDecoder().decode([String: Bool].self, from: bytes)
                guard let confirmed = result["confirmed"], p.terminationStatus == (confirmed ? 0 : 2) else {
                    throw Issue.message("Invalid decision code")
                }
                return ["confirmed": String(confirmed)]
            }
            guard p.terminationStatus == 0 else { throw Issue.message("Python client failed") }
            return try JSONDecoder().decode([String: String].self, from: bytes)
        }.value
    }

    static func outbox(_ root: URL, event: Entry) async throws {
        let temp = root.appendingPathComponent("port")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", "-B", "Tests/LocalReceiver.py", temp.path]
        try p.run()
        defer {
            if p.isRunning { p.terminate() }
            p.waitUntilExit()
        }
        var port: UInt16?
        for _ in 0..<100 where port == nil {
            try await Task.sleep(nanoseconds: 40_000_000)
            port = (try? String(contentsOf: temp, encoding: .utf8)).flatMap { UInt16($0) }
        }
        guard let port else { throw Issue.message("receiver failed") }
        let url = "http://127.0.0.1:\(port)"
        let request = try Remote.notification(event, to: url + "/accept", channel: .webhook)
        let post = await Remote.send(request, agent: false, channel: .webhook)
        guard case .done(let msg) = post else { throw Issue.message("unexpected loopback outcome \(post)") }
        try check(msg.contains("202"), "outbound webhook posts approved fields with stable id")
        let redirect = try Remote.notification(event, to: url + "/redirect", channel: .webhook)
        let blocked = await Remote.send(redirect, agent: false, channel: .webhook)
        guard case .failed(let detail) = blocked else { throw Issue.message("redirect not blocked") }
        try check(detail.contains("重定向"), "HTTP redirect never forwards the event")
    }

    static func guardrails(_ root: URL) throws {
        let path = root.appendingPathComponent("burst")
        let j = try Journal(at: path)
        let rule = Rule(name: "文件名整理", kind: .file, target: .deepSeek, task: "只看标题", ask: false)
        var settings = Settings(rules: [rule])
        func signal(_ n: Int) -> Signal {
            Signal(kind: .file, key: "file-\(n)", title: "报告 \(n).pdf", detail: "")
        }
        try check(
            try j.ingest(signal(-1), settings: settings)?.stage == .received,
            "unconfigured API keeps automatic tasks local")
        settings.apiID = "mock"
        settings.rules[0].automaticProfile = settings.profile(.deepSeek)
        let time = Date()
        for i in 0..<20 {
            let date = time.addingTimeInterval(Double(i / 3) * 61)
            let event = try j.ingest(signal(i), settings: settings, now: date)!
            guard event.automaticRule == rule.id && event.stage == .queued else {
                throw Issue.message("rate accounting failed")
            }
            try j.transition(event, to: .denied, "test", now: date)
            if i == 2 {
                try j.purge(before: date.addingTimeInterval(1), now: date)
                let other = try Journal(at: path)
                let spill = try other.ingest(signal(-2), settings: settings, now: date)!
                try check(
                    spill.stage == .waiting && spill.automaticRule == nil,
                    "automatic rate limit survives history clear and restart")
            }
        }
        let daily = try j.ingest(signal(20), settings: settings, now: time.addingTimeInterval(500))!
        try check(daily.stage == .waiting, "rolling day automatic limit")
        try check(
            try j.ingest(signal(21), settings: settings, now: time.addingTimeInterval(86401))?.stage == .queued,
            "automatic budget replenishes")
        for target: Destination in [.codex, .harness, .deepSeek] {
            let low = Rule(name: "只读分类", kind: .file, target: target, task: "摘要", ask: false)
            try check(!low.requiresDecision, "opt-in automatic low-risk text task " + target.rawValue)
            var blocked = low
            for kind: Kind in [.webhook, .boss, .notification, .calendar, .codex, .friday] {
                blocked.kind = kind
                if !blocked.requiresDecision { throw Issue.message("untrusted auto rule") }
            }
            var untrusted = low
            untrusted.automaticProfile = "secret-profile"
            let pack = try JSONEncoder().encode(RulePack([untrusted]))
            try check(
                !String(decoding: pack, as: UTF8.self).contains("secret-profile"),
                "no profile in exported " + target.rawValue + " consent")
        }
        let samples = try RulePack.read(Data(contentsOf: URL(fileURLWithPath: "Examples/sample-rules.json")))
        try check(
            samples.map(\.target) == [.codex, .harness, .deepSeek]
                && samples.allSatisfy { !$0.enabled && $0.ask },
            "portable examples use only supported agents and require review")
        let large = RulePack(
            (0..<200).map { _ in
                Rule(name: "共享规则", kind: .wake, target: .codex, task: String(repeating: "a", count: 1800))
            })
        let encoded = try JSONEncoder().encode(large)
        try check(try RulePack.read(encoded).count == 200, "full rule library round trip")
    }
}
