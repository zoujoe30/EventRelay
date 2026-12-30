import Foundation

enum RunResult: Equatable {
    case done(String)
    case failed(String)
    case uncertain(String)
}

struct LocalAgent {
    let target: Destination
    let binary: URL
    var userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    var isCodex: Bool { target == .codex }
    // Invalidate saved dispatch consent when a different CLI is selected or the
    // install has changed. This is a change detector, not a publisher signature.
    var installationID: String {
        let resolved = binary.resolvingSymlinksInPath()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
            let inode = attrs[.systemFileNumber] as? NSNumber,
            let updated = attrs[.modificationDate] as? Date,
            let size = attrs[.size] as? NSNumber
        else { return "" }
        return "\(resolved.path)\n\(inode)\n\(updated.timeIntervalSince1970)\n\(size)".sha256
    }
    static func locate(_ target: Destination) -> LocalAgent? {
        let apps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let files: [String]
        switch target {
        case .codex:
            files =
                ["/Applications", apps].flatMap { root in
                    [
                        root + "/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                        root + "/Codex.app/Contents/Resources/codex",
                    ]
                } + ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", home + "/.local/bin/codex"]
        case .harness:
            files =
                ["/Applications", apps].map {
                    $0 + "/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"
                } + ["/opt/homebrew/bin/dsh", "/usr/local/bin/dsh", home + "/.local/bin/dsh"]
        default: return nil
        }
        guard let file = files.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        return LocalAgent(target: target, binary: URL(fileURLWithPath: file))
    }
    // The stock headless profile does not select the desktop login. Restore it
    // for this invocation only. Avoid loading instructions, skills and tool
    // plugins for a short text task. Never modify a user's installed profile.
    static let harnessPatch: String = {
        let off = [
            "agent-instructions", "skill-filesystem", "session-title-llm", "llm-retry",
            "tool-bash", "tool-web", "tool-agent-team", "tool-fs", "tool-fs-search",
            "tool-skill", "tool-subagent", "tool-subagent-control", "tool-subagent-fork",
            "tool-plugin-manager", "tool-workflow", "tool-jobs", "tool-working-directory",
        ]
        let on = ["credentials", "authorization", "deepseek-account"]
        return
            (off.map { "- id: " + $0 + "\n  disabled: true" } + on.map { "- id: " + $0 + "\n  disabled: false" })
            .joined(separator: "\n")
            + "\n- id: agent-default-model\n  config:\n    provider: deepseek-account\n    model: deepseek-flash\n"
    }()
    func options(result: URL) -> [String] {
        if isCodex {
            return [
                "exec", "--sandbox", "read-only", "--ephemeral", "--skip-git-repo-check",
                "--ignore-user-config",
                "--no-read-memories", "--no-subagents", "--disable", "apps", "--disable", "browser_use",
                "--disable", "memories", "--disable", "plugins", "--disable", "computer_use",
                "--disable", "shell_tool", "--disable", "unified_exec", "--disable", "image_generation",
                "--web-search", "disabled", "--color", "never", "--output-last-message", result.path, "-",
            ]
        }
        return [
            "--profile", "headless", "--patch",
            result.deletingLastPathComponent().appendingPathComponent("text.yml").path, "--permission-mode",
            "read-only", "--approval-policy", "ask", "-",
        ]
    }
    // No shells, no prompt interpolation, no inherited keys or parent thread IDs.
    // The CLI may still use its own signed-in account and user profile.
    func run(text: String, probe: Bool = false, timeout: TimeInterval = 120) async -> RunResult {
        await Task.detached(priority: .userInitiated) {
            runBlocking(text: text, probe: probe, timeout: timeout)
        }.value
    }
    private func runBlocking(text: String, probe: Bool, timeout: TimeInterval) -> RunResult {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("hub-cli-\(UUID())", isDirectory: true)
        let wd = tmp.appendingPathComponent("work", isDirectory: true)
        let answer = tmp.appendingPathComponent("answer.txt")
        let output = tmp.appendingPathComponent("out.log")
        let errors = tmp.appendingPathComponent("errors.log")
        do {
            try fm.createDirectory(
                at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: tmp) }
            try fm.createDirectory(at: wd, withIntermediateDirectories: false)
            for url in [output, errors] {
                guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
                else { return .failed("无法创建私有临时文件。") }
            }
            let proc = Process()
            let pipe = Pipe()
            let stdout = try FileHandle(forWritingTo: output)
            let stderr = try FileHandle(forWritingTo: errors)
            defer {
                try? stdout.close()
                try? stderr.close()
            }
            proc.executableURL = binary
            proc.currentDirectoryURL = wd
            if !isCodex {
                try Self.harnessPatch.write(
                    to: tmp.appendingPathComponent("text.yml"), atomically: true, encoding: .utf8)
            }
            let args =
                probe
                ? (isCodex
                    ? ["exec", "--help"]
                    : [
                        "--profile", "headless", "--patch", tmp.appendingPathComponent("text.yml").path,
                        "--help",
                    ]) : options(result: answer)
            proc.arguments = args
            proc.environment = [
                "HOME": userHome.path, "USER": NSUserName(), "LOGNAME": NSUserName(),
                "TMPDIR": fm.temporaryDirectory.path, "LANG": "en_US.UTF-8", "TERM": "dumb", "NO_COLOR": "1",
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
            ]
            // A CLI may inject global instructions into an otherwise empty project.
            // Only the CLI opens its login file. No credential copy is made.
            if isCodex {
                let privateHome = tmp.appendingPathComponent("home", isDirectory: true)
                let config = privateHome.appendingPathComponent(".codex", isDirectory: true)
                try fm.createDirectory(
                    at: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let login = userHome.appendingPathComponent(".codex/auth.json")
                if !probe, fm.fileExists(atPath: login.path) {
                    try fm.createSymbolicLink(
                        at: config.appendingPathComponent("auth.json"), withDestinationURL: login)
                }
                proc.environment?["HOME"] = privateHome.path
                proc.environment?["CODEX_HOME"] = config.path
            }
            proc.standardInput = pipe
            proc.standardOutput = stdout
            proc.standardError = stderr
            let done = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in done.signal() }
            try proc.run()
            if !probe {
                // Feeding stdin off-thread keeps the timeout effective even
                // when a broken CLI never reads a multibyte prompt.
                DispatchQueue.global(qos: .userInitiated).async {
                    try? pipe.fileHandleForWriting.write(contentsOf: Data((text + "\n").utf8))
                    try? pipe.fileHandleForWriting.close()
                }
            } else {
                try? pipe.fileHandleForWriting.close()
            }
            let limit = ProcessInfo.processInfo.systemUptime + timeout
            while done.wait(timeout: .now() + 0.25) == .timedOut {
                let large = [output, errors, answer].contains { url in
                    ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 4_000_000
                }
                if large || ProcessInfo.processInfo.systemUptime >= limit {
                    if proc.isRunning { proc.terminate() }
                    if done.wait(timeout: .now() + 2) == .timedOut, proc.isRunning {
                        kill(proc.processIdentifier, SIGKILL)
                        proc.waitUntilExit()
                    }
                    return .uncertain("CLI 超时或输出过大，已停止等待。请核对原工具，无自动重试。")
                }
            }
            func read(_ url: URL) -> String {
                guard let h = try? FileHandle(forReadingFrom: url) else { return "" }
                defer { try? h.close() }
                guard let d = try? h.read(upToCount: 262144) else { return "" }
                return String(decoding: d, as: UTF8.self).clean
            }
            let diagnostic = read(errors).lowercased()
            if proc.terminationStatus != 0 {
                if !isCodex
                    && (diagnostic.contains("no api key") || diagnostic.contains("not signed in")
                        || diagnostic.contains("notsignedin") || diagnostic.contains("sign in")
                        || diagnostic.contains("no deepseek") || diagnostic.contains("login"))
                {
                    return .failed(
                        "Harness 未取得 DeepSeek 账号授权。请在 DeepSeek Harness 登录 DeepSeek 账号，或选择 DeepSeek API。")
                }
                if diagnostic.contains("auth") || diagnostic.contains("login") || diagnostic.contains("sign in")
                    || diagnostic.contains("401")
                {
                    return .failed("请先在 \(target.name) 登录，或检查账号授权。")
                }
                if diagnostic.contains("unexpected argument") || diagnostic.contains("unknown option") {
                    return .failed("CLI 版本不兼容，请在连接器中检测本机接口。")
                }
                if diagnostic.contains("quota") || diagnostic.contains("balance") || diagnostic.contains("429")
                {
                    return .failed("用量或速率受限，请检查原工具的账户。")
                }
                return .failed("\(target.name) 退出码 \(proc.terminationStatus)。请在原工具检查登录、只读模式和网络。")
            }
            let out = read(probe || !isCodex ? output : answer)
            if probe {
                let flags =
                    isCodex
                    ? [
                        "--sandbox", "--ephemeral", "--ignore-user-config", "--output-last-message",
                        "--no-subagents", "--no-read-memories", "--web-search",
                    ] : ["--permission-mode", "--approval-policy", "stdin"]
                return flags.allSatisfy { out.contains($0) }
                    ? .done("命令行兼容，未调用模型，未验证登录或额度。") : .failed("该版本缺少所需的只读命令参数。")
            }
            guard !out.isEmpty else { return .uncertain("原工具已退出，没有取得回复，请先核实。") }
            return .done(String(out.prefix(16000)))
        } catch { return .failed("无法启动 \(target.name)，请核对安装路径和执行权限。") }
    }
}

enum Runner {
    static func run(_ e: Entry, _ s: Settings) async -> RunResult {
        guard e.profile == s.profile(e.target) else { return .failed("目标连接已更换，未发送。请使用当前配置重新创建任务。") }
        switch e.target {
        case .inbox: return .done("已在本机记录。")
        case .codex, .harness:
            guard let runner = LocalAgent.locate(e.target) else { return .failed("找不到 \(e.target.name) 命令行。") }
            guard !runner.installationID.isEmpty, e.profile == e.target.rawValue + "." + runner.installationID
            else { return .failed("CLI 路径或版本有变，请重新审阅任务。") }
            return await runner.run(text: e.prompt)
        case .deepSeek, .outbound:
            do {
                let value = try Vault.read(e.target == .deepSeek ? s.apiID : s.channelID)
                let request =
                    try e.target == .deepSeek
                    ? Remote.agent(e.prompt, key: value, model: s.model)
                    : Remote.notification(e, to: value, channel: s.channel)
                return await Remote.send(request, agent: e.target == .deepSeek, channel: s.channel)
            } catch { return .failed((error as? Issue)?.localizedDescription ?? "连接参数有误。") }
        }
    }
}
