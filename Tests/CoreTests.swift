import Foundation
import SQLite3

@main enum Smoke {
    static var checks = 0
    static func check(_ test: @autoclosure () throws -> Bool, _ name: String) throws {
        guard try test() else { throw Issue.message("FAIL \(name)") }
        checks += 1
        print("PASS \(name)")
    }
    static func rejects(_ name: String, _ op: () throws -> Void) throws {
        do { try op() } catch {
            try check(true, name)
            return
        }
        throw Issue.message("expected rejection \(name)")
    }
    static func scratch() throws -> URL {
        let p = FileManager.default.temporaryDirectory.appendingPathComponent("hub-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
        return p
    }
    @MainActor static func main() async throws {
        #if WITH_APP
            if Bundle.main.bundleIdentifier == fixtureID
                || Bundle.main.bundleIdentifier == fixtureID + ".regular"
            {
                guard CommandLine.arguments.contains("--lifecycle-fixture") else { exit(64) }
                runFixture()
                return
            }
        #endif
        if CommandLine.arguments.dropFirst().first == "--codex-hook" {
            LocalIPC.main()
            return
        }
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try ledger(root)
        try guardrails(root)
        try legacy(root)
        try boss()
        #if WITH_HOOK
            try hooks(root)
            try await socketChecks()
        #endif
        #if WITH_CONNECTORS
            try await connectors(root)
        #endif
        #if WITH_INPUTS
            try await inputs(root)
            try await confirmationTests(root)
        #endif
        #if WITH_APP
            if ProcessInfo.processInfo.environment["HUB_VALIDATE_LIFECYCLE"] == "1" {
                try await workspaceEvents(root)
            }
            try appSources(root)
            try appPlans(root)
            try await application(root)
            if ProcessInfo.processInfo.environment["HUB_VALIDATE_KEYCHAIN"] == "1" { try testVault(root) }
        #endif
        print("PASS \(checks) assertions")
    }
    static func ledger(_ root: URL) throws {
        let j = try Journal(at: root)
        let now = Date()
        var s = Settings()
        s.rules = [Rule(name: "测试外部输入", kind: .webhook, target: .codex, task: "总结", ask: false)]
        try j.save(s)
        let peer = try Journal(at: root)
        try check(try peer.settings() == s, "settings survive reopen")
        let ex = Signal(kind: .webhook, key: "k1", title: "外部", detail: "文本")
        let e = try j.ingest(ex, settings: s, now: now)!
        try check(e.stage == .waiting, "external input cannot auto-dispatch")
        try check(try peer.ingest(ex, settings: s) == nil, "same id rejected across instances")
        try check(try peer.lookup(ex)?.id == e.id, "stable receipt")
        let q = try j.transition(e, to: .queued, "ok")
        try rejects("double approval") { _ = try peer.transition(e, to: .queued, "bad") }
        let r = try j.transition(q, to: .running, "run")
        try check(try peer.expire(recover: true) == 1, "crash recovery")
        try check(try j.entry(r.id)?.stage == .uncertain, "uncertain outcomes never auto retry")
        try rejects("stale callback") { _ = try j.transition(r, to: .completed, "stale") }
        let k = Signal(kind: .codex, key: "k2", title: "权限", detail: "短命令")
        let e2 = try j.ingest(k, settings: s, now: now, ttl: 3)!
        try rejects("late approval") {
            _ = try j.transition(e2, to: .confirmed, "late", now: now.addingTimeInterval(4))
        }
        try check(try j.expire(now: now.addingTimeInterval(3)) == 1, "timeout")
        let e3 = try j.ingest(Signal(kind: .demo, key: "3", title: "示例", detail: ""), settings: s)!
        try check(try j.transition(e3, to: .denied, "拒绝").stage == .denied, "reject")
        try rejects("reject replay") { _ = try j.transition(e3, to: .completed, "bad") }
        let e4 = try j.ingest(Signal(kind: .demo, key: "4", title: "示例", detail: ""), settings: s)!
        try check(try j.transition(e4, to: .completed, "ok").log.count == 3, "local record and timeline")
        try j.purge(before: now.addingTimeInterval(30))
        try check(try j.recent().isEmpty, "purge finished")
        try check(try j.ingest(ex, settings: s) == nil, "replay blocked after clear")
        try j.purge(before: now.addingTimeInterval(700000), now: now.addingTimeInterval(700000))
        try check(try j.already(ex) == false, "event ids age out")
        s.paused = true
        try rejects("pause") { _ = try j.ingest(ex, settings: s) }
        let packed = try JSONEncoder().encode(RulePack(s.rules))
        let imported = try RulePack.read(packed)
        try check(
            imported[0].ask && !imported[0].enabled && imported[0].id != s.rules[0].id,
            "import disabled with new id")
        try rejects("broken rule pack") { _ = try RulePack.read(Data("{}".utf8)) }
        try check(Rule.templates.allSatisfy(\.valid), "all built-in rules valid")
        try check("com.example.test".validBundle && !"app'\";".validBundle, "bundle allowlist")
        try check("xx\u{202e}bad".hasHiddenControl, "direction override")
    }
    static func boss() throws {
        let t = "甲，示例 | 工程师"
        func list(_ h: String, _ id: Int32 = 10) -> BossList {
            BossList(id, [BossRow(t, h)!], target: nil)!
        }
        let a = list("职位，昨日，09:10，1条消息未读")
        let b = list("职位，今天，09:11，2条消息未读")
        try check(b.matches(after: a, target: nil).count == 1, "new inbox row")
        try check(b.matches(after: b, target: nil).isEmpty, "same inbox row")
        try check(list("职位，[送达]已回复，09:11，2条消息未读").matches(after: a, target: nil).isEmpty, "ignore outgoing")
        try check(
            list("职位，今天，09:11，2条消息未读", 11).matches(after: a, target: nil).isEmpty,
            "app restart establishes baseline")
        let duplicate = BossList(10, b.rows + b.rows, target: nil)!
        try check(duplicate.matches(after: a, target: nil).isEmpty, "ambiguous contact")
    }
    static func legacy(_ root: URL) throws {
        let c = Compatibility(support: root)
        try check(!c.state().installed, "new user needs no existing gateway")
        for p in [c.boss, c.friday] {
            try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
        }
        try "link=online subscribed=true page=ready primary=dot".write(
            to: c.boss.appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
        let now = Int(Date().timeIntervalSince1970)
        let data = "{\"at\":\(now),\"subscribed\":true}"
        try data.write(to: c.friday.appendingPathComponent("gateway.json"), atomically: true, encoding: .utf8)
        try check(c.state().fridayOnline && c.state().bossOnline, "independent subscription signals")
        try check(
            !c.state(includeBoss: false).bossInstalled && c.state(includeBoss: false).fridayOnline,
            "BOSS can be excluded from legacy synchronization")
        try check(
            !c.state(includeFriday: false).fridayOnline && c.state(includeFriday: false).bossOnline,
            "Friday can be excluded from legacy synchronization")
        try check(!c.state(now: Date().addingTimeInterval(21)).fridayOnline, "stale gateway is offline")
        let log =
            "\(now) ca_abcdef0 live-queued\n\(now+2)  allow\n\(now+3) ca_acdefab test-queued\n\(now+8)  deny\n"
        try log.write(to: c.friday.appendingPathComponent("hook.log"), atomically: true, encoding: .utf8)
        let seen = c.recentApprovals(since: .distantPast)
        try check(
            seen.count == 1 && seen.first?.decision == .confirmed, "test receipts never match live controls")
        var db: OpaquePointer?
        let path = c.boss.appendingPathComponent("dual.sqlite").path
        _ = sqlite3_open(path, &db)
        let statement =
            "CREATE TABLE task(fingerprint TEXT,kind TEXT,born REAL); INSERT INTO task VALUES('0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef','LIVE',\(now)),('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','TEST',\(now));"
        _ = sqlite3_exec(db, statement, nil, nil, nil)
        sqlite3_close(db)
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        try check(c.newBoss(since: .distantPast).count == 1, "only live BOSS ids")
        try check(try before == Data(contentsOf: URL(fileURLWithPath: path)), "no legacy database changes")
    }
}
