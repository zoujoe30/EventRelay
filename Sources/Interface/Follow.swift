import AppKit
import SwiftUI

// A user-invoked lookup. Nothing is clicked. The display string remains in the
// sheet until the user explicitly saves a *new* pending event.
struct InboxPreview: Sendable {
    let row: BossRow
    let contact: String
    let body: String
    static func read() -> [InboxPreview] {
        var candidates = [InboxPreview]()
        guard
            BossReader.readList(inspect: { r, name, text in
                candidates.append(InboxPreview(row: r, contact: name, body: text))
            }) != nil
        else { return [] }
        return candidates
    }
    static func matching(_ rows: [Self], in journal: Journal, event: Entry) throws -> Self {
        let exact = try rows.filter { try journal.matchesBoss(event, fingerprint: $0.row.fingerprint) }
        guard exact.count == 1, let candidate = exact.first, candidate.row.unread > 0, !candidate.row.outgoing,
            rows.filter({ $0.row.key == candidate.row.key }).count == 1,
            !candidate.body.hasHiddenControl, !candidate.contact.hasHiddenControl
        else {
            throw Issue.message("未唯一匹配当前未读来信。可能已读、有新消息或已切页，请到 BOSS 核实。")
        }
        return candidate
    }
}
struct FollowEditor: View {
    @EnvironmentObject var hub: Hub
    let parent: Entry
    @HubState private var detail: String
    @HubState private var task: String
    @HubState private var destination: Destination = .codex
    @HubState private var status = ""
    @HubState private var checking = false
    @HubState private var confirm = false
    init(parent e: Entry) {
        parent = e
        _detail = State(initialValue: e.kind == .boss ? "" : (e.detail.isEmpty ? e.title : e.detail))
        _task = State(
            initialValue: e.kind == .boss ? "根据已核对的来信起草一条礼貌、简短的中文回复，使用敬语。不虚构经历或承诺。不联系招聘方。" : "总结事件并给出下一步建议。")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            PanelHead(title: parent.kind == .boss ? "准备招聘回复草稿" : "从事件创建待确认任务")
            Hint("原事件 · " + parent.id.short + "  " + String(parent.title.prefix(60)))
            HStack {
                Picker("交给", selection: $destination) {
                    ForEach(Destination.allCases.filter { parent.kind == .boss ? $0.agent : $0 != .inbox }) {
                        d in Text(d.name).tag(d)
                    }
                }.fixedSize()
                Spacer()
                if !hub.available(destination) { Chip(label: "请先配置连接", color: Ink.amber) }
            }
            HStack {
                Text("发送的文字").fontWeight(.medium)
                Spacer()
                if parent.kind == .boss {
                    SoftButton(checking ? "正在复核" : "核对 BOSS 当前预览", "text.magnifyingglass", small: true) {
                        if AXIsProcessTrusted() { lookUp() } else { confirm = true }
                    }.disabled(checking)
                }
                if parent.kind != .boss && parent.stage == .completed && !parent.result.isEmpty {
                    SoftButton("使用上次结果", small: true) { detail = parent.result }
                }
            }
            TextEditor(text: $detail).scrollContentBackground(.hidden).padding(9).background(
                Ink.base, in: RoundedRectangle(cornerRadius: 8)
            ).frame(height: 104)
            Hint(
                (parent.kind == .boss ? "请核对公司、岗位和最新消息，去掉不需分享的信息。" : "标题与下方文字将一起提供给目标。")
                    + "当前 \(detail.utf8.count) / 3500 字节")
            if destination.agent {
                Text("任务要求").fontWeight(.medium)
                TextEditor(text: $task).scrollContentBackground(.hidden).padding(9).background(
                    Ink.base, in: RoundedRectangle(cornerRadius: 8)
                ).frame(height: 73)
            }
            if !status.isEmpty {
                Text(status).font(.system(size: 12)).foregroundStyle(Ink.amber).fixedSize(
                    horizontal: false, vertical: true)
            }
            Hint("创建后，以上内容会保存在本机历史中。下一步仍需确认才会发送给目标，不会重跑原任务。")
            HStack {
                SoftButton("返回") { hub.panel = .entry(parent.id) }
                Spacer()
                SoftButton("创建待确认任务", primary: true) {
                    do {
                        let next = try hub.journal.follow(
                            parent, title: parent.title, detail: detail, task: task, target: destination,
                            settings: hub.settings)
                        try hub.reload()
                        hub.panel = .entry(next.id)
                    } catch { status = error.localizedDescription }
                }.disabled(
                    checking || detail.clean.isEmpty || detail.utf8.count > 3500 || !hub.available(destination)
                        || (destination.agent && task.clean.isEmpty))
            }
        }.frame(width: 525).shell()
            .alert("核对当前 BOSS 消息列表？", isPresented: $confirm) {
                Button("取消", role: .cancel) {}
                Button("打开系统授权") {
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                }
            } message: {
                Text("读取列表需要辅助功能权限，范围较大。允许后请再次点击核对。你也可以手动输入，无需授权。")
            }
    }
    func lookUp() {
        checking = true
        Task {
            let list = await Task.detached(priority: .utility) { InboxPreview.read() }.value
            checking = false
            do {
                let item = try InboxPreview.matching(list, in: hub.journal, event: parent)
                detail = "\(item.contact)\n\(item.body)"
                status = "仅匹配到列表预览，可能被截断。请核实原文后编辑。"
            } catch { status = error.localizedDescription }
        }
    }
}
