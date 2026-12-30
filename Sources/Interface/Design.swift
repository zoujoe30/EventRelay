import SwiftUI

enum Ink {
    static func color(_ day: Int, _ night: Int) -> Color {
        func rgb(_ h: Int) -> NSColor {
            NSColor(
                srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255,
                blue: CGFloat(h & 255) / 255, alpha: 1)
        }
        return Color(
            nsColor: NSColor(
                name: nil,
                dynamicProvider: { appearance in
                    rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? night : day)
                }))
    }
    static let base = color(0xF6F6F7, 0x1C1C1E)
    static let paper = color(0xFFFFFF, 0x29292B)
    static let text = color(0x1D1D1F, 0xF4F4F5)
    static let muted = color(0x696970, 0xB7B7BD)
    static let faint = color(0x83838B, 0xA6A6AC)
    static let stroke = color(0xE5E5E7, 0x3B3B3E)
    static let blue = color(0x1166CE, 0x71B3FF)
    static let strong = color(0x166FE5, 0x1068D1)
    static let mint = color(0x178956, 0x52CF8B)
    static let amber = color(0xA65B08, 0xF6BA58)
    static let purple = color(0x7752C4, 0xB59DFC)
    static let red = color(0xBD3E41, 0xF69196)
}

extension Kind {
    var color: Color {
        switch self {
        case .demo, .file, .webhook, .confirmation: return Ink.blue
        case .app, .codex, .calendar: return Ink.purple
        case .friday, .boss, .wake: return Ink.mint
        case .notification: return Ink.amber
        }
    }
}
extension Stage {
    var color: Color {
        switch self {
        case .waiting, .uncertain: return Ink.amber
        case .failed, .denied: return Ink.red
        case .completed, .confirmed: return Ink.mint
        case .running, .queued, .relayed: return Ink.blue
        case .expired, .received: return Ink.muted
        }
    }
}

struct SmallTool: View {
    let title: String
    let icon: String
    let showText: Bool
    let action: () -> Void
    @HubState private var hover = false
    init(_ title: String, _ icon: String, showText: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.showText = showText
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: showText ? 14 : 16, weight: .medium))
                if showText { Text(title).font(.system(size: 13, weight: .medium)) }
            }.foregroundStyle(hover ? Ink.text : Ink.muted)
                .padding(.horizontal, 7).frame(minWidth: 31, minHeight: 31)
                .background(hover ? Ink.text.opacity(0.065) : .clear, in: Capsule()).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }.accessibilityLabel(title).help(title)
    }
}

