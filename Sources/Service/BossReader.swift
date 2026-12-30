import AppKit
import CryptoKit
import Darwin
import Foundation
import Security

// One local comparison key per requested conversation. Never written to the inbox.
public struct ChatKey: Codable, Equatable, Sendable {
    private let digest: Data
    public init?(_ name: String) {
        guard !name.isEmpty, name.utf8.count <= 256, name != "我",
            name.rangeOfCharacter(from: .controlCharacters) == nil,
            !name.contains(","), name == name.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        digest = Data(SHA256.hash(data: Data(name.precomposedStringWithCanonicalMapping.utf8)))
    }
    public var valid: Bool { digest.count == 32 }
    public func matches(_ name: String) -> Bool { Self(name) == self }
}

public enum MessageChannel {
    public static func signed(_ pid: pid_t, path: String, requirement: String) -> Bool {
        var code: SecCode?
        var req: SecRequirement?
        let attrs = [kSecGuestAttributePid: pid] as CFDictionary
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, 4096) > 0,
            String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                == path,
            SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req
        else { return false }
        return SecCodeCheckValidity(code, [], req) == errSecSuccess
    }
}

// Passive monitoring retains no message text. Only a separate explicit preview can collect a matching row.
struct BossRow: Sendable, Equatable {
    let key: ChatKey
    let preview: Int
    let fingerprint: String
    let unread: Int
    let minute: Int?
    let greeting: Bool
    let outgoing: Bool
    init?(_ title: String, _ help: String) {
        guard title.contains("，"), title.contains(" | "), let id = ChatKey(title),
            help.utf8.count <= 16384, let first = help.firstIndex(of: "，"),
            let last = help.lastIndex(of: "，"), first < last,
            let n = help[help.index(after: last)...].wholeMatch(of: /([0-9]{1,6})条消息未读/),
            let count = Int(n.1), let end = help[..<last].lastIndex(of: "，"), first < end
        else { return nil }
        let text = help[help.index(after: first)..<end]
        guard !text.isEmpty else { return nil }
        let time = help[help.index(after: end)..<last]
        if let t = time.wholeMatch(of: /([0-9]{1,2}):([0-9]{2})/),
            let h = Int(t.1), let m = Int(t.2), h < 24, m < 60
        {
            minute = h * 60 + m
        } else {
            minute = nil
        }
        outgoing = ["[已读]", "[未读]", "[送达]", "[发送中]", "[草稿]", "[发送失败]"].contains { text.hasPrefix($0) }
        // No clear text leaves this read. Collapse a transient unread dip/rebound.
        let day = Int(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)
        let canonical = [String(day), title, String(text), String(time)].joined(separator: "\u{0}")
        fingerprint = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        key = id
        preview = text.hashValue
        unread = count
        greeting = text.hasPrefix("[新招呼]")
    }
}

struct BossList: Sendable, Equatable {
    let pid: Int32
    let rows: [BossRow]
    init?(_ pid: Int32, _ rows: [BossRow], target: ChatKey?) {
        guard pid > 1, !rows.isEmpty, rows.count <= 80,
            target.map({ k in rows.filter { $0.key == k }.count == 1 }) ?? true
        else { return nil }
        self.pid = pid
        self.rows = rows
    }

    func loweredCounts(using current: Self) -> Self {
        guard current.pid == pid else { return self }
        let updated = rows.map { row -> BossRow in
            let match = current.rows.filter { $0.key == row.key }
            if match.count == 1, let found = match.first, found.unread < row.unread { return found }
            return row
        }
        return Self(pid, updated, target: nil) ?? self
    }

    func confirms(after old: Self, target: ChatKey?, now: Date = Date()) -> Bool {
        !matches(after: old, target: target, now: now).isEmpty
    }
    func matches(after old: Self, target: ChatKey?, now: Date = Date()) -> [BossRow] {
        guard pid == old.pid else { return [] }
        var found = [BossRow]()
        let parts = Calendar.current.dateComponents([.hour, .minute], from: now)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        for (i, row) in rows.enumerated()
        where row.unread > 0 && !row.outgoing && (target == nil || target == row.key) {
            guard rows.filter({ $0.key == row.key }).count == 1 else { continue }
            let prior = old.rows.filter { $0.key == row.key }
            if prior.count == 1, let previous = prior.first {
                if row.unread > previous.unread && row.preview != previous.preview { found.append(row) }
            } else if prior.isEmpty, target == nil, i == 0, row.greeting,
                let time = row.minute, (minute - time + 1440) % 1440 <= 1,
                rows.dropFirst().first?.key == old.rows.first?.key
            {
                // Only a fresh greeting inserted above a known anchor, never
                // an arbitrary historical row exposed while scrolling.
                found.append(row)
            }
        }
        return found
    }
}

