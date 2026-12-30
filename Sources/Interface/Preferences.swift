import EventKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

extension Hub {
    func editRule(_ item: Rule) {
        work {
            guard item.valid else { throw Issue.message("请检查规则名称、匹配条件和任务要求。") }
            var s = settings
            if let index = s.rules.firstIndex(where: { $0.id == item.id }) {
                s.rules[index] = item
            } else {
                s.rules.append(item)
            }
            try save(s)
            panel = nil
            tell("规则已保存，仅对新事件生效。")
        }
    }
    func removeRule(_ id: UUID) { change { $0.rules.removeAll { $0.id == id } } }
    func move(_ id: UUID, _ by: Int) {
        change { s in
            guard let i = s.rules.firstIndex(where: { $0.id == id }), s.rules.indices.contains(i + by) else {
                return
            }
            s.rules.swapAt(i, i + by)
        }
    }
    func chooseFolder() -> String? {
        let dialog = NSOpenPanel()
        dialog.canChooseDirectories = true
        dialog.canChooseFiles = false
        dialog.allowsMultipleSelection = false
        dialog.message = "仅记录新文件的名称，不读取文件内容，不扫描子目录。"
        dialog.prompt = "选择文件夹"
        guard dialog.runModal() == .OK else { return nil }
        return dialog.url?.path
    }
    func pickFolder() {
        if let path = chooseFolder() { changeApp(AppID.finder) { $0.folder = path } }
    }
    func browseApp() -> SourceApp? {
        let box = NSOpenPanel()
        box.directoryURL = URL(fileURLWithPath: "/Applications")
        box.canChooseFiles = true
        box.canChooseDirectories = false
        box.allowedContentTypes = [.applicationBundle]
        box.allowsMultipleSelection = false
        box.prompt = "选择"
        guard box.runModal() == .OK, let url = box.url else { return nil }
        guard let app = SourceApp.at(url) else {
            error = "请选择其他有效应用。"
            return nil
        }
        return app
    }
    func importRules() {
        let d = NSOpenPanel()
        d.allowedContentTypes = [.json]
        d.canChooseDirectories = false
        d.allowsMultipleSelection = false
        guard d.runModal() == .OK, let url = d.url else { return }
        work {
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            let data = try h.read(upToCount: 1_048_577) ?? Data()
            let rules = try RulePack.read(data)
            var updated = settings
            updated.rules += rules
            try save(updated)
            tell("导入 \(rules.count) 条规则，全部关闭。请逐条审阅后启用。")
        }
    }
    func exportRules() {
        let d = NSSavePanel()
        d.allowedContentTypes = [.json]
        d.nameFieldStringValue = "MacEventHub-rules.json"
        d.message = "只包含规则名称、条件、任务文字和目标类型。请检查自填文字是否可分享。"
        guard d.runModal() == .OK, let url = d.url else { return }
        work {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(RulePack(settings.rules)).write(to: url, options: .atomic)
            tell("已导出规则，不含账号、事件库、密钥和连接地址。")
        }
    }
    func detect(_ target: Destination) {
        guard let agent = agents[target] else {
            diagnostics[target] = "未找到 CLI，请安装后重新打开应用。"
            return
        }
        diagnostics[target] = "正在检测…"
        Task {
            let result = await agent.run(text: "", probe: true, timeout: 15)
            switch result {
            case .done(let s), .failed(let s), .uncertain(let s): diagnostics[target] = s
            }
        }
    }
    func available(_ target: Destination) -> Bool {
        switch target {
        case .inbox: return true
        case .codex, .harness: return agents[target] != nil
        case .deepSeek: return !settings.apiID.isEmpty
        case .outbound: return !settings.channelID.isEmpty
        }
    }
    func manageSecret(
        _ target: Destination, secret: String, model: String, channel: Channel, remove: Bool = false
    ) throws {
        var s = settings
        let oldID = target == .deepSeek ? s.apiID : s.channelID
        let next: String
        if remove {
            next = ""
        } else if target == .deepSeek {
            guard model.clean.matches("^[a-zA-Z0-9._-]{1,80}$") else { throw Issue.message("请填写正确的模型名称。") }
            s.model = model.clean
            if !oldID.isEmpty && secret.clean.isEmpty {
                try save(s)
                return
            }
            guard Remote.validKey(secret.clean) else { throw Issue.message("密钥格式不正确。") }
            next = try Vault.store(secret.clean, kind: "DeepSeek")
        } else {
            let url = try Remote.endpoint(secret.clean, channel: channel)
            s.channel = channel
            s.channelHost = url.host ?? ""
            next = try Vault.store(secret.clean, kind: "Notification")
        }
        if target == .deepSeek {
            s.apiID = next
        } else {
            s.channelID = next
            if remove { s.channelHost = "" }
        }
        do { try save(s) } catch {
            try? Vault.remove(next)
            throw error
        }
        try Vault.remove(oldID)
    }
    func setupServer(
        port: UInt16, enabled: Bool, requests: Bool = false, rotate: Bool = false, forget: Bool = false
    ) throws {
        var s = settings
        let oldID = s.incomingGeneration
        if forget {
            s.incomingGeneration = ""
        } else if rotate || (enabled && oldID.isEmpty) {
            s.incomingGeneration = try Vault.store(Vault.random(), kind: "Receiver")
        }
        s.listen = enabled && !forget
        s.confirmations = s.listen && requests
        s.port = port
        do { try save(s) } catch {
            if s.incomingGeneration != oldID { try? Vault.remove(s.incomingGeneration) }
            throw error
        }
        if oldID != s.incomingGeneration { try Vault.remove(oldID) }
        if enabled && !receiver.running { throw Issue.message(sources[.webhook] ?? "监听未启动，请换端口。") }
    }
    func copyToken() throws {
        let value = try Vault.read(settings.incomingGeneration)
        let pb = NSPasteboard.general
        pb.clearContents()
        guard pb.setString(value, forType: .string) else { throw Issue.message("未能复制。") }
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let count = pb.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) {
            if pb.changeCount == count { pb.clearContents() }
        }
    }
    func requestCalendar(_ enabled: Bool) {
        if !enabled {
            changeApp(AppID.calendar) {
                $0.calendar = false
                $0.calendarTitle = false
            }
            return
        }
        Task {
            do {
                if try await EKEventStore().requestFullAccessToEvents() {
                    guard appIDs.contains(AppID.calendar) else { return }
                    changeApp(AppID.calendar) { $0.calendar = true }
                } else {
                    error = "请在系统设置 → 隐私与安全性 → 日历中允许访问。"
                }
            } catch { fail(error) }
        }
    }
    func requestNotices(_ enabled: Bool) {
        if !enabled {
            change { $0.notify = false }
            return
        }
        Task {
            do {
                if try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                {
                    change { $0.notify = true }
                } else {
                    error = "请在系统设置 → 通知中允许 Mac 事件中心发送本机提醒。"
                }
            } catch { fail(error) }
        }
    }
    func loginAtStart(_ enabled: Bool) {
        work {
            let service = SMAppService.mainApp
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                return
            }
            if enabled { try service.register() } else { try service.unregister() }
            login = service.status == .enabled
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        }
    }
    func clear() {
        work {
            try journal.purge(before: Date().addingTimeInterval(1))
            try reload()
            tell("已清理已结束的本机记录，保留待处理项与 7 天去重摘要。")
        }
    }
    func revealData() { NSWorkspace.shared.open(journal.root) }
    func revealChat() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.MobileSMS") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Messages.app"))
        }
    }
}