struct Chevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Ink.faint.opacity(0.7)).accessibilityHidden(true)
    }
}
struct ListButton<Content: View>: View {
    var title: String
    var action: () -> Void
    @ViewBuilder var content: () -> Content
    @HubState private var hover = false
    var body: some View {
        Button(action: action) {
            content().frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    hover ? Ink.text.opacity(0.045) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }.accessibilityLabel(title)
    }
}
struct Chip: View {
    let label: String
    var color: Color = Ink.muted
    var body: some View {
        Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(color).lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 4).background(color.opacity(0.10), in: Capsule())
            .fixedSize()
    }
}
struct StateDot: View {
    var color: Color
    var body: some View { Circle().fill(color).frame(width: 7, height: 7) }
}
struct Glyph: View {
    let name: String
    var color = Ink.blue
    var size: CGFloat = 34
    var body: some View {
        Image(systemName: name).font(.system(size: size * 0.45, weight: .medium)).foregroundStyle(color)
            .frame(width: size, height: size).background(
                color.opacity(0.095), in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
    }
}
struct Tile<Content: View>: View {
    var pad: CGFloat
    var content: Content
    init(_ pad: CGFloat = 18, @ViewBuilder content: () -> Content) {
        self.pad = pad
        self.content = content()
    }
    var body: some View {
        content.frame(maxWidth: .infinity, alignment: .leading).padding(pad)
            .background(Ink.paper, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(Ink.stroke, lineWidth: 0.8))
            .shadow(color: Color.black.opacity(0.017), radius: 2, x: 0, y: 1)
    }
}
struct HubStyle: ButtonStyle {
    var primary = false
    var destructive = false
    var small = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: small ? 12 : 13, weight: .medium))
            .foregroundStyle(primary ? Color.white : (destructive ? Ink.red : Ink.text))
            .lineLimit(1).fixedSize().padding(.horizontal, small ? 11 : 14).frame(height: small ? 28 : 34)
            .background(
                primary ? (destructive ? Color.red : Ink.strong) : Ink.paper,
                in: RoundedRectangle(cornerRadius: primary ? 18 : 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: primary ? 18 : 10, style: .continuous).stroke(
                    primary ? Color.clear : Ink.stroke, lineWidth: 1)
            )
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.72 : 1)
            .contentShape(Rectangle())
    }
}
struct SoftButton: View {
    let label: String
    var icon: String?
    var primary = false
    var small = false
    var destructive = false
    var action: () -> Void
    init(
        _ label: String, _ icon: String? = nil, primary: Bool = false, small: Bool = false,
        destructive: Bool = false, action: @escaping () -> Void
    ) {
        self.label = label
        self.icon = icon
        self.primary = primary
        self.small = small
        self.destructive = destructive
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon { Image(systemName: icon) }
                Text(label)
            }
        }
        .buttonStyle(HubStyle(primary: primary, destructive: destructive, small: small)).accessibilityLabel(
            label)
    }
}
struct LinkButton: View {
    let text: String
    var action: () -> Void
    init(_ t: String, _ action: @escaping () -> Void) {
        text = t
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(text)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
            }
        }
        .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.blue).buttonStyle(.plain)
    }
}
struct SectionTitle: View {
    let name: String
    var body: some View { Text(name).font(.system(size: 16, weight: .semibold)).foregroundStyle(Ink.text) }
}
struct Hint: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).lineSpacing(3).fixedSize(
            horizontal: false, vertical: true)
    }
}
struct Hairline: View {
    var body: some View { Rectangle().fill(Ink.stroke).frame(height: 0.8) }
}
struct OptionRow<T: View>: View {
    let title: String
    let hint: String
    let icon: String?
    let topic: SettingHelp?
    var tint: Color
    var control: T
    init(
        _ title: String, _ hint: String = "", icon: String? = nil, tint: Color = Ink.blue,
        topic: SettingHelp? = nil,
        @ViewBuilder control: () -> T
    ) {
        self.title = title
        self.hint = hint
        self.icon = icon
        self.topic = topic
        self.tint = tint
        self.control = control()
    }
    var body: some View {
        HStack(spacing: 13) {
            if let icon { Glyph(name: icon, color: tint, size: 34) }
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.text)
                    .settingHelp(topic)
                if !hint.isEmpty { Hint(hint) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            control
        }.padding(.vertical, 4)
    }
}
struct SwitchButton: View {
    var value: Bool
    var text: String
    var update: (Bool) -> Void
    init(_ value: Bool, _ text: String, _ update: @escaping (Bool) -> Void) {
        self.value = value
        self.text = text
        self.update = update
    }
    var body: some View {
        Toggle(text, isOn: Binding(get: { value }, set: update)).labelsHidden().toggleStyle(.switch)
            .controlSize(.small).tint(Ink.blue).accessibilityLabel(text)
    }
}
struct EmptyBlock: View {
    var icon: String
    var title: String
    var subtitle: String
    var body: some View {
        VStack(spacing: 10) {
            Glyph(name: icon, color: Ink.muted, size: 42)
            Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.text)
            Hint(subtitle).multilineTextAlignment(.center).frame(maxWidth: 410)
        }.frame(maxWidth: .infinity).padding(.vertical, 35)
    }
}
struct PanelHead: View {
    @EnvironmentObject var hub: Hub
    var title: String
    var body: some View {
        HStack {
            Text(title).font(.system(size: 19, weight: .semibold)).foregroundStyle(Ink.text)
            Spacer()
            Button {
                hub.panel = nil
            } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 20)).foregroundStyle(Ink.muted)
            }
            .buttonStyle(.plain).keyboardShortcut(.cancelAction).help("关闭").accessibilityLabel("关闭")
        }
    }
}
extension View {
    func boxInput() -> some View {
        self.textFieldStyle(.plain).font(.system(size: 14)).padding(.horizontal, 12).frame(height: 36)
            .background(Ink.base, in: RoundedRectangle(cornerRadius: 9)).overlay(
                RoundedRectangle(cornerRadius: 9).stroke(Ink.stroke))
    }
    func shell() -> some View {
        self.padding(24).foregroundStyle(Ink.text).background(Ink.paper).tint(Ink.blue)
    }
}

// Use the property-wrapper form on both SDK 14+ and standalone command line tools.
typealias HubState<Value> = SwiftUI.State<Value>
