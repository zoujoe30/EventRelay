import Foundation

extension Smoke {
    static func connectors(_ root: URL) async throws {
        let credentials = root.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: credentials, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: credentials.appendingPathComponent("auth.json"))
        try Data("global-private".utf8).write(to: credentials.appendingPathComponent("AGENTS.md"))
        let fake = root.appendingPathComponent("fake-cli")
        let file = #"""
            #!/bin/sh
            set -eu
            out=""
            saw=0
            while [ $# -gt 0 ]; do
              if [ "$1" = "--output-last-message" ]; then shift; out="$1"; fi
              if [ "$1" = "read-only" ];then saw=1; fi
              if [ "$1" = "--patch" ]; then
                shift
                grep -F -q "provider: deepseek-account" "$1"
                grep -F -q "model: deepseek-flash" "$1"
                grep -F -q "id: agent-instructions" "$1"
              fi
              shift
            done
            test "$saw" = "1"
            test -z "$TEST_HUB_SENTINEL"
            if [ -n "$out" ]; then
              test "$CODEX_HOME" = "$HOME/.codex"
              test -L "$CODEX_HOME/auth.json"
              test ! -e "$CODEX_HOME/AGENTS.md"
            fi
            value="$(cat)"
            if [ "$value" = "delay" ]; then exec /bin/sleep 8; fi
            if [ -n "$out" ]; then printf '%s' "$value" > "$out";else printf '%s' "$value";fi
            """#.replacingOccurrences(of: "$TEST_HUB_SENTINEL", with: "$" + "{TEST_HUB_SENTINEL:-}")
        try file.write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o700)
        setenv("TEST_HUB_SENTINEL", "never_pass", 1)
        for kind: Destination in [.codex, .harness] {
            let runner = LocalAgent(target: kind, binary: fake, userHome: root)
            let text = "不插值 $HOME 'x' && 符号\n第二行"
            let reply = await runner.run(text: text)
            try check(reply == .done(text), "\(kind) exact stdin, read-only, clean environment")
            if let real = LocalAgent.locate(kind) {
                let outcome = await real.run(text: "", probe: true, timeout: 12)
                if case .done = outcome {
                    try check(true, "installed \(kind) CLI help probe")
                } else {
                    print("NOTE \(kind) not compatible, functionality unavailable")
                }
            }
        }
        let slow = await LocalAgent(target: .harness, binary: fake, userHome: root).run(
            text: "delay", timeout: 0.3)
        guard case .uncertain = slow else { throw Issue.message("timeout handling") }
        try check(true, "timeout no automatic retry")
        try check(
            try Data(contentsOf: credentials.appendingPathComponent("auth.json")) == Data("fixture".utf8),
            "login reference unchanged and isolated from private instructions")
        let j = try Journal(at: root)
        let e = try j.ingest(
            Signal(kind: .webhook, key: "mock", title: "样例", detail: "无人消息"), settings: Settings())!
        try await outbox(root, event: e)
        let key = "fixture_test_key_0123456789"
        let req = try Remote.agent("中文", key: key, model: "deepseek-flash")
        try check(
            req.url?.host == "api.deepseek.com" && req.url?.path == "/chat/completions"
                && req.value(forHTTPHeaderField: "Authorization") == "Bearer " + key, "DeepSeek official route")
        try check(!String(decoding: req.httpBody!, as: UTF8.self).contains(key), "key not in body")
        let result = Remote.parse(
            status: 200, data: Data(#"{"choices":[{"message":{"content":"回复"}}]}"#.utf8), agent: true,
            channel: .webhook)
        try check(result == .done("回复"), "DeepSeek reply")
        for bad in [
            "http://example.com/hook", "https://token@bad.test/webhook", "file:///tmp/hub",
            "http://127.0.0.1.evil.test:80/x",
        ] {
            try rejects("reject unsafe endpoint") { _ = try Remote.endpoint(bad, channel: .webhook) }
        }
        for (channel, value) in [
            (Channel.webhook, "https://example.org/send"),
            (.feishu, "https://open.feishu.cn/open-apis/bot/v2/hook/fixture"),
            (.ding, "https://oapi.dingtalk.com/robot/send?access_token=fixture"),
        ] {
            let r = try Remote.notification(e, to: value, channel: channel)
            try check(
                r.value(forHTTPHeaderField: "Idempotency-Key") == e.id.uuidString && r.httpMethod == "POST",
                "\(channel) request")
            if channel != .webhook {
                guard
                    case .failed = Remote.parse(
                        status: 200, data: Data(#"{"code":44,"errcode":44}"#.utf8), agent: false,
                        channel: channel)
                else { throw Issue.message("ignored bot failure") }
                try check(true, "detect \(channel) failure despite HTTP 200")
            }
        }
    }
}
extension Smoke {
    @MainActor static func testVault(_ root: URL) throws {
        let journal = try Journal(at: root.appendingPathComponent("keychain"))
        let hub = try Hub(journal: journal, isolated: true)
        let a = try Vault.random()
        let b = try Vault.random()
        try hub.manageSecret(.deepSeek, secret: a, model: "deepseek-flash", channel: .webhook)
        let first = hub.settings.apiID
        defer { try? Vault.remove(first) }
        try check(try Vault.read(first) == a, "temporary Keychain item round trip")
        try hub.manageSecret(.deepSeek, secret: b, model: "deepseek-flash", channel: .webhook)
        let second = hub.settings.apiID
        defer { try? Vault.remove(second) }
        try check(try Vault.read(second) == b && second != first, "temporary Keychain replacement")
        try rejects("first generated item no longer readable") { _ = try Vault.read(first) }
        let data = try JSONEncoder().encode(journal.settings())
        let text = String(decoding: data, as: UTF8.self)
        try check(!text.contains(a) && !text.contains(b), "no synthetic key in settings")
        try hub.manageSecret(.deepSeek, secret: "", model: "", channel: .webhook, remove: true)
        try check(hub.settings.apiID.isEmpty, "test connection cleared")
        try rejects("second generated item removed") { _ = try Vault.read(second) }
    }
}
