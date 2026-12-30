import AppKit
import SwiftUI

extension Smoke {
    @MainActor static func application(_ root: URL) async throws {
        try settingHelp()
        let dest = root.appendingPathComponent("isolated")
        let j = try Journal(at: dest)
        let h = try Hub(
            journal: j, isolated: true, compatibility: Compatibility(support: dest),
            installer: HookInstaller(home: dest))
        h.start()
        defer { h.stop() }
        var executions = 0
        h.executor = { e, s in
            executions += 1
            return .done("测试结果 · " + e.title)
        }
        h.demo()
        try check(h.awaiting.count == 1, "in-app demo queues one item")
        let demo = h.awaiting[0]
        h.decision(demo, true)
        try check(h.items[0].stage == .completed && executions == 0, "demo never starts an agent")
        h.decision(demo, true)
        try check(h.error != nil && h.items[0].stage == .completed, "repeat click rejected")
        h.panel = nil
        h.error = nil
        let condition = Rule(name: "处理 PDF", kind: .file, contains: ".pdf", target: .codex, task: "按名称归档")
        let fallback = Rule(name: "其他", kind: .file, target: .harness, task: "摘要")
        h.change { $0.rules = [condition, fallback] }
        h.accept(Signal(kind: .file, key: "1", title: "文件.PDF", detail: "只读"))
        let e = h.awaiting[0]
        try check(e.target == .codex && e.ruleName == condition.name, "first matching rule wins")
        h.decision(e, true)
        for _ in 0..<12 where h.items[0].stage == .running { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(
            executions == 1 && h.items[0].stage == .completed && h.items[0].result.hasPrefix("测试结果"),
            "approved request to connector to result")
        h.accept(Signal(kind: .file, key: "1", title: "文件.PDF", detail: "只读"))
        try check(h.items.count == 2 && executions == 1, "no replay")
        h.accept(Signal(kind: .file, key: "2", title: "文件.md", detail: "只读"))
        try check(h.awaiting[0].target == .harness, "fallback routes to Harness")
        h.decision(h.awaiting[0], false)
        try check(executions == 1 && h.items[0].stage == .denied, "reject never runs")
        h.togglePaused()
        h.accept(Signal(kind: .file, key: "3", title: "file", detail: ""))
        try check(h.items.count == 3, "paused skips intake")
        h.togglePaused()
        h.executor = { _, _ in
            executions += 1
            return .failed("模拟连接失败")
        }
        h.accept(Signal(kind: .file, key: "4", title: "file", detail: ""))
        h.decision(h.awaiting[0], true)
        for _ in 0..<12 where h.items[0].stage == .running { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(executions == 2 && h.items[0].stage == .failed, "action failure visible")
        h.retry(h.items[0])
        try check(executions == 2 && h.awaiting.count == 1, "retry asks before dispatch")
        h.decision(h.awaiting[0], false)
        var s = h.settings
        s.rules = [Rule(name: "事件", kind: .webhook, target: .deepSeek, task: "摘要", ask: false)]
        try h.save(s)
        h.accept(Signal(kind: .webhook, key: "api", title: "第三方", detail: ""))
        try check(h.awaiting.first?.target == .deepSeek, "DeepSeek API requires confirmation on external input")
        h.change { $0.apiID = "test changed" }
        h.decision(h.awaiting[0], true)
        try check(h.error != nil && executions == 2, "rotated target cannot receive a stale request")
        h.error = nil
        let oldRequest = h.awaiting[0]
        h.review(oldRequest)
        try check(
            h.awaiting[0].revision == oldRequest.revision + 1 && h.awaiting[0].expires == oldRequest.expires
                && executions == 2, "review changed target without dispatch or expiry extension")
        try rejects("old decision cannot follow changed connection") {
            _ = try j.transition(oldRequest, to: .queued, "unsafe")
        }
        h.decision(h.awaiting[0], false)
        h.clear()
        try check(h.items.isEmpty, "cleanup of final states")
        var auto = Settings(
            rules: [Rule(name: "自动摘要", kind: .file, target: .deepSeek, task: "摘要", ask: false)],
            folder: "folder-A", apiID: "first")
        auto.rules[0].automaticProfile = auto.profile(.deepSeek)
        try h.save(auto)
        try check(h.settings.rules[0].requiresDecision, "new directory clears automatic consent")
        try h.save(auto)
        try check(
            !h.settings.rules[0].requiresDecision,
            "explicit matching consent permits low-risk automatic handling")
        h.change { $0.apiID = "second" }
        try check(
            h.settings.rules[0].requiresDecision && h.settings.rules[0].automaticProfile == nil,
            "rotating API key resets automatic consent")
        var fresh = Settings()
        fresh.rules = []
        try h.save(fresh)
        let information = BossRow("甲，示例 | 经理", "岗位，方便面试吗，09:20，1条消息未读")!
        h.accept(Signal(kind: .boss, key: information.fingerprint, title: "BOSS 来信", detail: "事件信号"))
        let source = h.items[0]
        let row = InboxPreview(row: information, contact: "示例职位", body: "方便面试吗")
        let exact = try InboxPreview.matching([row], in: j, event: source)
        try check(exact.body == "方便面试吗", "voluntary BOSS preview matches exact original")
        try rejects("duplicate visible recipients") {
            _ = try InboxPreview.matching([row, row], in: j, event: source)
        }
        let newer = InboxPreview(
            row: BossRow("甲，示例 | 经理", "岗位，新消息，09:21，2条消息未读")!, contact: "示例职位", body: "新消息")
        try rejects("new message must not replace original") {
            _ = try InboxPreview.matching([newer], in: j, event: source)
        }
        let draft = try j.follow(
            source, title: source.title, detail: "测试内容", task: "起草，不发送", target: .harness, settings: fresh)
        try check(draft.stage == .waiting && draft.parent == source.id, "follow-up requires separate approval")
        try check(try j.entry(source.id) == source, "original unchanged after follow-up")
        try rejects("no recursive forwarding") {
            _ = try j.follow(draft, title: "x", detail: "y", task: "z", target: .codex, settings: fresh)
        }
        try j.transition(draft, to: .denied, "no")
        if let dir = ProcessInfo.processInfo.environment["HUB_PREVIEW_DIR"] {
            try await renderViews(root, URL(fileURLWithPath: dir))
        }
    }

    static func settingHelp() throws {
        let topics = SettingHelp.allCases
        try check(
            topics.map(\.rawValue) == [Page.rules.label, "登录后启动", "待确认时通知我", "Mac 唤醒"],
            "settings help topics match their controls")
        try check(
            Set(topics.map(\.detail)).count == topics.count && topics.allSatisfy { !$0.detail.isEmpty },
            "each help topic has a distinct explanation")
        let size = CGSize(width: 610, height: 240)
        for y in [0, 110, 220] {
            let icon = CGRect(x: 145, y: y, width: 26, height: 20)
            let p = HelpPlacement(nextTo: icon, in: size)
            let card = CGRect(
                x: p.center.x - HelpPlacement.width / 2, y: p.center.y - HelpPlacement.verticalInset,
                width: HelpPlacement.width,
                height: HelpPlacement.verticalInset * 2)
            try check(
                CGRect(origin: .zero, size: size).contains(card) && card.minX > icon.maxX
                    && card.maxX < size.width - 85
                    && p.center.y + p.tipOffset == icon.midY,
                "compact settings at y=\(y) keep help clear of the icon and switch")
        }
    }

    @MainActor static func renderViews(_ root: URL, _ dir: URL) async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let j = try Journal(at: root.appendingPathComponent("ui"))
        let h = try Hub(journal: j, isolated: true)
        h.start()
        defer { h.stop() }
        try await render(Dashboard(hub: h), name: "onboarding", width: 662, height: 339, dir: dir)
        let gallery = [
            AppID.finder, AppID.calendar, AppID.mail, AppID.codex, "com.apple.Notes", "com.apple.Preview",
        ]
        .map { AppCatalog.shared.get($0) }
        try await render(
            AppPicker(examples: gallery).environmentObject(h), name: "picker", width: 486, height: 506, dir: dir
        )
        try await render(
            AddSource(app: AppCatalog.shared.get(AppID.mail), known: ChannelState(), back: {})
                .frame(width: 438, height: 334).shell().environmentObject(h), name: "add", width: 486,
            height: 382, dir: dir)
        let plan = try AppPlan.read(URL(fileURLWithPath: "Examples/mail.eventhub"))
        try await render(
            PlanReview(plan: plan).environmentObject(h), name: "plan", width: 510, height: 524, dir: dir)
        var two = Settings()
        two.setNotices(true, for: AppID.mail)
        two.setMoment(.launch, for: "com.apple.Notes", enabled: true)
        two.setMoment(.quit, for: "com.apple.Notes", enabled: true)
        try h.save(two)
        try await render(Dashboard(hub: h), name: "two", width: 662, height: 339, dir: dir)
        h.go(.app, app: AppID.mail)
        try await render(Dashboard(hub: h), name: "mail", width: 662, height: 460, dir: dir)
        h.go(.home)
        var settings = Settings(
            rules: [Rule.templates[0], Rule.templates[1], Rule.templates[2]], folder: "示例目录",
            notices: ["com.apple.mail"], wake: true, showGuide: false)
        settings.setMoment(.launch, for: "com.apple.Notes", enabled: true)
        settings.setNotices(true, for: "com.apple.Notes")
        settings.setMoment(.quit, for: "com.apple.Notes", enabled: true)
        settings.setPaused(true, for: "com.apple.Notes")
        settings.calendar = true
        try h.save(settings)
        try await render(Dashboard(hub: h), name: "sources", width: 662, height: 510, dir: dir)
        let time = Date()
        _ = try j.ingest(
            Signal(kind: .app, key: "app", title: "打开 · 备忘录", detail: "com.apple.Notes"), settings: settings,
            now: time.addingTimeInterval(-2700))
        let record = try j.ingest(
            Signal(kind: .friday, key: "fr", title: "Codex 请求终端权限", detail: "演示样例，请在原会话核对。"),
            settings: settings, now: time.addingTimeInterval(-2400))!
        try j.transition(record, to: .confirmed, "原通道已记录决定。", now: time.addingTimeInterval(-2380))
        _ = try j.ingest(
            Signal(kind: .wake, key: "wake", title: "Mac 已从睡眠中唤醒", detail: "系统事件"), settings: settings,
            now: time.addingTimeInterval(-1300))
        _ = try j.ingest(
            Signal(kind: .boss, key: "boss", title: "BOSS 收到新来信", detail: "仅提示，不包含会话内容。"), settings: settings,
            now: time.addingTimeInterval(-900))
        _ = try j.ingest(
            Signal(kind: .notification, key: "mail", title: "应用收到新通知", detail: "com.apple.mail"),
            settings: settings, now: time.addingTimeInterval(-700))
        let pdf = try j.ingest(
            Signal(kind: .file, key: "pdf", title: "面试安排.pdf", detail: "监听目录出现新文件，仅提供文件名。"), settings: settings,
            now: time.addingTimeInterval(-300))!
        try h.reload()
        for p in Page.allCases {
            h.go(p, app: p == .app ? AppID.finder : nil)
            try await render(Dashboard(hub: h), name: p.rawValue, width: 662, height: 594, dir: dir)
        }
        h.go(.home)
        try await render(Dashboard(hub: h), name: "compact", width: 610, height: 315, dir: dir)
        try await render(
            Dashboard(hub: h).environment(\.colorScheme, .dark), name: "dark", width: 662, height: 594,
            dir: dir)
        try await render(
            EventDetail(id: pdf.id).environmentObject(h), name: "request", width: 603, height: 524, dir: dir)
        try await render(
            RuleEditor(rule: Rule.templates[0]).environmentObject(h), name: "editor", width: 553, height: 594,
            dir: dir)
        try await render(Templates().environmentObject(h), name: "templates", width: 553, height: 560, dir: dir)
        try await render(
            ReceiverEditor(settings: h.settings).environmentObject(h), name: "webhook", width: 583, height: 475,
            dir: dir)
        try await render(
            CredentialEditor(target: .deepSeek, settings: h.settings).environmentObject(h), name: "deepseek",
            width: 538, height: 330, dir: dir)
        try await render(
            FollowEditor(parent: pdf).environmentObject(h), name: "follow", width: 573, height: 545, dir: dir)
        var enabled = settings
        enabled.listen = true
        enabled.confirmations = true
        enabled.incomingGeneration = "fixture"
        try h.save(enabled)
        let request = try j.ingest(
            Signal(kind: .confirmation, key: UUID().uuidString, title: "是否继续示例构建？", detail: "仅生成一份本地预览。"),
            settings: enabled, ttl: 180)!
        try h.reload()
        try await render(
            ReceiverEditor(settings: enabled).environmentObject(h), name: "receiver", width: 583, height: 590,
            dir: dir)
        try await render(
            EventDetail(id: request.id).environmentObject(h), name: "manual", width: 603, height: 524, dir: dir)
        try check(
            true, "render home, source list, picker, detail, history, small windows, dark mode and sheets")
    }
    @MainActor static func render<T: View>(_ view: T, name: String, width: Int, height: Int, dir: URL)
        async throws
    {
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let host = NSHostingView(
            rootView: view.frame(width: CGFloat(width), height: CGFloat(height)).background(Ink.base))
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(nanoseconds: 70_000_000)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: rect) else {
            throw Issue.message("no bitmap")
        }
        host.cacheDisplay(in: rect, to: image)
        try image.representation(using: .png, properties: [:])!.write(
            to: dir.appendingPathComponent(name + ".png"))
        window.close()
    }
}
