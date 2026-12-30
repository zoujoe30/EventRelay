import Foundation
import SQLite3

struct ChannelState: Equatable {
    var installed = false
    var bossInstalled = false
    var bossOnline = false
    var bossPage = false
    var fridayOnline = false
    var paired = false
    var verified = false
    var installedHook = false
    var legacyPaused = false
    var owner = ""
    var lease: Date?
}

struct ObservedApproval {
    let signal: Signal
    let started: Date
    var decision: Stage?
    var ended: Date?
}

// The legacy service keeps its credentials, trust, inbox, original Messages peer
// and delivery lease. This adapter cannot reserve, grant, send or mark anything read.
struct Compatibility {
    var support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Application Support")
    var boss: URL { support.appendingPathComponent("BossDot") }
    var friday: URL { support.appendingPathComponent("FridayApproval") }
    private func has(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: friday.appendingPathComponent(name).path)
    }
    private func data(_ file: URL, size: Int = 4096, tail: Bool = false) -> Data? {
        guard
            let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
            info.isRegularFile == true, info.isSymbolicLink != true, let len = info.fileSize,
            len <= size || tail,
            let h = try? FileHandle(forReadingFrom: file)
        else { return nil }
        defer { try? h.close() }
        if tail && len > size { try? h.seek(toOffset: UInt64(len - size)) }
        return try? h.read(upToCount: size)
    }
    func state(now: Date = Date(), includeBoss: Bool = true, includeFriday: Bool = true) -> ChannelState {
        var s = ChannelState()
        let file = boss.appendingPathComponent("status.txt")
        if includeBoss, let d = data(file),
            let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        {
            s.installed = true
            s.bossInstalled = true
            let fields = String(decoding: d, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            let a = fields.reduce(into: [String: String]()) { dict, p in
                let x = p.split(separator: "=", maxSplits: 1)
                if x.count == 2 { dict[String(x[0])] = String(x[1]) }
            }
            let fresh = (-1..<75).contains(now.timeIntervalSince(date))
            s.bossOnline = fresh && a["subscribed"] == "true" && a["link"] == "online"
            s.bossPage = fresh && a["page"] == "ready"
            s.owner = a["primary"] == "dot" ? "Friday" : (a["primary"] == "codex" ? "人工接管" : "未知")
        }
        guard includeFriday else { return s }
        if let d = data(friday.appendingPathComponent("gateway.json")),
            let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
            let t = obj["at"] as? Double
        {
            s.installed = true
            s.fridayOnline =
                obj["subscribed"] as? Bool == true && (0..<20).contains(now.timeIntervalSince1970 - t)
            if let x = obj["expires"] as? Double {
                s.lease = Date(timeIntervalSince1970: x)
                if x <= now.timeIntervalSince1970 { s.fridayOnline = false }
            }
        }
        s.paired = has("conversation")
        s.verified = has("enabled")
        s.legacyPaused = has("paused")
        s.installedHook = has("hook.py")
        return s
    }
    func recentApprovals(since: Date) -> [ObservedApproval] {
        guard let raw = data(friday.appendingPathComponent("hook.log"), size: 32768, tail: true) else {
            return []
        }
        var entries = [ObservedApproval]()
        var pending: Int?
        for line in String(decoding: raw, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 3, let seconds = TimeInterval(fields[0]),
                seconds >= since.timeIntervalSince1970
            else { continue }
            let time = Date(timeIntervalSince1970: seconds)
            let tag = String(fields[1])
            if fields[2].hasSuffix("-queued") {
                pending = nil
                if fields[2] == "live-queued", tag.matches("^ca_[a-f0-9]{7}$") {
                    let signal = Signal(
                        kind: .friday, key: "\(fields[0])-\(tag)", title: "Codex 请求终端权限",
                        detail: "由 Friday 在已配对的 iMessage 私聊处理。这里不保存命令正文，审批结果不代表命令已执行。")
                    pending = entries.count
                    entries.append(ObservedApproval(signal: signal, started: time))
                }
            } else if let i = pending, tag.isEmpty, fields[2] != "busy" {
                pending = nil
                let delay = time.timeIntervalSince(entries[i].started)
                guard delay >= 0, delay <= 310 else { continue }
                switch fields[2] {
                case "allow": entries[i].decision = .confirmed
                case "deny": entries[i].decision = .denied
                case "timeout", "expired": entries[i].decision = .expired
                default: entries[i].decision = .uncertain
                }
                entries[i].ended = time
            }
        }
        return entries
    }
    func newBoss(since: Date) -> [Signal] {
        let path = boss.physicalDirectory.appendingPathComponent("dual.sqlite").path
        var db: OpaquePointer?
        defer { if let db { sqlite3_close_v2(db) } }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            return []
        }
        sqlite3_busy_timeout(db, 30)
        var stmt: OpaquePointer?
        let sql = "SELECT fingerprint FROM task WHERE kind='LIVE' AND born>=? ORDER BY born DESC LIMIT 100"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since.timeIntervalSince1970)
        var out = [Signal]()
        while sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
            let key = String(cString: ptr)
            if key.matches("^[0-9a-f]{64}$") {
                out.append(
                    Signal(
                        kind: .boss, key: key, title: "BOSS 收到新来信",
                        detail: "原网关已登记一条招聘来信。请核对最新会话、公司和岗位，逐条确认后再回复。"))
            }
        }
        return out.reversed()
    }
}
