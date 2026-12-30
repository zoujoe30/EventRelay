import AppKit
import Foundation
import SQLite3

extension Smoke {
    @MainActor static func appSources(_ root: URL) throws {
        let mail = AppID.mail
        let notes = "com.apple.Notes"
        let dir = root.appendingPathComponent("app-sources")
        let j = try Journal(at: dir)
        let legacyJSON = """
            {"rules":[],"paused":false,"observeLegacy":true,"standaloneBoss":false,"folder":"",
            "apps":["com.apple.mail","com.apple.Notes"],"notices":["com.apple.mail"],"wake":false,
            "calendar":false,"calendarTitle":false,"port":47831,"listen":false,"incomingGeneration":"",
            "model":"deepseek-flash","apiID":"","channel":"webhook","channelID":"","channelHost":"",
            "historyDays":7,"notify":false,"showGuide":false}
            """
        var s = try JSONDecoder().decode(Settings.self, from: Data(legacyJSON.utf8))
        try check(
            s.captures(.launch, for: mail) && s.captures(.quit, for: mail) && s.syncFriday && s.syncBoss,
            "v0.1 settings retain both moments and legacy switches")
        try check(
            s.appSources(boss: false, friday: false, ownHook: false) == [mail, notes],
            "one app for multiple legacy subscriptions")
        s.setNotices(true, for: AppID.boss)
        s.setMoment(.quit, for: AppID.codex, enabled: true)
        let grouped = s.appSources(boss: true, friday: true, ownHook: true)
        try check(Set(grouped).count == 4 && grouped.count == 4, "special channels share the same app rows")
        try check(!s.captures(.launch, for: AppID.codex) && s.captures(.quit, for: AppID.codex), "quit alone")
        s.setMoment(.quit, for: mail, enabled: false)
        try check(
            s.captures(.launch, for: mail) && !s.captures(.quit, for: mail)
                && s.captures(.quit, for: notes), "turning off quit affects one app only")
        s.setMoment(.launch, for: mail, enabled: false)
        s.setNotices(false, for: mail)
        try check(
            !s.apps.contains(mail) && s.appSources(boss: false, friday: false, ownHook: false).contains(mail),
            "turning off the last event keeps the source editable")
        s.setNotices(true, for: mail)
        s.setNotices(true, for: mail)
        s.setMoment(.launch, for: mail, enabled: true)
        s.setPaused(true, for: mail)
        try check(
            !s.activeInputs.apps.contains(mail) && !s.activeInputs.notices.contains(mail)
                && s.activeInputs.apps.contains(notes), "app pause detaches its active event inputs")
        try j.save(s)
        let saved = try Journal(at: dir).settings()
        try check(
            saved == s && s.notices.filter { $0 == mail }.count == 1,
            "source identity and pause survive restart")
        s.setPaused(false, for: mail)
        try check(
            s.activeInputs.notices.contains(mail) && s.captures(.launch, for: mail)
                && !s.captures(.quit, for: mail), "resume restores exactly the chosen events")
        s.calendar = true
        s.calendarTitle = true
        s.folder = "/example"
        s.setPaused(true, for: AppID.calendar)
        s.setPaused(true, for: AppID.finder)
        try check(
            !s.activeInputs.calendar && s.activeInputs.folder.isEmpty && s.calendar && s.folder == "/example",
            "special sources pause without losing configuration")
        s.removeApp(AppID.calendar)
        s.removeApp(AppID.finder)
        try check(
            !s.calendar && !s.calendarTitle && s.folder.isEmpty,
            "removing special apps clears their scoped data choices")
        let scoped = Rule(
            name: "打开邮件", kind: .app, target: .codex, task: "提醒", sourceApp: mail, moment: .launch)
        var signal = Signal(kind: .app, key: "observation", title: "打开 · 邮件", detail: mail)
        try check(scoped.matches(signal), "rule matches an exact app and moment")
        signal.detail = notes
        try check(!scoped.matches(signal), "title cannot impersonate another app")
        signal.detail = mail + ".copy"
        try check(!scoped.matches(signal), "bundle-prefix collision rejected")
        signal.detail = mail
        signal.title = "退出 · 邮件"
        try check(!scoped.matches(signal), "opposite moment ignored")
        try check(
            !Rule(name: "invalid", kind: .webhook, sourceApp: mail).valid
                && !Rule(name: "invalid", kind: .notification, moment: .launch).valid,
            "only genuine app signals can use scope")
        try check(
            AppID.source(.webhook, detail: mail) == nil && AppID.source(.friday) == AppID.codex
                && AppID.source(.codex) == AppID.codex && AppID.source(.file) == AppID.finder
                && AppID.source(.calendar) == AppID.calendar,
            "history groups specialized sources without trusting arbitrary text")
        let pack = RulePack([scoped])
        let copy = try RulePack.read(JSONEncoder().encode(pack))[0]
        try check(
            pack.format == "MacEventHub.rules.v2" && copy.moment == .launch && copy.sourceApp == mail
                && copy.ask && !copy.enabled, "portable scoped rules fail closed for older readers")
        s.rules = [scoped, Rule(name: "全局", kind: .app)]
        s.removeApp(mail)
        try check(
            !s.apps.contains(mail) && !s.notices.contains(mail) && !s.rules[0].enabled
                && s.rules[1].enabled
                && !s.appSources(boss: false, friday: false, ownHook: false).contains(mail),
            "removal disables only the app-specific rule")
        s.removeApp(AppID.boss)
        try check(!s.syncBoss && s.syncFriday && !s.standaloneBoss, "removing BOSS leaves Friday alone")
        s.removeApp(AppID.codex)
        try check(
            !s.syncFriday && !s.readLegacy
                && !s.appSources(boss: true, friday: true, ownHook: false)
                    .contains(AppID.codex),
            "removed legacy apps do not reappear on discovery")
        var bad = s
        bad.pinnedApps = ["invalid"]
        try rejects("invalid pinned ID") { try j.save(bad) }
        bad.pinnedApps = [hubBundleID]
        try rejects("cannot monitor this application") { try j.save(bad) }
        bad = s
        bad.notices = (1...31).map { "org.example.app\($0)" }
        try rejects("notification limit remains enforced") { try j.save(bad) }

        let h = try Hub(journal: j, isolated: true, compatibility: Compatibility(support: dir))
        h.start()
        defer { h.stop() }
        try h.save(Settings())
        try h.addApp(mail) { $0.setNotices(true, for: mail) }
        try rejects("opening the same app twice cannot duplicate it") { try h.addApp(mail) { _ in } }
        h.newRule(for: mail)
        if case .rule(let rule) = h.panel {
            try check(
                rule.kind == .notification && rule.sourceApp == mail, "app details prefill the exact scope")
        } else {
            throw Issue.message("missing rule sheet")
        }
        h.go(.app, app: mail)
        h.go(.events, app: mail)
        try check(h.historyApp == mail && h.selectedApp == mail, "detail history narrowed to the chosen app")
        h.back()
        try check(h.page == .app && h.selectedApp == mail, "back keeps the original app")
        h.back()
        try check(h.page == .home && h.historyApp == nil, "home resets scoped history")
        h.change { s in s.setPaused(true, for: mail) }
        h.accept(Signal(kind: .notification, key: "not-allowed", title: "新通知", detail: mail))
        try check(h.items.isEmpty, "queued signal ignored after app pause")
        h.change { $0.setPaused(false, for: mail) }
        h.accept(Signal(kind: .notification, key: "allowed", title: "新通知", detail: mail))
        let entry = h.items[0]
        let follow = try j.follow(
            entry, title: "测试", detail: notes, task: "概括", target: .codex, settings: h.settings)
        try check(
            follow.appID == mail && entry.appID == mail, "edited follow-up text cannot change source identity")
        h.removeApp(mail)
        try check(
            try j.entry(entry.id) == entry && (try j.entry(follow.id))?.stage == .waiting,
            "removing an app preserves history and existing review requests")
        var auto = Settings()
        auto.setMoment(.launch, for: mail, enabled: true)
        try h.save(auto)
        var narrowed = scoped
        narrowed.ask = false
        narrowed.automaticProfile = auto.profile(.codex)
        var global = narrowed
        global.id = UUID()
        global.sourceApp = nil
        global.moment = nil
        auto.rules = [narrowed, global]
        try h.save(auto)
        h.change { $0.setMoment(.launch, for: notes, enabled: true) }
        try check(
            !h.settings.rules[0].ask && h.settings.rules[1].ask,
            "only expanded automation scopes lose previous consent")
        h.change { $0.setMoment(.launch, for: mail, enabled: false) }
        try check(h.settings.rules[0].ask, "changing a scoped moment clears automatic consent")
    }
}

