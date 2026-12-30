import SwiftUI

enum SettingHelp: String, CaseIterable {
    case rules = "处理规则"
    case login = "登录后启动"
    case confirmation = "待确认时通知我"
    case wake = "Mac 唤醒"

    var detail: String {
        switch self {
        case .rules:
            return "指定事件发生后要做什么。比如，发现新 PDF 时，请 Codex 建议存放位置。没有匹配规则时，普通事件只在本机记录。"
        case .login:
            return "每次登录这台 Mac 后，事件中心会自动在菜单栏运行。已暂停的监听会保持暂停。"
        case .confirmation:
            return "有请求等你在本机确认时，Mac 会发出系统通知。点按可查看详情。此开关不影响 Friday 私聊提醒。"
        case .wake:
            return "Mac 从睡眠中恢复时，记录一次唤醒事件。你可以用它触发规则。开启此项不会主动唤醒电脑。"
        }
    }
}

private struct HelpAnchors: PreferenceKey {
    static var defaultValue: [SettingHelp: Anchor<CGRect>] { [:] }
    static func reduce(
        value: inout [SettingHelp: Anchor<CGRect>], nextValue: () -> [SettingHelp: Anchor<CGRect>]
    ) {
        value.merge(nextValue()) { _, new in new }
    }
}

extension View {
    // Keep help buttons outside the navigation button's hit target and accessibility tree.
    @ViewBuilder func settingHelp(_ topic: SettingHelp?) -> some View {
        if let topic {
            HStack(spacing: 0) {
                self
                Color.clear.frame(width: 26, height: 20)
                    .anchorPreference(key: HelpAnchors.self, value: .bounds) { [topic: $0] }
            }
        } else {
            self
        }
    }

    func settingHelpLayer() -> some View {
        overlayPreferenceValue(HelpAnchors.self) { anchors in
            if !anchors.isEmpty {
                GeometryReader { proxy in
                    HelpLayer(rects: anchors.mapValues { proxy[$0] }, size: proxy.size)
                }
            }
        }
    }
}

struct HelpPlacement {
    static let width: CGFloat = 274
    static let verticalInset: CGFloat = 48
    let center: CGPoint
    let tipOffset: CGFloat

    init(nextTo icon: CGRect, in size: CGSize) {
        let x = min(icon.maxX + 8 + Self.width / 2, size.width - Self.width / 2 - 10)
        let y = max(Self.verticalInset, min(icon.midY, size.height - Self.verticalInset))
        center = CGPoint(x: x, y: y)
        tipOffset = icon.midY - y
    }
}

private struct HelpBubble: Shape {
    let tipOffset: CGFloat

    func path(in rect: CGRect) -> Path {
        let y = max(rect.minY + 19, min(rect.midY + tipOffset, rect.maxY - 19))
        let left = rect.minX
        let right = rect.maxX
        let top = rect.minY
        let bottom = rect.maxY
        var outline = Path()
        outline.move(to: CGPoint(x: left, y: y - 7))
        let corners = [
            CGPoint(x: left, y: top), CGPoint(x: right, y: top),
            CGPoint(x: right, y: bottom), CGPoint(x: left, y: bottom),
        ]
        for index in corners.indices {
            outline.addArc(tangent1End: corners[index], tangent2End: corners[(index + 1) % 4], radius: 12)
        }
        outline.addLine(to: CGPoint(x: left, y: y + 7))
        outline.addLine(to: CGPoint(x: left - 7, y: y))
        outline.closeSubpath()
        return outline
    }
}

private struct HelpLayer: View {
    let rects: [SettingHelp: CGRect]
    let size: CGSize
    @HubState private var hovered: SettingHelp?
    @HubState private var visible: SettingHelp?
    @FocusState private var focused: SettingHelp?
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(SettingHelp.allCases, id: \.self) { topic in
                if let rect = rects[topic], rect.minY >= 0, rect.maxY <= size.height {
                    Button {
                        visible = topic
                    } label: {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(hovered == topic || visible == topic ? Ink.blue : Ink.muted)
                            .frame(width: rect.width, height: rect.height)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focused, equals: topic)
                    .accessibilityLabel(topic.rawValue + "说明")
                    .accessibilityHint(topic.detail)
                    .onHover { inside in
                        if inside {
                            hovered = topic
                            if visible != topic { visible = nil }
                        } else {
                            if hovered == topic { hovered = nil }
                            if visible == topic { visible = nil }
                        }
                    }
                    .onKeyPress(.escape) {
                        guard visible != nil || hovered != nil else { return .ignored }
                        hovered = nil
                        visible = nil
                        return .handled
                    }
                    .position(x: rect.midX, y: rect.midY)
                }
            }
            if let visible, let rect = rects[visible] {
                let placement = HelpPlacement(nextTo: rect, in: size)
                let bubble = HelpBubble(tipOffset: placement.tipOffset)
                Text(visible.detail)
                    .font(.system(size: 13)).lineSpacing(3)
                    .foregroundStyle(Ink.text.opacity(0.88))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .frame(width: HelpPlacement.width, alignment: .leading)
                    .background(Ink.color(0xFFFFFF, 0x363639), in: bubble)
                    .overlay(bubble.stroke(Ink.text.opacity(0.12), lineWidth: 1))
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
                    .position(placement.center)
                    .allowsHitTesting(false)
            }
        }
        .task(id: hovered) {
            guard let hovered else { return }
            do {
                try await Task.sleep(for: .milliseconds(150))
                visible = hovered
            } catch {}
        }
        .onChange(of: focused) { if hovered == nil && focused != visible { visible = nil } }
        .onChange(of: rects) {
            hovered = nil
            visible = nil
        }
        .onChange(of: activeState) {
            if activeState == .inactive {
                hovered = nil
                visible = nil
            }
        }
    }
}
