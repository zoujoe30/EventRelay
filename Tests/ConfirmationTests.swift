import Foundation

extension Smoke {
    @MainActor static func confirmationTests(_ root: URL) async throws {
        let directory = root.appendingPathComponent("confirmation")
        let journal = try Journal(at: directory)
        let hub = try Hub(journal: journal, isolated: true)
        hub.start()
        let token = try Vault.random()
        let server = WebReceiver()
        defer {
            server.stop()
            hub.stop()
        }
        var modelCalls = 0
        hub.executor = { _, _ in
            modelCalls += 1
            return .done("unexpected")
        }
        var s = Settings()
        s.rules = [Rule(name: "普通入站", kind: .webhook, target: .inbox, ask: false)]
        s.listen = true
        s.incomingGeneration = "test-generation"
        try hub.save(s)
        var localDecision: Bool?
        server.onEvent = { input in
            input.respond(journal: journal, settings: hub.settings) { entry in
                try? hub.reload()
                if let allow = localDecision, entry.kind == .confirmation {
                    hub.decision(entry, allow)
                }
            }
        }
        try server.start(port: 0, token: token)
        let url = "http://127.0.0.1:\(server.boundPort)/v1/"
        let id = UUID()
        func web(_ path: String, _ details: [String: String]? = nil, nonce: UUID? = nil) async throws -> (
            Int, [String: String]
        ) {
            var req = URLRequest(url: URL(string: url + path)!)
            req.timeoutInterval = 4
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let nonce { req.setValue(nonce.uuidString, forHTTPHeaderField: "X-Request-Id") }
            if let details {
                req.httpMethod = "POST"
                req.httpBody = try JSONSerialization.data(withJSONObject: details)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, res) = try await URLSession.shared.data(for: req)
            return (
                (res as! HTTPURLResponse).statusCode,
                try JSONDecoder().decode([String: String].self, from: data)
            )
        }
        let body = ["id": id.uuidString, "title": "继续演示", "detail": "仅显示示例文字"]
        let disabled = try await web("confirmations", body)
        try check(disabled.0 == 403 && hub.awaiting.isEmpty, "confirmation endpoint is separately opt-in")
        s.confirmations = true
        try hub.save(s)
        var forged = body
        forged["decision"] = "allow"
        let blocked = try await web("confirmations", forged)
        try check(blocked.0 == 422, "requester cannot supply decision")
        let first = try await web("confirmations", body)
        let pending = try singlePrompt(hub.awaiting)
        let receipt = pending.id.uuidString
        let path = "confirmations/" + receipt
        try check(
            first.0 == 202 && first.1["id"] == receipt && pending.kind == .confirmation
                && pending.stage == .waiting, "ordinary event rule cannot approve confirmation")
        try rejects("inbox completion is not a personal decision") {
            _ = try journal.transition(pending, to: .completed, "bad")
        }
        let repeatAnswer = try await web("confirmations", body)
        try check(repeatAnswer.0 == 409 && hub.awaiting.count == 1, "duplicate confirmation not reissued")
        let wrong = try await web(path, nonce: UUID())
        let ordinary = try await web("events/" + receipt)
        let grant = try await web(path + "/approve", body)
        try check(
            wrong.0 == 404 && ordinary.0 == 404 && grant.0 == 404,
            "no cross-route or mismatched confirmation access")
        let before = try await web(path, nonce: id)
        try check(before.1["status"] == "waiting", "request never implies consent")
        hub.decision(pending, true)
        let after = try await web(path, nonce: id)
        try check(
            after.1 == ["status": "confirmed", "kind": "confirmation", "id": receipt] && modelCalls == 0,
            "explicit choice only, no action or content in receipt")
        hub.decision(pending, false)
        try check(
            hub.error != nil && (try journal.entry(pending.id))?.stage == .confirmed,
            "cannot replace a terminal choice")
        hub.error = nil
        let more = ["id": UUID().uuidString, "title": "另一项", "detail": "仍需人工确认"]
        _ = try await web("confirmations", more)
        let old = try singlePrompt(hub.awaiting)
        s.incomingGeneration = "rotated"
        try hub.save(s)
        let rotated = try await web(path, nonce: id)
        try check(
            rotated.0 == 404 && (try journal.entry(old.id))?.stage == .expired,
            "rotating token invalidates pending and isolates receipts")
        let signal = Signal(kind: .confirmation, key: UUID().uuidString, title: "过期", detail: "示例")
        let stale = try journal.ingest(signal, settings: s, now: Date().addingTimeInterval(-181), ttl: 180)!
        try rejects("no late workflow consent") {
            _ = try journal.transition(stale, to: .confirmed, "too late")
        }
        _ = try journal.expire()
        for _ in 0..<3 {
            var q = more
            q["id"] = UUID().uuidString
            _ = try await web("confirmations", q)
        }
        let overflow = try await web(
            "confirmations", ["id": UUID().uuidString, "title": "新请求", "detail": "第四项"])
        try check(overflow.0 == 503 && hub.awaiting.count == 3, "at most three outstanding workflow prompts")
        hub.togglePaused()
        try check(hub.awaiting.isEmpty, "pause releases all unconfirmed workflows")
        hub.togglePaused()
        for allow in [true, false] {
            localDecision = allow
            let result = try await sdk(
                port: server.boundPort, token: token, args: ["confirm", "本机测试", "只输出本次结果"])
            try check(
                result["confirmed"] == String(allow) && modelCalls == 0,
                "Python caller waits for local decision \(allow)")
        }
    }
    static func singlePrompt(_ entries: [Entry]) throws -> Entry {
        guard entries.count == 1, let e = entries.first else {
            throw Issue.message("expected one active prompt")
        }
        return e
    }
}
