import Foundation
import SQLite3

// Access is serialized by Hub on the main thread. Revisions also protect against a
// delayed reply from an older sheet or a second process opening the same store.
final class Journal {
    private var db: OpaquePointer?
    let root: URL
    private let enc = JSONEncoder()
    private let dec = JSONDecoder()
    init(at root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = root.physicalDirectory.appendingPathComponent("events.sqlite")
        guard !(try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink ?? true),
            sqlite3_open_v2(
                url.path, &db,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil)
                == SQLITE_OK
        else {
            throw Issue.message("无法打开本地事件库。")
        }
        sqlite3_busy_timeout(db, 1000)
        _ = chmod(url.path, 0o600)
        try exec(
            """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=FULL;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS events(
              id TEXT PRIMARY KEY, token TEXT UNIQUE NOT NULL, created REAL NOT NULL,
              stage TEXT NOT NULL, revision INTEGER NOT NULL, body TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS by_time ON events(created DESC);
            CREATE INDEX IF NOT EXISTS by_stage ON events(stage, created);
            CREATE TABLE IF NOT EXISTS config(k TEXT PRIMARY KEY, body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS recent(token TEXT PRIMARY KEY, seen REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS automatic(seen REAL NOT NULL);
            """)
    }
    deinit { if let db { sqlite3_close_v2(db) } }
    private var error: Issue { .message("本机事件库操作失败（\(sqlite3_errcode(db))）。") }
    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }
    @discardableResult private func sql(_ text: String, _ p: [String] = []) throws -> [String] {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, text, -1, &s, nil) == SQLITE_OK else { throw error }
        defer { sqlite3_finalize(s) }
        for (i, arg) in p.enumerated() {
            guard
                sqlite3_bind_text(s, Int32(i + 1), arg, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    == SQLITE_OK
            else { throw error }
        }
        var rows = [String]()
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { return rows }
            guard rc == SQLITE_ROW, let text = sqlite3_column_text(s, 0) else { throw error }
            rows.append(String(cString: text))
        }
    }
    private func json<T: Encodable>(_ x: T) throws -> String {
        try String(decoding: enc.encode(x), as: UTF8.self)
    }
    func settings() throws -> Settings {
        guard let raw = try sql("SELECT body FROM config WHERE k='settings'").first else { return Settings() }
        return try dec.decode(Settings.self, from: Data(raw.utf8))
    }
    func save(_ s: Settings) throws {
        guard s.rules.count <= 200, s.rules.allSatisfy(\.valid),
            Set(s.rules.map(\.id)).count == s.rules.count,
            s.validSelection,
            [1, 7, 30, 90].contains(s.historyDays), s.port > 1023,
            s.model.matches(#"^[a-zA-Z0-9._-]{1,80}$"#)
        else { throw Issue.message("设置未保存，请检查规则、模型名、应用标识或端口。") }
        try sql("INSERT OR REPLACE INTO config(k,body) VALUES('settings',?)", [try json(s)])
    }
    private func entries(_ q: String, _ p: [String] = []) throws -> [Entry] {
        try sql(q, p).map { try dec.decode(Entry.self, from: Data($0.utf8)) }
    }
    func recent(limit: Int = 600) throws -> [Entry] {
        try entries("SELECT body FROM events ORDER BY created DESC, rowid DESC LIMIT ?", [String(limit)])
    }
    func active() throws -> [Entry] {
        try entries(
            "SELECT body FROM events WHERE stage IN ('queued','waiting','running') ORDER BY created ASC")
    }
    func entry(_ id: UUID) throws -> Entry? {
        try entries("SELECT body FROM events WHERE id=?", [id.uuidString]).first
    }
    func lookup(_ signal: Signal) throws -> Entry? {
        try entries("SELECT body FROM events WHERE token=?", [signal.digest]).first
    }
    func already(_ signal: Signal) throws -> Bool {
        try !sql("SELECT token FROM recent WHERE token=?", [signal.digest]).isEmpty
    }
    private func add(_ proposed: Entry, _ token: String) throws -> Entry? {
        var e = proposed
        try exec("BEGIN IMMEDIATE")
        do {
            let time = String(e.created.timeIntervalSince1970)
            try sql("INSERT OR IGNORE INTO recent(token,seen) VALUES(?,?)", [token, time])
            guard sqlite3_changes(db) == 1 else {
                try exec("ROLLBACK")
                return nil
            }
            // Reserve automatic calls in the same write transaction as deduplication.
            // Only timestamps survive clearing history. No billing or account data.
            if e.automaticRule != nil {
                let day = String(e.created.timeIntervalSince1970 - 86400)
                let minute = String(e.created.timeIntervalSince1970 - 60)
                try sql("DELETE FROM automatic WHERE seen<?", [day])
                if try sql("SELECT 1 FROM automatic LIMIT 20").count >= 20
                    || sql("SELECT 1 FROM automatic WHERE seen>=? LIMIT 3", [minute]).count >= 3
                {
                    e.stage = .waiting
                    e.expires = e.created.addingTimeInterval(86400)
                    e.automaticRule = nil
                    e.note("已达到自动派发上限，此条需单独确认", now: e.created)
                } else {
                    try sql("INSERT INTO automatic(seen) VALUES(?)", [time])
                }
            }
            try sql(
                "INSERT INTO events VALUES(?,?,?,?,?,?)",
                [e.id.uuidString, token, time, e.stage.rawValue, "0", try json(e)])
            try exec("COMMIT")
            return e
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
    func ingest(_ input: Signal, settings: Settings, now: Date = Date(), ttl: TimeInterval? = nil) throws
        -> Entry?
    {
        guard !settings.paused else { throw Issue.message("事件中心已暂停。") }
        guard !input.key.isEmpty, !input.title.clean.isEmpty, input.title.utf8.count <= 480,
            input.detail.utf8.count <= 3500, !input.title.hasHiddenControl, !input.detail.hasHiddenControl,
            !input.title.contains("\n")
        else { throw Issue.message("事件含不可见字符、标题为空或内容过长。") }
        if try already(input) { return nil }
        let rule = settings.rules.first { $0.matches(input) }
        let target = rule?.target ?? .inbox
        var stage: Stage = .received
        var name = rule?.name ?? "仅记录"
        var note = "本机已接收，未触发外部动作"
        var expires: Date?
        switch input.kind {
        case .demo:
            stage = .waiting
            name = "示例 · 文件归档"
            note = "演练只使用虚构文件名，不会更改文件或调用模型"
        case .codex:
            guard let ttl, ttl > 0 else { throw Issue.message("请求缺少有效期。") }
            stage = .waiting
            name = "Codex 权限请求"
            note = "只接受这一次、这一条命令的决定"
        case .confirmation:
            guard settings.acceptsConfirmations, ttl == 180, target == .inbox,
                try active().filter({ $0.kind == .confirmation }).count < 3
            else { throw Issue.message("工作流确认未启用或已达上限。") }
            stage = .waiting
            name = "本机接口 · 仅人工确认"
            note = "由持有本机令牌的程序发起。来源名称和内容均由调用方提供，不执行任何命令"
        case .friday:
            stage = .relayed
            name = "Friday 手机审批"
            note = "校验器只认可你在已配对私聊里的决定。无法核对时请回原会话处理"
        default:
            if let rule {
                note = "命中规则「\(rule.name)」"
                stage = rule.requiresDecision ? .waiting : (target == .inbox ? .completed : .queued)
            }
        }
        if stage == .waiting { expires = now.addingTimeInterval(ttl ?? 86400) }
        if stage.live,
            (try sql("SELECT id FROM events WHERE stage IN ('queued','waiting','running') LIMIT 200")).count
                >= 200
        {
            throw Issue.message("待处理事件已达 200 条，请先处理收件箱。")
        }
        var e = Entry(
            created: now, kind: input.kind, title: input.title, detail: input.detail, target: target,
            ruleName: name, task: rule?.task ?? "", stage: stage, expires: expires,
            profile: settings.profile(target))
        if input.kind == .confirmation { e.receiptScope = settings.incomingGeneration.sha256 }
        e.note(note, now: now)
        if stage == .queued {
            if (target == .deepSeek && settings.apiID.isEmpty)
                || ([.codex, .harness].contains(target) && e.profile == target.rawValue + ".")
            {
                e.stage = .received
                e.note("连接器尚未配置，仅留在本机。配置后可手动处理。", now: now)
            } else if rule?.automaticProfile != e.profile {
                e.stage = .waiting
                e.expires = now.addingTimeInterval(86400)
                e.note("连接或版本发生变化，需重新确认", now: now)
            } else {
                e.automaticRule = rule?.id
            }
        }
        if stage == .waiting { e.note("等待你确认", now: now) }
        return try add(e, input.digest)
    }
    // A follow-up is an explicit, newly approved operation. It never changes the
    // source decision, claims an existing hook, or replays the previous action.
    func follow(
        _ parent: Entry, title: String, detail: String, task: String, target: Destination, settings: Settings,
        now: Date = Date()
    ) throws -> Entry {
        guard !settings.paused, parent.kind.configurable, parent.parent == nil,
            try entry(parent.id) == parent, !parent.stage.live, parent.stage != .uncertain,
            parent.stage != .denied,
            target != .inbox, (1...480).contains(title.clean.utf8.count), !title.contains("\n"),
            (1...3500).contains(detail.clean.utf8.count), task.clean.utf8.count <= 1800,
            !target.agent || !task.clean.isEmpty, ![title, detail, task].contains(where: \.hasHiddenControl)
        else { throw Issue.message("请重新检查来源、目标和文字长度。") }
        guard try active().count < 200 else { throw Issue.message("请先处理已有请求。") }
        var e = Entry(
            created: now, kind: parent.kind, title: title.clean, detail: detail.clean, target: target,
            ruleName: "手动处理",
            task: target.agent ? task.clean : "", stage: .waiting, expires: now.addingTimeInterval(1800),
            profile: settings.profile(target), parent: parent.id, originalAppID: parent.appID)
        e.note("从 \(parent.id.short) 创建，尚未发出", now: now)
        guard let saved = try add(e, UUID().uuidString.sha256) else { throw Issue.message("没有创建重复请求。") }
        return saved
    }
    func matchesBoss(_ e: Entry, fingerprint: String) throws -> Bool {
        guard e.kind == .boss, e.parent == nil else { return false }
        let token = Signal(kind: .boss, key: fingerprint, title: "", detail: "").digest
        return try sql("SELECT id FROM events WHERE id=? AND token=?", [e.id.uuidString, token]).count == 1
    }
    // Rebinding never grants a request. Keep the original expiry and wait
    // for a separate decision against the new revision and visible destination.
    func review(_ current: Entry, settings: Settings, now: Date = Date()) throws {
        let profile = settings.profile(current.target)
        guard current.stage == .waiting, current.kind.configurable, current.target != .inbox,
            !settings.paused, current.profile != profile, (current.expires ?? .distantPast) > now,
            try entry(current.id) == current
        else { throw Issue.message("无法重新核对，请检查原请求状态。") }
        var next = current
        next.revision += 1
        next.profile = profile
        next.automaticRule = nil
        next.note("已切换至当前连接，等待重新审批，未派发", now: now)
        try sql(
            "UPDATE events SET revision=?,body=? WHERE id=? AND revision=? AND stage='waiting'",
            [String(next.revision), try json(next), current.id.uuidString, String(current.revision)])
        guard sqlite3_changes(db) == 1 else { throw Issue.message("请求已变化，请刷新后再试。") }
    }
    @discardableResult
    func transition(_ current: Entry, to next: Stage, _ note: String, result: String? = nil, now: Date = Date())
        throws -> Entry
    {
        var e = current
        let valid: Bool
        switch (current.stage, next) {
        case (.waiting, .denied), (.waiting, .expired), (.queued, .denied), (.queued, .running),
            (.running, .completed), (.running, .uncertain), (.running, .failed),
            (.queued, .uncertain), (.queued, .failed), (.waiting, .uncertain):
            valid = true
        case (.confirmed, .uncertain), (.denied, .uncertain): valid = e.kind == .codex
        case (.waiting, .confirmed): valid = [.codex, .confirmation].contains(e.kind)
        case (.waiting, .completed): valid = e.target == .inbox && ![.codex, .confirmation].contains(e.kind)
        case (.waiting, .queued): valid = e.target != .inbox && ![.codex, .confirmation].contains(e.kind)
        case (.failed, .waiting): valid = e.target != .inbox && e.retries < 3
        case (.relayed, .confirmed), (.relayed, .denied), (.relayed, .expired), (.relayed, .uncertain):
            valid = e.kind == .friday
        default: valid = false
        }
        guard valid else { throw Issue.message("该事件不能进行此操作。") }
        if current.stage == .waiting && next != .expired && next != .uncertain
            && (e.expires ?? .distantPast) <= now
        {
            throw Issue.message("请求已过期。")
        }
        if next == .waiting {
            e.automaticRule = nil
            e.expires = now.addingTimeInterval(86400)
            e.retries += 1
        }
        e.stage = next
        e.revision += 1
        if let result { e.result = String(result.prefix(16000)) }
        e.note(note, now: now)
        try sql(
            "UPDATE events SET stage=?,revision=?,body=? WHERE id=? AND revision=? AND stage=?",
            [
                next.rawValue, String(e.revision), try json(e), e.id.uuidString, String(current.revision),
                current.stage.rawValue,
            ])
        guard sqlite3_changes(db) == 1 else { throw Issue.message("事件已更新，未重复执行。") }
        return e
    }
    func expire(now: Date = Date(), recover: Bool = false) throws -> Int {
        var n = 0
        for e in try active() {
            if e.stage == .waiting
                && ((e.expires ?? .distantPast) <= now
                    || (recover && [.codex, .confirmation].contains(e.kind)))
            {
                try transition(
                    e, to: .expired,
                    recover && [.codex, .confirmation].contains(e.kind) ? "应用曾重启，原请求已失效" : "已超时，未放行", now: now)
                n += 1
            } else if recover && (e.stage == .running || e.stage == .queued) {
                if e.stage == .running {
                    try transition(e, to: .uncertain, "应用曾退出，请核对原结果，不自动重发", now: now)
                } else {
                    try transition(e, to: .failed, "尚未派发，重启后需重新确认", now: now)
                }
                n += 1
            }
        }
        return n
    }
    func purge(before: Date, now: Date = Date()) throws {
        try sql(
            "DELETE FROM events WHERE created<? AND stage NOT IN ('waiting','queued','running')",
            [String(before.timeIntervalSince1970)])
        // Retain only hashes as a seven-day replay barrier, including after a manual clear.
        try sql(
            "DELETE FROM recent WHERE seen<? AND NOT EXISTS(SELECT 1 FROM events WHERE events.token=recent.token)",
            [String(now.addingTimeInterval(-604800).timeIntervalSince1970)])
        try sql("DELETE FROM automatic WHERE seen<?", [String(now.timeIntervalSince1970 - 86400)])
        try exec("PRAGMA wal_checkpoint(TRUNCATE)")
    }
}

extension URL {
    // SQLite NOFOLLOW checks all components. Foundation maps /private/var to /var.
    var physicalDirectory: URL {
        guard let p = realpath(path, nil) else { return self }
        defer { free(p) }
        return URL(fileURLWithPath: String(cString: p), isDirectory: true)
    }
}
