import Foundation

extension Smoke {
    static func hookInput(_ command: String) -> Data {
        let e: [String: Any] = [
            "hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": command],
            "session_id": UUID().uuidString, "turn_id": UUID().uuidString, "cwd": "/tmp/work",
        ]
        return try! JSONSerialization.data(withJSONObject: e)
    }
    static func hooks(_ root: URL) throws {
        let installer = HookInstaller(home: root)
        try check(installer.state() == .absent, "no legacy hook")
        try installer.set(true)
        try check(installer.state() == .existing, "install without trust changes")
        try rejects("do not duplicate registration") { try installer.set(true) }
        try installer.set(false)
        try check(installer.state() == .absent, "remove only own handler")
        let old = Data(
            #"{"hooks":{"PermissionRequest":[{"matcher":"Bash","hooks":[{"type":"command","command":"other"}]}]}}"#
                .utf8)
        try old.write(to: installer.file)
        try check(installer.state() == .conflict, "existing hook protected")
        try rejects("block conflicting hook") { try installer.set(true) }
        try check(try Data(contentsOf: installer.file) == old, "preserve user hooks")
        try check(Permission.parse(hookInput("/bin/date -u")) != nil, "known literal hook command")
        for bad in [
            "cat ~/.env", "/bin/date -u\n", "/bin/ls; echo x", "/bin/ls $(pbpaste)", "/bin/ls /", "open file",
            "curl URL", "echo ok", "/bin/date \u{202E}-u",
        ] {
            try check(Permission.parse(hookInput(bad)) == nil, "unsupported command stays native")
        }
        try check(Permission.answer("ask") == "{}", "unclear answer returns control to Codex")
    }
    @MainActor static func socketChecks() async throws {
        try check(
            LocalIPC.canonical("/var") == LocalIPC.canonical("/private/var")
                && LocalIPC.canonical("/var") != nil, "consistent socket namespace for macOS directory aliases")
        let server = HookServer()
        try server.start()
        defer { server.stop() }
        for word in ["allow", "deny", "default"] {
            server.acceptTicket = { req in req.finish(word) }
            let data = hookInput("/bin/date -u")
            let child = Process()
            let input = Pipe()
            let out = Pipe()
            child.executableURL = Bundle.main.executableURL
            child.arguments = ["--codex-hook"]
            child.standardInput = input
            child.standardOutput = out
            try child.run()
            input.fileHandleForWriting.write(data)
            try input.fileHandleForWriting.close()
            for _ in 0..<70 where child.isRunning { try await Task.sleep(nanoseconds: 50_000_000) }
            if child.isRunning { child.terminate() }
            let answer = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).clean
            try check(
                word == "default" ? answer == "{}" : answer.contains("\"\(word)\""),
                "local authenticated socket \(word)")
        }
    }
}
