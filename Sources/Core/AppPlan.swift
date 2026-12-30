import Darwin
import Foundation

// One declarative, user-reviewed addition. There is deliberately no flag for silent installation.
struct AppPlan: Decodable, Equatable {
    enum Event: String, Decodable {
        case launch, quit, notification, newFile, upcoming, bossMessage
        var kind: Kind {
            switch self {
            case .launch, .quit: return .app
            case .notification: return .notification
            case .newFile: return .file
            case .upcoming: return .calendar
            case .bossMessage: return .boss
            }
        }
        var title: String {
            switch self {
            case .launch: return "打开 App"
            case .quit: return "退出 App"
            case .notification: return "收到新通知"
            case .newFile: return "文件夹新增文件"
            case .upcoming: return "日程即将开始"
            case .bossMessage: return "收到新消息"
            }
        }
        var moment: AppMoment? { AppMoment(rawValue: rawValue) }
    }

    let format: String
    let app: String
    let event: Event
    let name: String
    let target: Destination
    let task: String
    let contains: String?
    static let help = """
        Write a UTF-8 JSON file with extension .eventhub (max 16 KiB). One app, one event, one text task.
        {"format":"MacEventHub.app.v1","app":"com.apple.mail","event":"notification","name":"邮件提醒","target":"codex","task":"只提醒我查看邮件。"}
        app = exact installed bundle ID. event = launch | quit | notification (no notification body).
        Already enabled sources also allow newFile (com.apple.finder), upcoming (com.apple.iCal),
        bossMessage (com.hpbr.bosszhipin). target = codex | harness | deepSeek. Optional: contains (string).
        No commands, secrets, approvals, automatic dispatch, URL or permission settings.
        Validate with --check-plan PATH. Open the file in MacEventHub for human review.
        The user must separately approve each future model request. No silent install.
        """
    static func instructions(for id: String?) -> String {
        let scope = id.map { "只为 App 标识「\($0)」配置。" } ?? "根据我的需求核对本机 App 的标识。"
        return """
            请为 Mac 事件中心生成一份 .eventhub 文件，供我打开并核对。\(scope)
            一份文件只配置一个 App 的一种事件和一个文字任务。选择与我要求相符的目标。缺少意图时先询问。
            用 UTF-8 JSON，大小不超过 16 KiB。字段均为字符串。
            format 固定为 MacEventHub.app.v1。app 为准确的 Bundle ID，name 为规则名，task 为只生成文字的任务。
            target 可选 codex、harness、deepSeek。event 可选 launch、quit、notification（仅通知信号，无正文）。
            已开启的专用来源还支持 com.apple.finder 的 newFile、com.apple.iCal 的 upcoming 和 com.hpbr.bosszhipin 的 bossMessage。
            如需匹配标题或详情，可加 contains。不要添加其他字段、命令、凭据或自动授权。
            可用 MacEventHub 可执行文件的 --check-plan 参数校验。不要直接修改数据库、系统权限或代替我审批。
            """
    }
    var rule: Rule {
        Rule(
            name: name.clean, kind: event.kind, contains: contains?.clean ?? "", target: target,
            task: task.clean, ask: true, enabled: true,
            sourceApp: event.kind == .app || event.kind == .notification ? app : nil,
            moment: event.moment)
    }

    static func decode(_ data: Data) throws -> AppPlan {
        let keys: Set<String> = ["format", "app", "event", "name", "target", "task", "contains"]
        guard (1...16384).contains(data.count), String(data: data, encoding: .utf8) != nil,
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
            Set(obj.keys).isSubset(of: keys), let plan = try? JSONDecoder().decode(Self.self, from: data),
            plan.format == "MacEventHub.app.v1", plan.app.validBundle, plan.app != hubBundleID,
            plan.target.agent, plan.rule.valid, !plan.name.contains("\n"),
            let id = plan.rule.appID, id == plan.app
        else { throw Issue.message("方案不可用。请提供仅含一个 App、一种事件和一个文字任务的 v1 配置。") }
        return plan
    }

    static func read(_ url: URL) throws -> AppPlan {
        guard url.isFileURL, url.pathExtension.lowercased() == "eventhub" else {
            throw Issue.message("请打开 .eventhub 方案文件。")
        }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Issue.message("无法读取方案，请使用本机普通文件。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, (1...16384).contains(info.st_size),
            let data = try file.read(upToCount: 16385), data.count == info.st_size
        else {
            throw Issue.message("请选择不超过 16 KiB 的普通方案文件。")
        }
        return try decode(data)
    }

    func overlaps(_ other: Rule) -> Bool {
        other.enabled && other.kind == event.kind && other.applies(to: app)
            && (other.moment == nil || other.moment == event.moment)
    }
    func sameRule(_ other: Rule) -> Bool {
        let r = rule
        return other.appID == app && other.kind == r.kind && other.target == target && other.task == r.task
            && other.moment == r.moment && other.contains == r.contains
    }
    func merging(into current: Settings, hasSpecial: Bool) throws -> Settings {
        guard !current.rules.contains(where: sameRule) else {
            throw Issue.message("相同规则已经存在。可在 App 详情中检查是否启用。")
        }
        guard !current.rules.contains(where: { overlaps($0) && $0.contains.clean.isEmpty }) else {
            throw Issue.message("已有规则会优先处理这类事件。请先在「处理规则」中核对。")
        }
        var s = current
        switch event {
        case .notification: s.setNotices(true, for: app)
        case .launch, .quit: s.setMoment(event == .launch ? .launch : .quit, for: app, enabled: true)
        case .newFile, .upcoming, .bossMessage:
            guard hasSpecial else { throw Issue.message("请先在对应 App 的详情中启用「\(event.title)」。") }
        }
        s.rules.append(rule)
        return s
    }
}