enum BossReader {
    private static func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, key as CFString, &value) == .success ? value : nil
    }
    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    private static func role(_ e: AXUIElement) -> String { attr(e, kAXRoleAttribute) as? String ?? "" }
    private static func label(_ e: AXUIElement) -> String { attr(e, kAXDescriptionAttribute) as? String ?? "" }
    private static func selected(_ elements: [AXUIElement], _ name: String) -> Bool {
        elements.contains {
            role($0) == "AXButton" && label($0) == name && attr($0, kAXValueAttribute) as? String == "选中"
        }
    }
    private static func view() -> (Int32, AXUIElement, [AXUIElement])? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.hpbr.bosszhipin")
        guard apps.count == 1, let process = apps.first, !process.isTerminated,
            let path = process.executableURL?.path, path.hasSuffix("/BossZP.app/BossZP"),
            AXIsProcessTrusted()
        else { return nil }
        let pid = process.processIdentifier
        guard
            MessageChannel.signed(
                pid, path: path,
                requirement:
                    #"anchor apple generic and identifier "com.hpbr.bosszhipin" and certificate leaf[field.1.2.840.113635.100.6.1.3] exists"#
            )
        else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.18)
        guard let ws = attr(app, kAXWindowsAttribute) as? [AXUIElement], ws.count == 1,
            var root = children(ws[0]).first
        else { return nil }
        for _ in 0..<4 {
            let next = children(root)
            guard next.count == 1, let first = next.first else { break }
            root = first
        }
        let tabs = children(root)
        return (pid, root, tabs)
    }

    // Login restoration can only press these navigation tabs on a fresh, inactive home screen.
    static func chooseInbox(pid: Int32) -> Bool {
        guard let (actual, _, tabs) = view(), actual == pid, let body = tabs.first,
            ["职位", "消息", "我的"].allSatisfy({ name in
                tabs.contains { label($0) == name && role($0) == "AXButton" }
            })
        else { return false }
        func choose(_ name: String, _ list: [AXUIElement]) -> Bool {
            let buttons = list.filter {
                role($0) == "AXButton" && label($0) == name && attr($0, kAXValueAttribute) as? String == "未选中"
            }
            guard buttons.count == 1, let b = buttons.first,
                NSRunningApplication(processIdentifier: pid)?.isActive == false
            else { return false }
            return AXUIElementPerformAction(b, kAXPressAction as CFString) == .success
        }
        if !selected(tabs, "消息") { return choose("消息", tabs) }
        let controls = children(body)
        if !selected(controls, "聊天") { return choose("聊天", controls) }
        if !selected(controls, "全部") { return choose("全部", controls) }
        return false
    }
    static func readList(inspect: ((BossRow, String, String) -> Void)? = nil) -> BossList? {
        guard let (pid, _, tabs) = view(), selected(tabs, "消息") else { return nil }
        let target: ChatKey? = nil
        guard let body = tabs.first else { return nil }
        let controls = children(body)
        guard selected(controls, "聊天"), selected(controls, "全部"),
            let table = controls.last, role(table) == "AXGroup"
        else { return nil }
        let cells = children(table)
        guard cells.count <= 90 else { return nil }
        var rows = [BossRow]()
        for cell in cells where role(cell) == "AXGroup" {
            for button in children(cell) where role(button) == "AXButton" {
                let title = label(button)
                guard title.contains(" | "), target?.matches(title) ?? true,
                    let help = attr(button, kAXHelpAttribute) as? String,
                    let row = BossRow(title, help)
                else { continue }
                if let inspect, let start = help.firstIndex(of: "，"), let end = help.lastIndex(of: "，"),
                    start < end,
                    let stop = help[..<end].lastIndex(of: "，"), start < stop
                {
                    inspect(row, title, String(help[help.index(after: start)..<stop]))
                }
                rows.append(row)
            }
        }
        return BossList(pid, rows, target: target)
    }
}