extension Smoke {
    @MainActor static func appPlans(_ root: URL) throws {
        let url = URL(fileURLWithPath: "Examples/mail.eventhub")
        let plan = try AppPlan.read(url)
        let s = try plan.merging(into: Settings(), hasSpecial: false)
        try check(
            s.notices == [AppID.mail] && s.apps.isEmpty && s.rules.count == 1 && s.rules[0].enabled
                && s.rules[0].sourceApp == AppID.mail && s.rules[0].requiresDecision,
            "one plan, one app, human review only")
        let j = try Journal(at: root.appendingPathComponent("plan"))
        try j.save(s)
        let mail = Signal(kind: .notification, key: "1", title: "新通知", detail: AppID.mail)
        let other = Signal(kind: .notification, key: "2", title: "新通知", detail: "com.apple.Notes")
        try check(
            try j.ingest(mail, settings: s)?.stage == .waiting, "accepted plan queues a fresh human decision")
        try check(try j.ingest(other, settings: s)?.stage == .received, "unrelated app remains local")
        try rejects("duplicate plan") { _ = try plan.merging(into: s, hasSpecial: false) }
        let all = Settings(rules: [Rule(name: "之前的规则", kind: .notification)])
        try rejects("existing precedence preserved") { _ = try plan.merging(into: all, hasSpecial: false) }
        let raw = try Data(contentsOf: url)
        var fields = try JSONSerialization.jsonObject(with: raw) as! [String: String]
        func update(_ patch: [String: String]) throws -> AppPlan {
            try AppPlan.decode(
                JSONSerialization.data(withJSONObject: fields.merging(patch) { _, value in value }))
        }
        for key in ["ask", "automaticProfile", "command", "url", "token", "enabled"] {
            try rejects("unsupported plan field " + key) { _ = try update([key: "value"]) }
        }
        for value in ["codex", "friday", "webhook", "confirmation", "wake"] {
            try rejects("plan event denied " + value) { _ = try update(["event": value]) }
        }
        try rejects("plan cannot send a notification") { _ = try update(["target": "outbound"]) }
        try rejects("mismatched specialized app") { _ = try update(["event": "newFile"]) }
        try rejects("concealed task text") { _ = try update(["task": "x\u{202E}y"]) }
        try rejects("no empty task") { _ = try update(["task": "  "]) }
        try rejects("plan oversized") { _ = try AppPlan.decode(Data(repeating: 65, count: 16385)) }
        let link = root.appendingPathComponent("plan.eventhub")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        try rejects("plan symlink") { _ = try AppPlan.read(link) }
        let launch = try update(["event": "launch", "target": "harness"])
        let modified = try launch.merging(into: s, hasSpecial: false)
        try check(
            modified.notices == [AppID.mail] && modified.captures(.launch, for: AppID.mail)
                && !modified.captures(.quit, for: AppID.mail) && modified.rules.last?.target == .harness,
            "merge adds only the requested moment, keeps existing choices")
        fields["app"] = AppID.finder
        let file = try update(["event": "newFile", "target": "deepSeek", "contains": ".pdf"])
        try rejects("no folder access via plan") { _ = try file.merging(into: s, hasSpecial: false) }
        let folder = Settings(folder: "/example")
        let merged = try file.merging(into: folder, hasSpecial: true)
        try check(
            merged.folder == folder.folder && merged.rules[0].kind == .file && merged.rules[0].requiresDecision,
            "use an existing folder without changing it")
    }
}
